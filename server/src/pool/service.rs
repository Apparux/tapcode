//! A 端：在一條通道上跑一個 git 服務。
//!
//! 開服務、送 READY、雙向轉送、把服務的 stderr 轉成 STDERR（最多 1 MiB）。服務結束、而且 stdout 已全部轉完才算
//! 結束：結束時管線裡可能還有資料，要等對方回 WINDOW 才送得出去，這段時間照樣處理 WINDOW。之後由呼叫端
//! （接收要先對帳、寫回）送結果與 EXIT，再做關閉握手（`Served::exit`）。
//!
//! 取消：對服務的程序組送 SIGTERM，`grace` 之後送 SIGKILL，只結束這條流自己開的程序組。接收的服務在對方送過
//! EOF（pack 已送完）之後斷線時不結束，讓它做完，結果留給查詢。進入 pre-receive 之後不結束的保護在接收那一批。

use super::channel::{
    self, Activity, Credit, FrameRead, FrameWrite, Inbound, Inbox, Outbox, Sink, SourceEvent,
};
use super::frame::{self, Exit, Frame, Open, Ready, Rejection, Service, MAX_DATA, STDERR_LIMIT};
use std::{
    future::Future,
    io,
    process::Stdio,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{io::AsyncReadExt, process::Command, sync::mpsc, task::JoinHandle};

/// 時限與窗口（測試會調短）。
#[derive(Clone, Debug)]
pub struct Options {
    /// A 這一端的接收窗口。
    pub window: u32,
    pub idle: Duration,
    pub total: Duration,
    pub close: Duration,
    /// SIGTERM 之後多久送 SIGKILL。
    pub grace: Duration,
    /// 執行內核要結束了：即使已進入提交點也結束程序組，結果由之後的對帳判斷。
    pub halt: Option<Arc<AtomicBool>>,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            window: frame::DEFAULT_WINDOW,
            idle: frame::IDLE_TIMEOUT,
            total: frame::TOTAL_TIMEOUT,
            close: frame::CLOSE_TIMEOUT,
            grace: Duration::from_secs(2),
            halt: None,
        }
    }
}

/// 轉送怎麼結束的。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum End {
    /// 服務自己結束，輸出已全部轉完。
    Exited,
    /// 對方送了 CANCEL。
    Cancelled(String),
    /// A 這邊取消（撤銷、暫停、執行內核停止），已送 CANCEL。
    Aborted(String),
    /// 連線在對方送 EOF 之前就斷了。
    PeerGone,
    /// 兩個方向都太久沒有資料，已送 CANCEL。
    Idle,
    /// 超過單一操作的時限，已送 CANCEL。
    TimedOut,
    /// 對方違反協定，已送 ERROR。
    Protocol(String),
}

/// 轉送的結果；呼叫端照它送結果與 EXIT（`exit`），或直接關閉（`close`）。
pub struct Served {
    /// 服務的退出碼；被訊號結束時是 `None`。
    pub status: Option<i32>,
    /// 對方送過 EOF（git 已送完它要送的）。
    pub peer_eof: bool,
    /// 連線在對方送過 EOF 之後才斷（接收照樣做完）。
    pub peer_gone: bool,
    pub end: End,
    /// 服務的程序組（等於服務的 PID）。
    pub group: Option<u32>,
    inbox: Inbox,
    outbox: Outbox,
    writer: JoinHandle<io::Result<()>>,
    close: Duration,
}

impl Served {
    /// 送一行給 B（helper 原樣印到 stderr），前綴「tap-pool: 」。
    pub fn notice(&self, text: &str) {
        let line = format!("tap-pool: {text}\n").into_bytes();
        for chunk in line.chunks(MAX_DATA) {
            self.outbox.send(Frame::Stderr(chunk.to_vec()));
        }
    }

    /// 送 EXIT 並做關閉握手。
    pub async fn exit(self, exit: Exit) {
        let _ = tokio::time::timeout(self.close, self.outbox.send_wait(Frame::Exit(exit))).await;
        self.close().await;
    }

