//! git 的 remote helper `git-remote-tap-pool`：`tap-code-server pool-helper
//! <remote> <url>`，由資料目錄裡的包裝腳本叫起。helper 不拿位址也不拿憑據：只連本機執行內核的端點
//! （`<資料目錄>/pool.sock`），把網址裡的伺服器 ID 交給它，之後透明轉送 git 的位元組。
//!
//! - 能力只有 `connect`；只接受 `connect git-upload-pack`、`connect git-receive-pack`。
//! - git 不會把 `GIT_PROTOCOL` 交給 connect helper：helper 照 `protocol.version` 自己決定，receive-pack 一律不帶。
//! - 收到 READY 才回 git 一個空行；stdout 只寫協定位元組，診斷一律寫 stderr，前綴「tap-pool: 」。
//! - 收到 EXIT 一定退出：0 → 0，其他 → 1（git push 的退出碼跟著 helper）。ERROR → 128。沒收到 EXIT 就斷線 → 1，
//!   印「结果待确认」。
//! - 收到 SIGTERM、SIGINT、SIGHUP，寫 git 的 stdout 失敗，或父程序（git）不在了：送 CANCEL 再退出。只結束 git
//!   的程序時 helper 收不到訊號，要自己發現。
//! - Windows：原生的 `git-remote-tap-pool.exe`（`src/bin/git-remote-tap-pool.rs`）從自己的位置
//!   （`<資料目錄>\bin\`）回到資料目錄，讀 `pool.sock` 標記檔找 named pipe（`ipc::connect_client`：
//!   `SECURITY_IDENTIFICATION`、核對對方的 SID）。父程序起來時就打開並核對（`system::process::Parent`：同一個 SID、
//!   仍在執行、早於自己建立），不能證實就不連；之後等它的代碼，結束時 5 秒內送 CANCEL。主控台的 Ctrl+C、
//!   Ctrl+Break、關閉視窗照訊號處理。

use super::frame::{self, Service};
use std::path::Path;

/// 本機端點的檔名（在資料目錄裡）。
pub const SOCKET: &str = "pool.sock";
/// helper 這一端的接收窗口（位元組，限制在 256 KiB–16 MiB）。
pub const WINDOW_ENV: &str = "TAP_CODE_POOL_WINDOW";

/// 網址裡的兩段：A 在 B 的伺服器清單裡的 ID、共享的 ID。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub server: String,
    pub folder: String,
}

/// 嚴格解析 `tap-pool://<serverId>/<folderId>`；兩段都要是小寫的 UUID。
pub fn parse_url(url: &str) -> Result<Target, String> {
    let bad = || format!("网址格式有误：{url}（应为 tap-pool://<服务器>/<共享文件夹>）");
    let rest = url.strip_prefix("tap-pool://").ok_or_else(bad)?;
    let (server, folder) = rest.split_once('/').ok_or_else(bad)?;
    if !frame::valid_id(server) || !frame::valid_id(folder) {
        return Err(bad());
    }
    Ok(Target {
        server: server.to_string(),
        folder: folder.to_string(),
    })
}

/// 要交給服務的 `GIT_PROTOCOL`：有值就照轉；沒有時照 `protocol.version`（0 → 不帶、1、2，未設時 2，與 git 2.26
/// 起的預設相同）。`config` 是 `git config --get protocol.version` 的結果（未設時 `None`）。
pub fn git_protocol(
    service: Service,
    environment: Option<&str>,
    config: Option<&str>,
) -> Option<String> {
    if service == Service::ReceivePack {
        return None;
    }
    if let Some(value) = environment.filter(|value| !value.is_empty()) {
        return frame::valid_git_protocol(value).then(|| value.to_string());
    }
    match config.map(str::trim) {
        Some("0") => None,
        Some("1") => Some("version=1".into()),
        _ => Some("version=2".into()),
    }
}