    /// 關閉握手：不再送（送出佇列送完後 `finish`），再讀到對方也關閉，最多 `close`。
    pub async fn close(self) {
        let Self {
            inbox,
            outbox,
            writer,
            close,
            ..
        } = self;
        drop(outbox);
        let mut writer = writer;
        if tokio::time::timeout(close, &mut writer).await.is_err() {
            writer.abort();
        }
        inbox.drain(close).await;
    }
}

/// 等連線的第一則 OPEN（最多 `limit`）並檢查格式。不合格時傳回要回的 ERROR。
pub async fn accept_open<R: FrameRead>(
    reader: &mut R,
    limit: Duration,
) -> Result<(Open, Service), Rejection> {
    let protocol = |message: &str| Rejection::new(frame::codes::PROTOCOL_ERROR, message);
    let first = tokio::time::timeout(limit, reader.recv())
        .await
        .map_err(|_| protocol("未在时限内收到连接请求"))?;
    match first {
        Ok(Some(Frame::Open(open))) => {
            let service = open.validate()?;
            Ok((open, service))
        }
        Ok(Some(_)) => Err(protocol("连接的第一则消息必须是 OPEN")),
        Ok(None) => Err(protocol("连接在请求之前关闭")),
        Err(error) => Err(protocol(&format!("无法读取连接请求：{error}"))),
    }
}

/// 回 ERROR 並關閉（握手失敗時）。
pub async fn refuse<R: FrameRead + 'static, W: FrameWrite>(
    reader: R,
    writer: W,
    rejection: &Rejection,
    close: Duration,
) {
    let (outbox, mut task) = channel::outbox(writer);
    outbox.send(rejection.frame());
    drop(outbox);
    if tokio::time::timeout(close, &mut task).await.is_err() {
        task.abort();
    }
    Inbox::spawn(reader).drain(close).await;
}

/// 開服務並轉送到結束（`open` 是 `accept_open` 檢查過的）。`command` 是設定好的服務（`git upload-pack <倉庫>` 之類，環境由呼叫端設定）；`ready`
/// 的窗口改成 `options.window`。`abort` 完成時（帶原因）由 A 這邊取消。
pub async fn serve<R, W, A>(
    reader: R,
    writer: W,
    open: &Open,
    ready: Ready,
    command: Command,
    options: Options,
    abort: A,
) -> io::Result<Served>
where
    R: FrameRead + 'static,
    W: FrameWrite,
    A: Future<Output = String> + Send,
{
    serve_with_group(
        reader,
        writer,
        open,
        ready,
        command,
        options,
        abort,
        |_| {},
        None,
    )
    .await
}

pub(super) async fn serve_with_group<R, W, A>(
    reader: R,
    writer: W,
    open: &Open,
    mut ready: Ready,
    mut command: Command,
    options: Options,
    abort: A,
    on_group: impl FnOnce(Option<u32>) + Send,
    may_stop: Option<&(dyn Fn() -> bool + Send + Sync)>,
) -> io::Result<Served>
where
    R: FrameRead + 'static,
    W: FrameWrite,
    A: Future<Output = String> + Send,
{
    let Some(service) = Service::parse(&open.service) else {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "不支持的服务"));
    };
    ready.v = frame::VERSION;
    ready.window = frame::clamp_window(options.window);
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(may_stop.is_none());
    #[cfg(unix)]
    command.process_group(0);
    #[cfg(unix)]
    let (mut child, group, stdin, stdout, stderr) = match command.spawn() {
        Ok(mut child) => {
            let group = child.id();
            let stdin = child.stdin.take().expect("stdin 已設為管線");
            let stdout = child.stdout.take().expect("stdout 已設為管線");
            let stderr = child.stderr.take().expect("stderr 已設為管線");
            (child, group, stdin, stdout, stderr)
        }
        Err(error) => {
            let rejection = Rejection::new(
                frame::codes::PROTOCOL_ERROR,
                format!("无法启动 {}：{error}", service.name()),
            );
            refuse(reader, writer, &rejection, options.close).await;
            return Err(error);
        }
    };
    #[cfg(windows)]
    let (mut child, group, win_job, stdin, stdout, stderr) =
        match win_job::spawn_in_private_job(command.as_std(), may_stop.is_none()) {
            Ok(spawned) => (
                spawned.waiter,
                Some(spawned.pid),
                spawned.job,
                spawned.stdin,
                spawned.stdout,
                spawned.stderr,
            ),
            Err(error) => {
                let rejection = Rejection::new(
                    frame::codes::PROTOCOL_ERROR,
                    format!("无法启动 {}：{error}", service.name()),
                );
                refuse(reader, writer, &rejection, options.close).await;
                return Err(error);
            }
        };
    #[cfg(not(any(unix, windows)))]
    let (mut child, group, stdin, stdout, stderr) = {
        let rejection = Rejection::new(
            frame::codes::PROTOCOL_ERROR,
            format!("此平台不支持启动 {}", service.name()),
        );
        refuse(reader, writer, &rejection, options.close).await;
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "此平台暂不支持共享文件夹",
        ));
    };
    #[cfg(unix)]
    let mut cleanup = ProcessGroup(group, may_stop);
    #[cfg(windows)]
    let mut cleanup = WinJobGuard(Some(std::sync::Arc::clone(&win_job)), may_stop);
    on_group(group);

    let mut inbox = Inbox::spawn(reader);
    let (outbox, writer) = channel::outbox(writer);
    let inbound = Inbound::new(ready.window);
    let credit = Credit::new(open.window);
    let activity = Activity::default();
    outbox.send(Frame::Ready(ready));

    let (sink_events, mut sink_rx) = mpsc::unbounded_channel();
    let sink = Sink::spawn(stdin, outbox.clone(), inbound.clone(), true, sink_events);
    let (source_events, mut source_rx) = mpsc::unbounded_channel();
    let source = channel::source(
        stdout,
        credit.clone(),
        outbox.clone(),
        activity.clone(),
        source_events,
    );
    let mut errors = forward_stderr(stderr, outbox.clone(), options.close);

    let started = tokio::time::Instant::now();
    let mut tick = tokio::time::interval(Duration::from_millis(250));
    tokio::pin!(abort);
    let (mut status, mut stdout_done, mut stderr_done) = (None, false, false);
    let (mut peer_eof, mut peer_gone, mut connected) = (false, false, true);
    let mut exited = false;
    let mut abort_done = false;
    let mut protected_timeout = false;
    let halted = || {
        options
            .halt
            .as_ref()
            .is_some_and(|halt| halt.load(Ordering::SeqCst))
    };
    let cancel_allowed = || may_stop.is_none_or(|check| check());
    let protocol = |outbox: &Outbox, message: &str| {
        outbox.send(Frame::error(
            frame::codes::PROTOCOL_ERROR,
            "传输协议出错，已中止",
        ));
        End::Protocol(message.to_string())
    };

    let end = loop {
        if exited && stdout_done && stderr_done {
            break End::Exited;
        }
        // 推送已進提交點或對方已送完輸入：斷線後仍把 Git 管線讀完，不能等已消失的 WINDOW。
        macro_rules! detach {
            () => {{
                connected = false;
                peer_gone = true;
                credit.close();
                if !peer_eof {
                    sink.eof();
                }
            }};
        }
        macro_rules! protocol_failure {
            ($why:expr) => {{
                if cancel_allowed() {
                    break protocol(&outbox, $why);
                }
                detach!();
                continue;
            }};
        }
        tokio::select! {
            biased;
            reason = &mut abort, if !abort_done => {
                abort_done = true;
                if cancel_allowed() {
                    outbox.send(Frame::cancel(reason.clone()));
                    break End::Aborted(reason);
                }
            }
            _ = tick.tick() => {
                if halted() {
                    outbox.send(Frame::cancel(super::flows::STOPPING));
                    break End::Aborted(super::flows::STOPPING.into());
                }
                if writer.is_finished() && connected {
                    if (service == Service::ReceivePack && peer_eof) || !cancel_allowed() { detach!(); }
                    else { break End::PeerGone; }
                }
                if !protected_timeout && started.elapsed() >= options.total {
                    if cancel_allowed() {
                        outbox.send(Frame::cancel("传输超过时限，已取消"));
                        break End::TimedOut;
                    }
                    protected_timeout = true;
                    detach!();
                }
                if connected && activity.idle() >= options.idle {
                    if cancel_allowed() {
                        outbox.send(Frame::cancel("传输长时间无数据，已取消"));
                        break End::Idle;
                    }
                    detach!();
                }
            }
            frame = inbox.recv(), if connected => match frame {
                Some(Ok(Frame::Data(bytes))) => {
                    if peer_eof { protocol_failure!("EOF 之后又收到数据"); }
                    if !inbound.receive(bytes.len()) { protocol_failure!("数据超出接收窗口"); }
                    activity.touch();
                    sink.data(bytes);
                }
                Some(Ok(Frame::Eof)) => {
                    if peer_eof { protocol_failure!("重复收到 EOF"); }
                    peer_eof = true;
                    sink.eof();
                }
                Some(Ok(Frame::Window(n))) => {
                    if !credit.grant(n) { protocol_failure!("确认的数据超出发送窗口"); }
                }
                Some(Ok(Frame::Cancel(cancel))) => {
                    if (service == Service::ReceivePack && peer_eof) || !cancel_allowed() { detach!(); }
                    else { break End::Cancelled(cancel.reason); }
                }
                Some(Ok(other)) => protocol_failure!(&format!("不该收到 {:?}", other.kind())),
                Some(Err(error)) if error.kind() == io::ErrorKind::InvalidData => protocol_failure!("传输帧格式有误"),
                Some(Err(_)) | None => {
                    if (service == Service::ReceivePack && peer_eof) || !cancel_allowed() { detach!(); }
                    else { break End::PeerGone; }
                }
            },
            result = child.wait(), if !exited => {
                exited = true;
                #[cfg(unix)]
                {
                    status = result.ok().and_then(|status| status.code());
                }
                #[cfg(windows)]
                {
                    status = result;
                }
            }
            Some(event) = source_rx.recv() => match event {
                SourceEvent::Eof | SourceEvent::Failed(_) => stdout_done = true,
            },
            // 服務先結束、不再讀 stdin：照樣回 WINDOW、丟掉資料（Sink 的 keep_acking）。
            Some(_) = sink_rx.recv() => {}
            _ = &mut errors, if !stderr_done => stderr_done = true,

        }
    };

    if end != End::Exited {
        sink.eof();
        #[cfg(unix)]
        {
            if !exited {
                status = stop_group(&mut child, group, options.grace).await;
            } else if let Some(group) = group.filter(|_| may_stop.is_none()) {
                // upload-pack 的組長已結束。接收的組長已被回收，編號可能屬於別的程序組，不再送訊號：由
                // `receive.lock` 確認 Git 的後代都已離開。
                let _ = crate::system::process::signal_group(
                    group,
                    crate::system::process::Signal::Kill,
                );
            }
        }
        #[cfg(windows)]
        {
            if !exited {
                status = win_job::stop_job(
                    &mut child,
                    &win_job,
                    options.grace,
                    halted() || may_stop.is_none_or(|check| check()),
                )
                .await;
            } else if may_stop.is_none() || halted() {
                let _ = win_job.terminate();
            }
        }
        source.abort();
        errors.abort();
    }
    sink.abort();
    #[cfg(unix)]
    {
        cleanup.0 = None;
    }
    #[cfg(windows)]
    {
        cleanup.0 = None;
    }
    Ok(Served {
        status,
        peer_eof,
        peer_gone,
        end,
        group,
        inbox,
        outbox,
        writer,
        close: options.close,
    })
}