/// 印一行診斷到 stderr。
fn say(text: &str) {
    use std::io::Write;
    let mut stderr = std::io::stderr();
    let _ = writeln!(stderr, "tap-pool: {text}");
    let _ = stderr.flush();
}

/// 子命令的進入點，傳回退出碼。
pub fn run(data_dir: &Path, _remote: &str, url: &str) -> i32 {
    #[cfg(any(unix, windows))]
    {
        imp::run(data_dir, url)
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (data_dir, url);
        say("此平台暂不支持共享文件夹");
        128
    }
}

/// Windows 原生 helper（`git-remote-tap-pool.exe`）的進入點：`exe` 是自己的絕對路徑，必須在
/// `<資料目錄>\bin\` 裡；資料目錄由它往上兩層算，不從網址、環境或命令列取。傳回退出碼。
#[cfg(windows)]
pub fn run_native(exe: &Path, _remote: &str, url: &str) -> i32 {
    match data_dir_of(exe) {
        Some(data) => imp::run(&data, url),
        None => {
            say("helper 不在执行内核的数据目录里，无法连接共享文件夹");
            128
        }
    }
}

/// helper 執行檔所在的資料目錄：`<資料目錄>/bin/<helper>`，`bin` 這一段大小寫不拘（Windows 的路徑不分大小寫）。
pub fn data_dir_of(exe: &Path) -> Option<std::path::PathBuf> {
    let bin = exe.parent()?;
    if !bin
        .file_name()?
        .to_str()
        .is_some_and(|name| name.eq_ignore_ascii_case("bin"))
    {
        return None;
    }
    let data = bin.parent()?;
    (data.is_absolute()).then(|| data.to_path_buf())
}

#[cfg(any(unix, windows))]
mod imp {
    use super::{git_protocol, parse_url, say, Target, SOCKET, WINDOW_ENV};
    use crate::pool::channel::{
        self, Activity, Credit, Inbound, Inbox, Sink, SinkEvent, SourceEvent, StreamRead,
        StreamWrite, WeakOutbox,
    };
    use crate::pool::frame::{self, Exit, Frame, Open, Service};
    use std::{
        io::{BufRead, Write},
        path::Path,
        time::Duration,
    };
    use tokio::{io::AsyncWriteExt, sync::mpsc};

    /// 等 READY 最多多久（A 端自己在 60 秒內送 READY 或 ERROR，這裡多留一點）。
    const READY_WAIT: Duration = Duration::from_secs(90);
    /// 收到 EXIT 之後，把剩下的資料寫給 git 最多多久。
    const FLUSH_WAIT: Duration = Duration::from_secs(30);
    /// 多久看一次父程序還在不在（Windows 是每次等它的代碼最多這麼久）。
    const PARENT_POLL: Duration = Duration::from_millis(500);

    const PROTOCOL_TEXT: &str = "传输协议出错，已中止";
    const OFFLINE_TEXT: &str = "本机执行内核未运行，无法连接共享文件夹";
    const GIT_GONE: &str = "本机的 git 已结束";
    const GIT_CANCELLED: &str = "本机的 git 已取消";

    /// 背景工作要求停下的原因（CANCEL 已由該工作送出）。
    enum Stop {
        Signal,
        Parent,
    }