// 若執行工作在正常收尾前被中止，只清理這條流建立的程序組。
#[cfg(unix)]
struct ProcessGroup<'a>(Option<u32>, Option<&'a (dyn Fn() -> bool + Send + Sync)>);
#[cfg(unix)]
impl Drop for ProcessGroup<'_> {
    fn drop(&mut self) {
        if let Some(group) = self.0.filter(|_| self.1.is_none_or(|check| check())) {
            let _ =
                crate::system::process::signal_group(group, crate::system::process::Signal::Kill);
        }
    }
}

#[cfg(windows)]
struct WinJobGuard<'a>(
    Option<std::sync::Arc<crate::system::job::Job>>,
    Option<&'a (dyn Fn() -> bool + Send + Sync)>,
);
#[cfg(windows)]
impl Drop for WinJobGuard<'_> {
    fn drop(&mut self) {
        if let Some(job) = self.0.take() {
            if self.1.is_none_or(|check| check()) {
                let _ = job.terminate();
            }
        }
    }
}

/// 結束服務的程序組：SIGTERM，`grace` 之後 SIGKILL，等程序組長結束。傳回退出碼。
#[cfg(unix)]
async fn stop_group(
    child: &mut tokio::process::Child,
    group: Option<u32>,
    grace: Duration,
) -> Option<i32> {
    use crate::system::process::{signal_group, Signal};
    let Some(group) = group else {
        let _ = child.start_kill();
        return child.wait().await.ok().and_then(|status| status.code());
    };
    let _ = signal_group(group, Signal::Terminate);
    // 先不要收組長：在送出最後一次訊號前保留它的 PID，避免對重用該數字的程序組送訊號。
    tokio::time::sleep(grace).await;
    let _ = signal_group(group, Signal::Kill);
    child.wait().await.ok().and_then(|status| status.code())
}

/// 把服務的 stderr 轉成 STDERR，最多 `STDERR_LIMIT`；其餘照樣讀完、不轉送。
fn forward_stderr<R: tokio::io::AsyncRead + Unpin + Send + 'static>(
    mut reader: R,
    outbox: Outbox,
    wait: Duration,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut buffer = vec![0u8; MAX_DATA];
        let mut forwarded = 0usize;
        let mut drop_rest = false;
        loop {
            let n = match reader.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(n) => n,
            };
            if drop_rest {
                continue;
            }
            let room = STDERR_LIMIT.saturating_sub(forwarded).min(n);
            if room > 0 {
                // 等待送出佇列有空位，避免高並發時 try_send 滿 64 框靜默丟棄 stderr；
                // 設時限以防對方停止讀取造成服務寫 stderr 死鎖，逾時或斷線後只讀完不轉送。
                match tokio::time::timeout(
                    wait,
                    outbox.send_wait(Frame::Stderr(buffer[..room].to_vec())),
                )
                .await
                {
                    Ok(true) => forwarded += room,
                    Ok(false) => drop_rest = true,
                    Err(_) => {
                        crate::log_warn!(
                            "共享文件夹服务标准错误转发超时（{} 秒），剩余输出将不再转发",
                            wait.as_secs()
                        );
                        drop_rest = true;
                    }
                }
            }
        }
    })
}

#[cfg(windows)]
mod win_job {
    use crate::system::job::Job;
    use std::{
        collections::BTreeMap,
        ffi::{OsStr, OsString},
        io,
        mem::{size_of, zeroed},
        os::windows::{
            ffi::OsStrExt,
            io::{AsRawHandle, FromRawHandle, OwnedHandle},
        },
        ptr::{null, null_mut},
        sync::Arc,
        time::Duration,
    };
    use tokio::sync::oneshot;
    use windows_sys::Win32::{
        Foundation::{
            CloseHandle, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, INVALID_HANDLE_VALUE,
        },
        Security::SECURITY_ATTRIBUTES,
        System::{
            Pipes::CreatePipe,
            Threading::{
                CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
                InitializeProcThreadAttributeList, UpdateProcThreadAttribute, WaitForSingleObject,
                CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT,
                INFINITE, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION,
                PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                STARTF_USESTDHANDLES, STARTUPINFOEXW,
            },
        },
    };