    pub fn run(data_dir: &Path, url: &str) -> i32 {
        let target = match parse_url(url) {
            Ok(target) => target,
            Err(message) => {
                say(&message);
                return 128;
            }
        };
        // 啟動時的父程序就是叫起 helper 的 git；之後變了表示 git 已不在。
        let parent = match Parent::start() {
            Ok(parent) => parent,
            Err(message) => {
                say(&message);
                return 1;
            }
        };
        let service = match commands() {
            Ok(Some(service)) => service,
            Ok(None) => return 0,
            Err(code) => return code,
        };
        let protocol = git_protocol(
            service,
            std::env::var("GIT_PROTOCOL").ok().as_deref(),
            protocol_config().as_deref(),
        );
        let window = std::env::var(WINDOW_ENV)
            .ok()
            .and_then(|value| value.trim().parse::<u32>().ok())
            .map(frame::clamp_window)
            .unwrap_or(frame::DEFAULT_WINDOW);
        let runtime = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(runtime) => runtime,
            Err(error) => {
                say(&format!("无法启动：{error}"));
                return 128;
            }
        };
        let data_dir = data_dir
            .canonicalize()
            .unwrap_or_else(|_| data_dir.to_path_buf());
        #[cfg(unix)]
        let socket = crate::sockets::fitted(&data_dir.join(SOCKET));
        // Windows 的 `pool.sock` 是標記檔（只給目前使用者），裡面寫 named pipe 的名稱；不縮短路徑。
        #[cfg(windows)]
        let socket = data_dir.join(SOCKET);
        let code = runtime.block_on(session(&socket, target, service, protocol, window, parent));
        // 讀 git stdin 的背景執行緒可能還卡在讀：不等它，直接結束（收尾不被背景工作擋住）。
        runtime.shutdown_background();
        code
    }

    /// 命令階段：回 `capabilities`，等 `connect <服務>`。git 送空行或關閉 stdin 時是 `None`（正常結束）。
    fn commands() -> Result<Option<Service>, i32> {
        let stdin = std::io::stdin();
        let mut stdout = std::io::stdout();
        loop {
            let mut line = String::new();
            match stdin.lock().read_line(&mut line) {
                Ok(0) => return Ok(None),
                Ok(_) => {}
                Err(error) => {
                    say(&format!("无法读取 git 的命令：{error}"));
                    return Err(128);
                }
            }
            let line = line.strip_suffix('\n').unwrap_or(&line);
            if line == "capabilities" {
                let written = stdout
                    .write_all(b"connect\n\n")
                    .and_then(|()| stdout.flush());
                if written.is_err() {
                    return Err(1);
                }
            } else if line.is_empty() {
                return Ok(None);
            } else if let Some(name) = line.strip_prefix("connect ") {
                return match Service::parse(name) {
                    Some(service) => Ok(Some(service)),
                    None => {
                        say(&format!("不支持的服务：{name}"));
                        Err(128)
                    }
                };
            } else {
                say(&format!("不支持的命令：{line}"));
                return Err(128);
            }
        }
    }

    /// `git config --get protocol.version`：繼承 git 給的環境（`GIT_DIR`、`-c` 帶來的 `GIT_CONFIG_PARAMETERS`）。
    fn protocol_config() -> Option<String> {
        let output = std::process::Command::new("git")
            .args(["config", "--get", "protocol.version"])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output()
            .ok()?;
        output
            .status
            .success()
            .then(|| String::from_utf8_lossy(&output.stdout).trim().to_string())
    }

    /// 連上本機執行內核的端點，拆成讀與寫兩頭。失敗時已印好原因，傳回退出碼。
    #[cfg(unix)]
    async fn connect(
        socket: &Path,
    ) -> Result<
        (
            tokio::net::unix::OwnedReadHalf,
            tokio::net::unix::OwnedWriteHalf,
        ),
        i32,
    > {
        match crate::sockets::prepare(socket, false) {
            Ok(()) => {}
            // 改放到 /tmp 的資料夾還沒建：執行內核沒開過端點。
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                say(OFFLINE_TEXT);
                return Err(128);
            }
            Err(error) => {
                say(&format!("本机执行内核的连接位置不安全：{error}"));
                return Err(128);
            }
        }
        match tokio::net::UnixStream::connect(socket).await {
            Ok(stream) => Ok(stream.into_split()),
            Err(_) => {
                say(OFFLINE_TEXT);
                Err(128)
            }
        }
    }

    /// Windows：照標記檔連 named pipe（只讓對方「認得」自己、核對對方的 SID）。標記檔不在、名稱不合規、pipe 不在
    /// 都是執行內核不在線；另一端不是目前使用者時不連。
    #[cfg(windows)]
    async fn connect(
        socket: &Path,
    ) -> Result<
        (
            tokio::io::ReadHalf<tokio::net::windows::named_pipe::NamedPipeClient>,
            tokio::io::WriteHalf<tokio::net::windows::named_pipe::NamedPipeClient>,
        ),
        i32,
    > {
        match crate::system::ipc::connect_client(socket).await {
            Ok(client) => Ok(tokio::io::split(client)),
            Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
                say(&format!("本机执行内核的连接位置不安全：{error}"));
                Err(128)
            }
            Err(_) => {
                say(OFFLINE_TEXT);
                Err(128)
            }
        }
    }

    async fn session(
        socket: &Path,
        target: Target,
        service: Service,
        protocol: Option<String>,
        window: u32,
        parent: Parent,
    ) -> i32 {
        let (read, write) = match connect(socket).await {
            Ok(halves) => halves,
            Err(code) => return code,
        };
        let mut inbox = Inbox::spawn(StreamRead(read));
        let (outbox, writer) = channel::outbox(StreamWrite(write));
        let (stop_tx, mut stop_rx) = mpsc::unbounded_channel();
        watch_signals(outbox.downgrade(), stop_tx.clone(), &parent);
        watch_parent(outbox.downgrade(), stop_tx, parent);

        outbox.send(Frame::Open(Open {
            branches: true,
            v: frame::VERSION,
            service: service.name().into(),
            folder: target.folder,
            git_protocol: protocol,
            window,
            session: std::env::var(crate::resources::SESSION_ENV).ok(),
            server: Some(target.server),
            via: None,
        }));

        // 等 READY：之前收到的 STDERR 照轉。
        let deadline = tokio::time::sleep(READY_WAIT);
        tokio::pin!(deadline);
        let ready = loop {
            // 先看「停下」：送過 CANCEL 之後對方隨即關閉連線，兩件事同時就緒時要照停下的原因退出。
            tokio::select! {
                biased;
                Some(stop) = stop_rx.recv() => {
                    return finish(outbox, writer, inbox, stop_code(stop)).await;
                }
                frame = inbox.recv() => match frame {
                    Some(Ok(Frame::Ready(ready))) => break ready,
                    Some(Ok(Frame::Stderr(bytes))) => write_stderr(&bytes),
                    Some(Ok(Frame::Error(failure))) => {
                        say(&failure.message);
                        return finish(outbox, writer, inbox, 128).await;
                    }
                    Some(Ok(Frame::Cancel(cancel))) => {
                        say(&cancel.reason);
                        return finish(outbox, writer, inbox, 128).await;
                    }
                    Some(Ok(_)) => {
                        say(PROTOCOL_TEXT);
                        outbox.send(Frame::cancel(PROTOCOL_TEXT));
                        return finish(outbox, writer, inbox, 128).await;
                    }
                    Some(Err(_)) | None => {
                        say("连接在共享文件夹就绪前断开");
                        return finish(outbox, writer, inbox, 128).await;
                    }
                },
                _ = &mut deadline => {
                    say("等待共享文件夹就绪超时");
                    outbox.send(Frame::cancel("等待就绪超时"));
                    return finish(outbox, writer, inbox, 128).await;
                }
            }
        };
        if ready.v != frame::VERSION {
            say("对方的版本不支持此共享协议，请先更新");
            outbox.send(Frame::cancel(PROTOCOL_TEXT));
            return finish(outbox, writer, inbox, 128).await;
        }

        // 已就緒：回 git 一個空行，之後透明轉送。
        let mut stdout = tokio::io::stdout();
        let ready_line = async {
            stdout.write_all(b"\n").await?;
            stdout.flush().await
        }
        .await;
        if ready_line.is_err() {
            outbox.send(Frame::cancel(GIT_GONE));
            return finish(outbox, writer, inbox, 1).await;
        }
        let inbound = Inbound::new(window);
        let credit = Credit::new(ready.window);
        let (sink_events, mut sink_rx) = mpsc::unbounded_channel();
        let sink = Sink::spawn(stdout, outbox.clone(), inbound.clone(), false, sink_events);
        let (source_events, mut source_rx) = mpsc::unbounded_channel();
        let source = channel::source(
            tokio::io::stdin(),
            credit.clone(),
            outbox.clone(),
            Activity::default(),
            source_events,
        );

        enum Outcome {
            Exit(Exit),
            Code(i32),
        }
        let outcome = loop {
            // 同上：訊號、父程序消失的 CANCEL 送出後，對方關閉連線不能蓋掉停下的原因（不然印成「结果待确认」）。
            tokio::select! {
                biased;
                Some(stop) = stop_rx.recv() => break Outcome::Code(stop_code(stop)),
                frame = inbox.recv() => match frame {
                    Some(Ok(Frame::Data(bytes))) => {
                        if !inbound.receive(bytes.len()) {
                            say(PROTOCOL_TEXT);
                            outbox.send(Frame::cancel(PROTOCOL_TEXT));
                            break Outcome::Code(128);
                        }
                        sink.data(bytes);
                    }
                    // 服務的 stdout 已結束；git 照協定知道何時讀完，等 EXIT。
                    Some(Ok(Frame::Eof)) => {}
                    Some(Ok(Frame::Window(n))) => {
                        if !credit.grant(n) {
                            say(PROTOCOL_TEXT);
                            outbox.send(Frame::cancel(PROTOCOL_TEXT));
                            break Outcome::Code(128);
                        }
                    }
                    Some(Ok(Frame::Stderr(bytes))) => write_stderr(&bytes),
                    Some(Ok(Frame::Exit(exit))) => break Outcome::Exit(exit),
                    Some(Ok(Frame::Cancel(cancel))) => {
                        say(&cancel.reason);
                        break Outcome::Code(1);
                    }
                    Some(Ok(Frame::Error(failure))) => {
                        say(&failure.message);
                        break Outcome::Code(128);
                    }
                    Some(Ok(_)) => {
                        say(PROTOCOL_TEXT);
                        outbox.send(Frame::cancel(PROTOCOL_TEXT));
                        break Outcome::Code(128);
                    }
                    Some(Err(_)) | None => {
                        say("连接在服务结束前断开，结果待确认");
                        break Outcome::Code(1);
                    }
                },
                Some(SinkEvent::Failed(_)) = sink_rx.recv() => {
                    outbox.send(Frame::cancel(GIT_GONE));
                    break Outcome::Code(1);
                }
                Some(event) = source_rx.recv() => {
                    if let SourceEvent::Failed(_) = event {
                        outbox.send(Frame::cancel(GIT_GONE));
                        break Outcome::Code(1);
                    }
                }
            }
        };
        // 讀 git stdin 的工作拿著送出佇列：先停掉，佇列才關得了。
        source.abort();
        credit.close();
        let code = match outcome {
            Outcome::Exit(exit) => {
                // 把剩下的資料寫給 git 再走。
                sink.finish(FLUSH_WAIT).await;
                if exit.code == 0 {
                    0
                } else {
                    1
                }
            }
            Outcome::Code(code) => {
                sink.abort();
                code
            }
        };
        finish(outbox, writer, inbox, code).await
    }

    /// 收尾：關閉送出佇列（已排的照樣送出，再半關閉），讀到對方也關閉，最多 `CLOSE_TIMEOUT`。
    async fn finish(
        outbox: channel::Outbox,
        mut writer: tokio::task::JoinHandle<std::io::Result<()>>,
        inbox: Inbox,
        code: i32,
    ) -> i32 {
        drop(outbox);
        if tokio::time::timeout(frame::CLOSE_TIMEOUT, &mut writer)
            .await
            .is_err()
        {
            writer.abort();
        }
        inbox.drain(frame::CLOSE_TIMEOUT).await;
        code
    }

    fn stop_code(stop: Stop) -> i32 {
        match stop {
            Stop::Signal => 130,
            Stop::Parent => 1,
        }
    }

    fn write_stderr(bytes: &[u8]) {
        let mut stderr = std::io::stderr();
        let _ = stderr.write_all(bytes);
        let _ = stderr.flush();
    }

    /// 叫起 helper 的 git。Unix：起來時的 `getppid`（之後變了表示 git 已不在），Linux 另設 `PR_SET_PDEATHSIG`。
    /// Windows：起來時就打開並核對的父程序代碼（見 `system::process::Parent`），不能證實就不連。
    #[cfg(unix)]
    struct Parent(Option<u32>);

    #[cfg(unix)]
    impl Parent {
        fn start() -> Result<Self, String> {
            let parent = crate::system::process::parent_id();
            crate::system::process::terminate_with_parent();
            Ok(Self(parent))
        }
    }

    #[cfg(windows)]
    struct Parent(crate::system::process::Parent);

    #[cfg(windows)]
    impl Parent {
        fn start() -> Result<Self, String> {
            crate::system::process::Parent::open()
                .map(Self)
                .map_err(|error| format!("无法确认调用本程序的 git（{error}），已取消"))
        }
    }

    /// SIGTERM、SIGINT、SIGHUP：送 CANCEL，要主迴圈停下。Linux 上 git 不在時核心送的也是 SIGTERM
    /// （PR_SET_PDEATHSIG），這時照父程序消失處理。
    #[cfg(unix)]
    fn watch_signals(outbox: WeakOutbox, stop: mpsc::UnboundedSender<Stop>, parent: &Parent) {
        let parent = parent.0;
        use tokio::signal::unix::{signal, SignalKind};
        let (Ok(mut terminate), Ok(mut interrupt), Ok(mut hangup)) = (
            signal(SignalKind::terminate()),
            signal(SignalKind::interrupt()),
            signal(SignalKind::hangup()),
        ) else {
            return;
        };
        tokio::spawn(async move {
            tokio::select! {
                _ = terminate.recv() => {}
                _ = interrupt.recv() => {}
                _ = hangup.recv() => {}
            }
            if parent.is_some() && crate::system::process::parent_id() != parent {
                outbox.send(Frame::cancel(GIT_GONE));
                let _ = stop.send(Stop::Parent);
            } else {
                outbox.send(Frame::cancel(GIT_CANCELLED));
                let _ = stop.send(Stop::Signal);
            }
        });
    }

    /// Windows：主控台的 Ctrl+C、Ctrl+Break、關閉視窗：送 CANCEL，要主迴圈停下（退出碼同 Unix 的訊號）。
    #[cfg(windows)]
    fn watch_signals(outbox: WeakOutbox, stop: mpsc::UnboundedSender<Stop>, _parent: &Parent) {
        use tokio::signal::windows::{ctrl_break, ctrl_c, ctrl_close};
        let (Ok(mut interrupt), Ok(mut broken), Ok(mut closed)) =
            (ctrl_c(), ctrl_break(), ctrl_close())
        else {
            return;
        };
        tokio::spawn(async move {
            tokio::select! {
                _ = interrupt.recv() => {}
                _ = broken.recv() => {}
                _ = closed.recv() => {}
            }
            outbox.send(Frame::cancel(GIT_CANCELLED));
            let _ = stop.send(Stop::Signal);
        });
    }

    /// Windows：等起來時核對過的父程序代碼（不照 PID 重開、不結束它）；變成有訊號時送 CANCEL，要主迴圈停下。
    /// 每次最多等 `PARENT_POLL`，流結束（主迴圈不再收）時跟著停。
    #[cfg(windows)]
    fn watch_parent(outbox: WeakOutbox, stop: mpsc::UnboundedSender<Stop>, parent: Parent) {
        tokio::task::spawn_blocking(move || loop {
            if stop.is_closed() {
                return;
            }
            if parent.0.exited_within(PARENT_POLL) {
                outbox.send(Frame::cancel(GIT_GONE));
                let _ = stop.send(Stop::Parent);
                return;
            }
        });
    }

    /// 父程序（git）不在了：送 CANCEL，要主迴圈停下。Linux 另有 PR_SET_PDEATHSIG（會變成 SIGTERM）。
    #[cfg(unix)]
    fn watch_parent(outbox: WeakOutbox, stop: mpsc::UnboundedSender<Stop>, parent: Parent) {
        let Some(parent) = parent.0 else {
            return;
        };
        tokio::spawn(async move {
            loop {
                if crate::system::process::parent_id() != Some(parent) {
                    outbox.send(Frame::cancel(GIT_GONE));
                    let _ = stop.send(Stop::Parent);
                    return;
                }
                tokio::time::sleep(PARENT_POLL).await;
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SERVER: &str = "6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b";
    const FOLDER: &str = "0b9d7c4e-5f1a-4c2b-9e3d-7a6b5c4d3e2f";

    #[test]
    fn data_dir_comes_from_the_helper_location_only() {
        let base = std::path::Path::new(if cfg!(windows) {
            r"C:\Users\测试 用户\AppData\Local\tap code\data"
        } else {
            "/home/测试 用户/.local/share/tap code/data"
        });
        let exe = base.join("bin").join("git-remote-tap-pool.exe");
        assert_eq!(data_dir_of(&exe).as_deref(), Some(base));
        let upper = base.join("BIN").join("git-remote-tap-pool.exe");
        assert_eq!(data_dir_of(&upper).as_deref(), Some(base));
        // 不在 `bin` 裡、相對路徑：不認。
        assert_eq!(data_dir_of(&base.join("git-remote-tap-pool.exe")), None);
        assert_eq!(
            data_dir_of(std::path::Path::new("bin/git-remote-tap-pool.exe")),
            None
        );
    }

    #[test]
    fn urls_are_parsed_strictly() {
        assert_eq!(
            parse_url(&format!("tap-pool://{SERVER}/{FOLDER}")),
            Ok(Target {
                server: SERVER.into(),
                folder: FOLDER.into(),
            })
        );
        for bad in [
            format!("tapcode://{SERVER}/{FOLDER}"),
            format!("tap-pool://{SERVER}"),
            format!("tap-pool://{SERVER}/{FOLDER}/"),
            format!("tap-pool://{SERVER}/../../etc"),
            format!("tap-pool://127.0.0.1:3001/{FOLDER}"),
            format!("tap-pool://{}/{FOLDER}", SERVER.to_uppercase()),
            format!("tap-pool://{SERVER}/{FOLDER};touch x"),
        ] {
            assert!(parse_url(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn git_protocol_follows_the_environment_then_protocol_version() {
        let upload = Service::UploadPack;
        assert_eq!(
            git_protocol(upload, Some("version=1"), Some("2")).as_deref(),
            Some("version=1")
        );
        assert_eq!(git_protocol(upload, Some("bad value"), None), None);
        assert_eq!(git_protocol(upload, Some(""), Some("0")), None);
        assert_eq!(
            git_protocol(upload, None, Some("1")).as_deref(),
            Some("version=1")
        );
        assert_eq!(
            git_protocol(upload, None, Some("2")).as_deref(),
            Some("version=2")
        );
        assert_eq!(
            git_protocol(upload, None, None).as_deref(),
            Some("version=2")
        );
        assert_eq!(
            git_protocol(Service::ReceivePack, Some("version=2"), Some("2")),
            None
        );
    }
}