    pub(super) struct WinWaiter {
        rx: oneshot::Receiver<Option<i32>>,
    }

    impl WinWaiter {
        pub(super) async fn wait(&mut self) -> Option<i32> {
            (&mut self.rx).await.ok().flatten()
        }
    }

    pub(super) struct Spawned {
        pub(super) pid: u32,
        pub(super) job: Arc<Job>,
        pub(super) waiter: WinWaiter,
        pub(super) stdin: tokio::fs::File,
        pub(super) stdout: tokio::fs::File,
        pub(super) stderr: tokio::fs::File,
    }

    fn make_pipe(inherit_read: bool) -> io::Result<(OwnedHandle, OwnedHandle)> {
        let mut r: HANDLE = null_mut();
        let mut w: HANDLE = null_mut();
        let sa = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: null_mut(),
            bInheritHandle: 0,
        };
        // SAFETY: CreatePipe 寫入 r/w 兩端的新所有權 handle。
        if unsafe { CreatePipe(&mut r, &mut w, &sa, 0) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let read = unsafe { OwnedHandle::from_raw_handle(r) };
        let write = unsafe { OwnedHandle::from_raw_handle(w) };
        let target = if inherit_read {
            read.as_raw_handle()
        } else {
            write.as_raw_handle()
        };
        if unsafe { SetHandleInformation(target, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok((read, write))
    }

    fn quote_arg(arg: &OsStr) -> Vec<u16> {
        let units: Vec<u16> = arg.encode_wide().collect();
        let needs_quote = units.is_empty()
            || units
                .iter()
                .any(|&u| u == b' ' as u16 || u == b'\t' as u16 || u == b'"' as u16);
        if !needs_quote {
            return units;
        }
        let mut out = Vec::with_capacity(units.len() + 2);
        out.push(b'"' as u16);
        let mut backslashes = 0usize;
        for u in units {
            if u == b'\\' as u16 {
                backslashes += 1;
            } else if u == b'"' as u16 {
                for _ in 0..(backslashes * 2 + 1) {
                    out.push(b'\\' as u16);
                }
                out.push(b'"' as u16);
                backslashes = 0;
            } else {
                for _ in 0..backslashes {
                    out.push(b'\\' as u16);
                }
                backslashes = 0;
                out.push(u);
            }
        }
        for _ in 0..(backslashes * 2) {
            out.push(b'\\' as u16);
        }
        out.push(b'"' as u16);
        out
    }

    fn build_cmdline(cmd: &std::process::Command) -> Vec<u16> {
        let mut line = quote_arg(cmd.get_program());
        for arg in cmd.get_args() {
            line.push(b' ' as u16);
            line.extend(quote_arg(arg));
        }
        line.push(0);
        line
    }

    fn build_env_block(cmd: &std::process::Command) -> Vec<u16> {
        // isolated_git_cmd 總是先 env_clear()；只收集顯式保留的鍵值並依大寫序排序。
        let mut vars: BTreeMap<String, (OsString, OsString)> = BTreeMap::new();
        for (k, v) in cmd.get_envs() {
            let sort_key = k.to_string_lossy().to_ascii_uppercase();
            if let Some(val) = v {
                vars.insert(sort_key, (k.to_os_string(), val.to_os_string()));
            } else {
                vars.remove(&sort_key);
            }
        }
        let mut block = Vec::new();
        for (_, (k, v)) in vars {
            block.extend(k.encode_wide());
            block.push(b'=' as u16);
            block.extend(v.encode_wide());
            block.push(0);
        }
        if block.is_empty() {
            block.push(0);
        }
        block.push(0);
        block
    }

    struct AttrList {
        buf: Vec<u64>,
        initialized: bool,
    }

    impl Drop for AttrList {
        fn drop(&mut self) {
            if self.initialized {
                // SAFETY: buf 已由 InitializeProcThreadAttributeList 初始化。
                unsafe {
                    DeleteProcThreadAttributeList(
                        self.buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST
                    );
                }
            }
        }
    }

    /// 以 `PROC_THREAD_ATTRIBUTE_JOB_LIST` + `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 原子啟動子程序：
    /// 無法加入私有不可 breakaway Job 時絕不啟動，且只繼承三個 stdio 管道句柄。
    pub(super) fn spawn_in_private_job(
        cmd: &std::process::Command,
        kill_on_close: bool,
    ) -> io::Result<Spawned> {
        let job = Arc::new(Job::anonymous()?);
        job.set_limits(kill_on_close)?;

        let (stdin_r, stdin_w) = make_pipe(true)?;
        let (stdout_r, stdout_w) = make_pipe(false)?;
        let (stderr_r, stderr_w) = make_pipe(false)?;

        let mut attr_size = 0usize;
        unsafe { InitializeProcThreadAttributeList(null_mut(), 2, 0, &mut attr_size) };
        if attr_size == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut attrs = AttrList {
            buf: vec![0u64; attr_size.div_ceil(size_of::<u64>())],
            initialized: false,
        };
        let list_ptr = attrs.buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
        if unsafe { InitializeProcThreadAttributeList(list_ptr, 2, 0, &mut attr_size) } == 0 {
            return Err(io::Error::last_os_error());
        }
        attrs.initialized = true;

        let mut job_list: [HANDLE; 1] = [job.raw_handle()];
        if unsafe {
            UpdateProcThreadAttribute(
                list_ptr,
                0,
                PROC_THREAD_ATTRIBUTE_JOB_LIST as usize,
                job_list.as_mut_ptr().cast(),
                size_of::<HANDLE>(),
                null_mut(),
                null(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }

        let mut handle_list: [HANDLE; 3] = [
            stdin_r.as_raw_handle(),
            stdout_w.as_raw_handle(),
            stderr_w.as_raw_handle(),
        ];
        if unsafe {
            UpdateProcThreadAttribute(
                list_ptr,
                0,
                PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
                handle_list.as_mut_ptr().cast(),
                size_of::<[HANDLE; 3]>(),
                null_mut(),
                null(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }

        let mut si: STARTUPINFOEXW = unsafe { zeroed() };
        si.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdInput = stdin_r.as_raw_handle();
        si.StartupInfo.hStdOutput = stdout_w.as_raw_handle();
        si.StartupInfo.hStdError = stderr_w.as_raw_handle();
        si.lpAttributeList = list_ptr;

        let mut cmdline = build_cmdline(cmd);
        let env_block = build_env_block(cmd);
        let cwd_wide: Option<Vec<u16>> = cmd
            .get_current_dir()
            .map(|p| p.as_os_str().encode_wide().chain(Some(0)).collect());
        let mut pi: PROCESS_INFORMATION = unsafe { zeroed() };

        // SAFETY: 所有指標在 CreateProcessW 期間有效；EXTENDED_STARTUPINFO_PRESENT 啟用 Job 與句柄白名單。
        let ok = unsafe {
            CreateProcessW(
                null(),
                cmdline.as_mut_ptr(),
                null(),
                null(),
                1,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
                env_block.as_ptr().cast(),
                cwd_wide.as_ref().map_or(null(), |w| w.as_ptr()),
                &mut si.StartupInfo,
                &mut pi,
            )
        };
        // 子端管道由子程序接手，父程序立即釋放。
        drop(stdin_r);
        drop(stdout_w);
        drop(stderr_w);
        drop(attrs);
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        if !pi.hThread.is_null() && pi.hThread != INVALID_HANDLE_VALUE {
            unsafe { CloseHandle(pi.hThread) };
        }
        let process = unsafe { OwnedHandle::from_raw_handle(pi.hProcess) };
        let pid = pi.dwProcessId;

        let (tx, rx) = oneshot::channel();
        std::thread::Builder::new()
            .name(format!("pool-win-wait-{pid}"))
            .spawn(move || {
                // SAFETY: process 句柄為本執行緒獨佔。
                unsafe { WaitForSingleObject(process.as_raw_handle(), INFINITE) };
                let mut code = 0u32;
                let status =
                    if unsafe { GetExitCodeProcess(process.as_raw_handle(), &mut code) } != 0 {
                        Some(code as i32)
                    } else {
                        None
                    };
                let _ = tx.send(status);
            })
            .map_err(io::Error::other)?;

        Ok(Spawned {
            pid,
            job,
            waiter: WinWaiter { rx },
            stdin: tokio::fs::File::from_std(std::fs::File::from(stdin_w)),
            stdout: tokio::fs::File::from_std(std::fs::File::from(stdout_r)),
            stderr: tokio::fs::File::from_std(std::fs::File::from(stderr_r)),
        })
    }

    pub(super) async fn stop_job(
        waiter: &mut WinWaiter,
        job: &Job,
        grace: Duration,
        allow_terminate: bool,
    ) -> Option<i32> {
        if let Ok(code) = tokio::time::timeout(grace, waiter.wait()).await {
            if allow_terminate {
                let _ = job.terminate();
            }
            return code;
        }
        if allow_terminate {
            let _ = job.terminate();
        }
        tokio::time::timeout(Duration::from_secs(5), waiter.wait())
            .await
            .ok()
            .flatten()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::channel::{StreamRead, StreamWrite};
    use super::*;

    /// 接收的組長已被回收，後代還拿著標準輸出：停止時不再對那個編號送訊號，後代由 `receive.lock` 確認。
    #[tokio::test]
    async fn stopping_after_the_leader_is_reaped_does_not_signal_its_group() {
        let dir = tempfile::tempdir().unwrap();
        let alive = dir.path().join("alive");
        std::fs::write(&alive, "").unwrap();
        let mut command = Command::new("sh");
        command
            .args([
                "-c",
                "(while [ -f \"$1\" ]; do sleep .02; done) & exit 0",
                "sh",
            ])
            .arg(&alive);
        let halt = Arc::new(AtomicBool::new(false));
        let (near, _far) = tokio::io::duplex(1 << 16);
        let (reader, writer) = tokio::io::split(near);
        let open = Open {
            branches: true,
            v: frame::VERSION,
            service: "git-receive-pack".into(),
            folder: "folder".into(),
            git_protocol: None,
            window: frame::DEFAULT_WINDOW,
            session: None,
            server: None,
            via: None,
        };
        let ready = Ready {
            source: Default::default(),
            v: frame::VERSION,
            stream: "stream-test".into(),
            head: None,
            window: frame::DEFAULT_WINDOW,
            limits: Default::default(),
        };
        let group = std::sync::Mutex::new(None);
        let exists = |group: u32| {
            // SAFETY：訊號 0 只檢查存在，不送訊號。
            unsafe { libc::kill(-(group as i32), 0) == 0 }
        };
        let served = serve_with_group(
            StreamRead(reader),
            StreamWrite(writer),
            &open,
            ready,
            command,
            Options {
                halt: Some(Arc::clone(&halt)),
                ..Options::default()
            },
            std::future::pending::<String>(),
            |id| *group.lock().unwrap() = id,
            Some(&|| false),
        );
        let stop = async {
            // 等組長結束並被回收，再要求停止。
            loop {
                tokio::time::sleep(Duration::from_millis(100)).await;
                let leader = group.lock().unwrap().unwrap() as i32;
                // SAFETY：訊號 0 只檢查存在，不送訊號。
                if unsafe { libc::kill(leader, 0) } != 0 {
                    break;
                }
            }
            halt.store(true, Ordering::SeqCst);
        };
        let (served, ()) = tokio::time::timeout(Duration::from_secs(20), async {
            tokio::join!(served, stop)
        })
        .await
        .unwrap();
        let served = served.unwrap();
        assert_eq!(
            served.end,
            End::Aborted(super::super::flows::STOPPING.into())
        );
        let group = served.group.unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(exists(group), "後代被送了訊號");
        std::fs::remove_file(&alive).unwrap();
        tokio::time::timeout(Duration::from_secs(20), async {
            while exists(group) {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
    }
}
