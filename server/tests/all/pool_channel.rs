//! 核心池 helper 與通道整合測試。
//!
//! 程序內的假 A（本機端點加上 `pool::service`）配真的 git 與真的 `pool-helper`，只用暫存目錄裡的合成倉庫：
//! 子程序的環境全部清空，只帶 PATH、隔離的 HOME、`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`。

use futures_util::{future::BoxFuture, FutureExt};
use std::{
    future::Future,
    io,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tap_code_server::pool::{
    channel::{self, FrameRead, Inbox, Outbox, StreamRead, StreamWrite},
    frame::{self, Exit, Frame, Limits, Open, Ready},
    service::{self, End, Options},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{
        unix::{OwnedReadHalf, OwnedWriteHalf},
        UnixListener, UnixStream,
    },
    process::{Child, ChildStdin, ChildStdout, Command},
    task::JoinHandle,
};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");
const SERVER_ID: &str = "6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b";
const FOLDER_ID: &str = "0b9d7c4e-5f1a-4c2b-9e3d-7a6b5c4d3e2f";
const WAIT: Duration = Duration::from_secs(30);

type Reader = StreamRead<OwnedReadHalf>;
type Writer = StreamWrite<OwnedWriteHalf>;

/// 假 A 收到的東西與轉送的結果。
#[derive(Clone, Debug)]
enum Record {
    Open(Open),
    Rejected(&'static str),
    Received(Frame),
    Served {
        end: End,
        status: Option<i32>,
        group: Option<u32>,
    },
}

#[derive(Clone, Default)]
struct Log(Arc<Mutex<Vec<Record>>>);

impl Log {
    fn push(&self, record: Record) {
        self.0.lock().unwrap().push(record);
    }

    fn all(&self) -> Vec<Record> {
        self.0.lock().unwrap().clone()
    }

    fn opens(&self) -> Vec<Open> {
        self.all()
            .into_iter()
            .filter_map(|record| match record {
                Record::Open(open) => Some(open),
                _ => None,
            })
            .collect()
    }

    fn served(&self) -> Vec<(End, Option<i32>, Option<u32>)> {
        self.all()
            .into_iter()
            .filter_map(|record| match record {
                Record::Served { end, status, group } => Some((end, status, group)),
                _ => None,
            })
            .collect()
    }

    /// 等到 `pick` 從紀錄裡挑得出東西（最多 `WAIT`）。
    async fn until<T>(&self, what: &str, pick: impl Fn(&[Record]) -> Option<T>) -> T {
        let deadline = Instant::now() + WAIT;
        loop {
            if let Some(found) = pick(&self.all()) {
                return found;
            }
            assert!(Instant::now() < deadline, "等不到{what}：{:?}", self.all());
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// 等第 `n` 個轉送結果（從 1 起算）。
    async fn nth_served(&self, n: usize) -> (End, Option<i32>, Option<u32>) {
        self.until("转送结果", |_| self.served().get(n - 1).cloned())
            .await
    }

    async fn cancel(&self) -> String {
        self.until("CANCEL", |records| {
            records.iter().find_map(|record| match record {
                Record::Received(Frame::Cancel(cancel)) => Some(cancel.reason.clone()),
                _ => None,
            })
        })
        .await
    }
}

/// 一條已收過 OPEN 的連線。
struct Conn {
    open: Open,
    reader: Reader,
    writer: Writer,
    log: Log,
}

type Handler = Arc<dyn Fn(Conn) -> BoxFuture<'static, ()> + Send + Sync>;

/// 一個測試的暫存環境：資料目錄（本機端點）、包裝腳本、隔離的 HOME。
struct Lab {
    /// FIFO 的寫端：測試程序在時一直開著（見 `lingering`）。放在 `_dir` 前面，先關再刪目錄。
    _alive: std::fs::File,
    alive: PathBuf,
    _dir: tempfile::TempDir,
    root: PathBuf,
    data: PathBuf,
    home: PathBuf,
    path: String,
    url: String,
    log: Log,
    task: Option<JoinHandle<()>>,
}

impl Drop for Lab {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let (data, home, bin) = (root.join("data"), root.join("home"), root.join("bin"));
        for folder in [&data, &home, &bin] {
            std::fs::create_dir_all(folder).unwrap();
        }
        let wrapper = bin.join("git-remote-tap-pool");
        std::fs::write(
            &wrapper,
            format!(
                "#!/bin/sh\nexec '{SERVER}' --data-dir '{}' pool-helper \"$@\"\n",
                data.display()
            ),
        )
        .unwrap();
        set_mode(&wrapper, 0o755);
        let path = format!(
            "{}:{}",
            bin.display(),
            std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into())
        );
        let alive = root.join("alive");
        let fifo = std::ffi::CString::new(alive.as_os_str().as_encoded_bytes()).unwrap();
        // SAFETY：只在自己的暫存目錄建一個 FIFO。
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        // 讀寫一起開：FIFO 不會因為還沒有讀的一方而卡住。
        let writer = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&alive)
            .unwrap();
        Self {
            _alive: writer,
            alive,
            _dir: dir,
            root,
            data,
            home,
            path,
            url: format!("tap-pool://{SERVER_ID}/{FOLDER_ID}"),
            log: Log::default(),
            task: None,
        }
    }

    /// 開假 A 的本機端點：每條連線先等 OPEN（最多 `open_limit`），合格的交給 `handler`。
    fn serve_with(&mut self, handler: Handler, open_limit: Duration) {
        let socket = tap_code_server::sockets::fitted(&self.data.join("pool.sock"));
        tap_code_server::sockets::prepare(&socket, true).unwrap();
        let listener = UnixListener::bind(&socket).unwrap();
        let log = self.log.clone();
        self.task = Some(tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (handler, log) = (handler.clone(), log.clone());
                tokio::spawn(async move {
                    let (read, write) = stream.into_split();
                    let mut reader = StreamRead(read);
                    match service::accept_open(&mut reader, open_limit).await {
                        Ok((open, _)) => {
                            log.push(Record::Open(open.clone()));
                            let writer = StreamWrite(write);
                            handler(Conn {
                                open,
                                reader,
                                writer,
                                log,
                            })
                            .await;
                        }
                        Err(rejection) => {
                            log.push(Record::Rejected(rejection.code));
                            let close = frame::CLOSE_TIMEOUT;
                            service::refuse(reader, StreamWrite(write), &rejection, close).await;
                        }
                    }
                });
            }
        }));
    }

    /// 一直不結束的服務（自己再開一個子程序）：兩個 `cat` 讀 Lab 的 FIFO，只有被整組結束才會消失；測試程序
    /// 不在了（含被強制結束）FIFO 的寫端跟著關閉，兩個 `cat` 讀到結尾自己退出，不留下程序。
    fn lingering(&self, options: Options) -> Handler {
        shell(
            options,
            r#"cat "$1" >/dev/null & cat "$1" >/dev/null"#,
            vec![self.alive.display().to_string()],
        )
    }

    fn serve(&mut self, handler: Handler) {
        self.serve_with(handler, frame::OPEN_TIMEOUT);
    }

    /// 清空環境、只帶隔離的 git 設定。
    fn isolate(&self, command: &mut Command) {
        command
            .env_clear()
            .env("PATH", &self.path)
            .env("HOME", &self.home)
            .env("LANG", "C")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_AUTHOR_NAME", "pool test")
            .env("GIT_AUTHOR_EMAIL", "pool@example.invalid")
            .env("GIT_COMMITTER_NAME", "pool test")
            .env("GIT_COMMITTER_EMAIL", "pool@example.invalid")
            .current_dir(&self.root)
            .kill_on_drop(true);
    }

    fn git_command(&self, args: &[&str]) -> Command {
        let mut command = Command::new("git");
        self.isolate(&mut command);
        command.args(args);
        command
    }

    /// 跑 git，要求成功，傳回 stdout。
    async fn git(&self, args: &[&str]) -> String {
        let output = self.git_output(args).await;
        assert!(
            output.status.success(),
            "git {args:?} 失败：{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }

    async fn git_output(&self, args: &[&str]) -> std::process::Output {
        let output = self.git_command(args).output();
        tokio::time::timeout(Duration::from_secs(120), output)
            .await
            .expect("git 超时")
            .unwrap()
    }

    /// 直接叫起 helper（不經 git），stdio 全部是管線。
    fn helper_command(&self, url: &str) -> Command {
        let mut command = Command::new(SERVER);
        self.isolate(&mut command);
        command
            .arg("--data-dir")
            .arg(&self.data)
            .args(["pool-helper", "origin", url])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        command
    }

    fn helper(&self) -> Helper {
        Helper::start(self.helper_command(&self.url))
    }

    fn helper_env(&self, env: &[(&str, &str)]) -> Helper {
        let mut command = self.helper_command(&self.url);
        command.envs(env.iter().copied());
        Helper::start(command)
    }

    /// A 的 bare 倉庫（`a.git`）與往裡面推的工作目錄（`a-work`），各有一個提交。
    async fn seed(&self) -> (PathBuf, PathBuf) {
        let bare = self.root.join("a.git");
        let work = self.root.join("a-work");
        self.git(&["init", "-q", "--bare", "-b", "main", path(&bare)])
            .await;
        self.git(&["init", "-q", "-b", "main", path(&work)]).await;
        std::fs::write(work.join("README.md"), "核心池测试\n").unwrap();
        std::fs::create_dir_all(work.join("assets")).unwrap();
        std::fs::write(work.join("assets/noise.bin"), noise(1 << 20, 7)).unwrap();
        self.commit(&work, "first").await;
        self.git(&["-C", path(&work), "remote", "add", "origin", path(&bare)])
            .await;
        self.git(&["-C", path(&work), "push", "-q", "origin", "main"])
            .await;
        (bare, work)
    }

    async fn commit(&self, work: &Path, message: &str) {
        self.git(&["-C", path(work), "add", "-A"]).await;
        self.git(&["-C", path(work), "commit", "-q", "-m", message])
            .await;
    }

    async fn rev(&self, repo: &Path, rev: &str) -> String {
        self.git(&["-C", path(repo), "rev-parse", rev])
            .await
            .trim()
            .to_string()
    }

    /// 用 `git upload-pack`／`git receive-pack` 服務 `repo` 的 A。
    fn git_service(&self, repo: &Path, options: Options) -> Handler {
        let (repo, home, path) = (repo.to_path_buf(), self.home.clone(), self.path.clone());
        let root = self.root.clone();
        run(options, move |open| {
            let mut command = Command::new("git");
            command
                .env_clear()
                .env("PATH", &path)
                .env("HOME", &home)
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .current_dir(&root);
            if let Some(protocol) = &open.git_protocol {
                command.env("GIT_PROTOCOL", protocol);
            }
            let service = match open.service.as_str() {
                "git-receive-pack" => "receive-pack",
                _ => "upload-pack",
            };
            command.arg(service).arg(&repo);
            command
        })
    }
}

/// 跑 `build` 建的命令轉送；服務自己結束時送 EXIT（服務的退出碼），否則直接關閉。
fn run(options: Options, build: impl Fn(&Open) -> Command + Send + Sync + 'static) -> Handler {
    let build = Arc::new(build);
    Arc::new(move |conn: Conn| {
        let (options, build) = (options.clone(), build.clone());
        async move {
            let mut command = build(&conn.open);
            command.kill_on_drop(true);
            let ready = ready(frame::DEFAULT_WINDOW);
            let served = service::serve(
                conn.reader,
                conn.writer,
                &conn.open,
                ready,
                command,
                options,
                std::future::pending::<String>(),
            )
            .await;
            let Ok(served) = served else {
                return;
            };
            conn.log.push(Record::Served {
                end: served.end.clone(),
                status: served.status,
                group: served.group,
            });
            if served.end == End::Exited {
                let code = served.status.unwrap_or(128);
                served
                    .exit(Exit {
                        code,
                        tx: None,
                        state: None,
                    })
                    .await;
            } else {
                served.close().await;
            }
        }
        .boxed()
    })
}

/// 跑 `sh -c <script>`（`$1` 起是 `args`）的服務。
fn shell(options: Options, script: &'static str, args: Vec<String>) -> Handler {
    run(options, move |_| {
        let mut command = Command::new("sh");
        command.arg("-c").arg(script).arg("sh").args(&args);
        command
    })
}

/// 自己寫劇本的 A：拿到收發兩頭；收到的每則都記進紀錄。
fn script<F, Fut>(play: F) -> Handler
where
    F: Fn(Open, Outbox) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = ()> + Send + 'static,
{
    let play = Arc::new(play);
    Arc::new(move |conn: Conn| {
        let play = play.clone();
        async move {
            let Conn {
                open,
                reader,
                writer,
                log,
            } = conn;
            let recorder = record(reader, log);
            let (outbox, mut task) = channel::outbox(writer);
            play(open, outbox).await;
            // 劇本放掉送出佇列之後半關閉，讀到對方也關閉。
            let _ = tokio::time::timeout(frame::CLOSE_TIMEOUT, &mut task).await;
            let _ = tokio::time::timeout(frame::CLOSE_TIMEOUT, recorder).await;
        }
        .boxed()
    })
}

fn record(mut reader: Reader, log: Log) -> JoinHandle<()> {
    tokio::spawn(async move {
        while let Ok(Some(frame)) = reader.recv().await {
            log.push(Record::Received(frame));
        }
    })
}

/// 回 ERROR 的 A。
fn refuse(code: &'static str, message: &'static str) -> Handler {
    script(move |_, outbox| async move {
        outbox.send(Frame::error(code, message));
    })
}

fn ready(window: u32) -> Ready {
    Ready {
        source: Default::default(),
        v: frame::VERSION,
        stream: "stream-test".into(),
        head: None,
        window,
        limits: Limits::default(),
    }
}

fn exit(code: i32) -> Frame {
    Frame::Exit(Exit {
        code,
        tx: None,
        state: None,
    })
}

/// 直接叫起的 helper：送命令、等 READY 的空行、看退出碼與 stderr。
struct Helper {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: Option<ChildStdout>,
    stderr: JoinHandle<Vec<u8>>,
}

struct Ended {
    code: Option<i32>,
    stdout: Vec<u8>,
    stderr: String,
}

impl Helper {
    fn start(mut command: Command) -> Self {
        let mut child = command.spawn().unwrap();
        let mut stderr = child.stderr.take().unwrap();
        let stderr = tokio::spawn(async move {
            let mut buffer = Vec::new();
            let _ = stderr.read_to_end(&mut buffer).await;
            buffer
        });
        Self {
            stdin: child.stdin.take(),
            stdout: child.stdout.take(),
            child,
            stderr,
        }
    }

    async fn send(&mut self, bytes: &[u8]) {
        let stdin = self.stdin.as_mut().unwrap();
        stdin.write_all(bytes).await.unwrap();
        stdin.flush().await.unwrap();
    }

    /// 等 helper 回 git 的那個空行（READY 之後才有）。
    async fn ready_line(&mut self) {
        let mut byte = [0u8; 1];
        let stdout = self.stdout.as_mut().unwrap();
        tokio::time::timeout(WAIT, stdout.read_exact(&mut byte))
            .await
            .expect("等不到就绪的空行")
            .unwrap();
        assert_eq!(&byte, b"\n");
    }

    async fn connect(&mut self, service: &str) {
        self.send(format!("connect {service}\n").as_bytes()).await;
        self.ready_line().await;
    }

    /// 等 helper 自己退出（stdin 照樣開著），同時讀完 stdout 與 stderr。
    async fn end(mut self) -> Ended {
        let stdout = self.stdout.take().map(|mut stdout| {
            tokio::spawn(async move {
                let mut buffer = Vec::new();
                let _ = stdout.read_to_end(&mut buffer).await;
                buffer
            })
        });
        let status = tokio::time::timeout(WAIT, self.child.wait())
            .await
            .expect("helper 没有自己退出")
            .unwrap();
        drop(self.stdin.take());
        let stdout = match stdout {
            Some(task) => task.await.unwrap(),
            None => Vec::new(),
        };
        Ended {
            code: status.code(),
            stdout,
            stderr: String::from_utf8_lossy(&self.stderr.await.unwrap()).into_owned(),
        }
    }

    fn signal(&self, signal: i32) {
        let pid = self.child.id().unwrap() as i32;
        // SAFETY：只對自己開的 helper 送訊號。
        assert_eq!(unsafe { libc::kill(pid, signal) }, 0);
    }
}

fn path(path: &Path) -> &str {
    path.to_str().unwrap()
}

fn set_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
}

/// 不能壓縮的合成資料（xorshift）。
fn noise(size: usize, seed: u64) -> Vec<u8> {
    let mut state = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    let mut out = Vec::with_capacity(size + 8);
    while out.len() < size {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        out.extend_from_slice(&state.to_le_bytes());
    }
    out.truncate(size);
    out
}

/// 服務的程序組（含它開的子程序）已全部不在。
async fn group_gone(group: Option<u32>) {
    let group = group.expect("没有程序组") as i32;
    let deadline = Instant::now() + WAIT;
    loop {
        // SAFETY：訊號 0 只檢查存在，不送訊號。
        let missing = unsafe { libc::kill(-group, 0) } != 0
            && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if missing {
            return;
        }
        assert!(Instant::now() < deadline, "程序组 {group} 仍在");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

// ---------------------------------------------------------------- helper

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_answers_capabilities_and_rejects_bad_input() {
    let lab = Lab::new();

    let mut helper = lab.helper();
    helper.send(b"capabilities\n").await;
    let mut answer = [0u8; 9];
    let stdout = helper.stdout.as_mut().unwrap();
    tokio::time::timeout(WAIT, stdout.read_exact(&mut answer))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&answer, b"connect\n\n");
    helper.send(b"\n").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(0));
    assert!(ended.stdout.is_empty(), "空行之后不该再写");

    for (line, message) in [
        ("list\n", "不支持的命令"),
        ("fetch 0000 HEAD\n", "不支持的命令"),
        ("connect git-upload-archive\n", "不支持的服务"),
    ] {
        let mut helper = lab.helper();
        helper.send(line.as_bytes()).await;
        let ended = helper.end().await;
        assert_eq!(ended.code, Some(128), "{line}");
        assert!(ended.stdout.is_empty(), "{line}");
        assert!(ended.stderr.contains(message), "{line}：{}", ended.stderr);
    }

    for url in [
        "tap-pool://not-a-uuid/x".to_string(),
        format!("tap-pool://{SERVER_ID}/../../etc"),
        format!("https://{SERVER_ID}/{FOLDER_ID}"),
    ] {
        // 網址不對時 helper 不讀 stdin 就退出。
        let ended = Helper::start(lab.helper_command(&url)).end().await;
        assert_eq!(ended.code, Some(128), "{url}");
        assert!(ended.stdout.is_empty(), "{url}");
        assert!(ended.stderr.contains("网址格式有误"), "{}", ended.stderr);
    }

    // 本機執行內核沒開端點。
    let mut helper = lab.helper();
    helper.send(b"connect git-upload-pack\n").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(128));
    assert!(ended.stdout.is_empty());
    assert!(
        ended.stderr.contains("本机执行内核未运行"),
        "{}",
        ended.stderr
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_sends_open_with_its_choices_and_exits_128_on_error() {
    let mut lab = Lab::new();
    lab.serve(refuse(frame::codes::NOT_SHARED, "找不到这个共享文件夹"));

    let cases: [(&str, &[(&str, &str)]); 7] = [
        ("git-upload-pack", &[]),
        ("git-upload-pack", &[("GIT_PROTOCOL", "version=1")]),
        ("git-receive-pack", &[("GIT_PROTOCOL", "version=2")]),
        ("git-upload-pack", &[("TAP_CODE_POOL_WINDOW", "1")]),
        ("git-upload-pack", &[("TAP_CODE_POOL_WINDOW", "4294967295")]),
        ("git-upload-pack", &[("TAP_CODE_POOL_WINDOW", "abc")]),
        ("git-upload-pack", &[("TAP_CODE_SESSION", "session-1")]),
    ];
    for (service, env) in cases {
        let mut helper = lab.helper_env(env);
        helper.send(format!("connect {service}\n").as_bytes()).await;
        let ended = helper.end().await;
        assert_eq!(ended.code, Some(128), "{env:?}");
        assert!(ended.stdout.is_empty(), "ERROR 时不回 git 空行：{env:?}");
        assert!(
            ended.stderr.contains("找不到这个共享文件夹"),
            "{}",
            ended.stderr
        );
    }

    let opens = lab.log.opens();
    assert_eq!(opens.len(), 7);
    for open in &opens {
        assert_eq!(open.v, frame::VERSION);
        assert_eq!(open.folder, FOLDER_ID);
        assert_eq!(open.server.as_deref(), Some(SERVER_ID));
        assert_eq!(open.via, None);
    }
    let services: Vec<_> = opens.iter().map(|open| open.service.as_str()).collect();
    assert_eq!(services[2], "git-receive-pack");
    let protocols: Vec<_> = opens
        .iter()
        .map(|open| open.git_protocol.as_deref())
        .collect();
    // 沒有 GIT_PROTOCOL、也沒設 protocol.version：與 git 的預設一樣用 v2；receive-pack 一律不帶。
    assert_eq!(protocols[0], Some("version=2"));
    assert_eq!(protocols[1], Some("version=1"));
    assert_eq!(protocols[2], None);
    let windows: Vec<_> = opens.iter().map(|open| open.window).collect();
    assert_eq!(windows[0], frame::DEFAULT_WINDOW);
    assert_eq!(windows[3], frame::MIN_WINDOW);
    assert_eq!(windows[4], frame::MAX_WINDOW);
    assert_eq!(windows[5], frame::DEFAULT_WINDOW);
    assert_eq!(opens[0].session, None);
    assert_eq!(opens[6].session.as_deref(), Some("session-1"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_picks_git_protocol_from_protocol_version() {
    let mut lab = Lab::new();
    let (bare, _) = lab.seed().await;
    lab.serve(lab.git_service(&bare, Options::default()));

    for (version, expected) in [
        (Some("0"), None),
        (Some("1"), Some("version=1")),
        (Some("2"), Some("version=2")),
        (None, Some("version=2")),
    ] {
        let config = version.map(|version| format!("protocol.version={version}"));
        let mut args = Vec::new();
        if let Some(config) = &config {
            args.extend(["-c", config.as_str()]);
        }
        let local = [args.clone(), vec!["ls-remote", path(&bare)]].concat();
        let pooled = [args.clone(), vec!["ls-remote", lab.url.as_str()]].concat();
        let want = lab.git(&local).await;
        let got = lab.git(&pooled).await;
        assert_eq!(got, want, "protocol.version={version:?}");
        assert!(got.contains("refs/heads/main"));
        let open = lab.log.opens().last().cloned().unwrap();
        assert_eq!(open.git_protocol.as_deref(), expected, "{version:?}");
    }
    let served = lab.log.served();
    assert_eq!(served.len(), 4);
    for (end, status, group) in served {
        assert_eq!((end, status), (End::Exited, Some(0)));
        group_gone(group).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_exits_on_exit_even_with_stdin_open() {
    let mut lab = Lab::new();
    lab.serve(script(|open, outbox| async move {
        outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
        outbox.send(Frame::Stderr(b"tap-pool: done\n".to_vec()));
        // 第二條流回非零的退出碼。
        let code = if open.session.is_some() { 7 } else { 0 };
        outbox.send(exit(code));
    }));

    let mut helper = lab.helper();
    helper.connect("git-upload-pack").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(0));
    assert!(ended.stdout.is_empty());
    assert!(ended.stderr.contains("tap-pool: done"));

    let mut helper = lab.helper_env(&[("TAP_CODE_SESSION", "second")]);
    helper.connect("git-receive-pack").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(1), "EXIT 非零时退出 1");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_reports_unconfirmed_result_when_connection_drops_before_exit() {
    let mut lab = Lab::new();
    lab.serve(script(|_, outbox| async move {
        outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }));
    let mut helper = lab.helper();
    helper.connect("git-receive-pack").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(1));
    assert!(ended.stderr.contains("结果待确认"), "{}", ended.stderr);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_cancels_on_signals_and_a_ends_the_process_group() {
    for signal in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
        let mut lab = Lab::new();
        // 服務自己再開一個子程序：取消時整組都要結束。
        lab.serve(lab.lingering(Options::default()));
        let mut helper = lab.helper();
        helper.connect("git-upload-pack").await;
        helper.signal(signal);
        let ended = helper.end().await;
        assert_eq!(
            ended.code,
            Some(130),
            "signal {signal}：{}；{:?}",
            ended.stderr,
            lab.log.all()
        );
        let (end, _, group) = lab.log.nth_served(1).await;
        assert_eq!(end, End::Cancelled("本机的 git 已取消".into()));
        group_gone(group).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn signal_exit_code_survives_a_closing_right_after_cancel() {
    let mut lab = Lab::new();
    // A 一收到 CANCEL 就關閉連線：helper 的「停下」與「連線已關」幾乎同時就緒，退出碼仍要照訊號。
    lab.serve(Arc::new(|conn: Conn| {
        async move {
            let mut inbox = Inbox::spawn(conn.reader);
            let (outbox, writer) = channel::outbox(conn.writer);
            outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
            while let Some(Ok(frame)) = inbox.recv().await {
                if let Frame::Cancel(cancel) = frame {
                    conn.log.push(Record::Received(Frame::Cancel(cancel)));
                    break;
                }
            }
            drop(outbox);
            let _ = writer.await;
        }
        .boxed()
    }));
    for round in 0..10 {
        let mut helper = lab.helper();
        helper.connect("git-upload-pack").await;
        helper.signal(libc::SIGTERM);
        let ended = helper.end().await;
        assert_eq!(ended.code, Some(130), "第 {round} 次：{}", ended.stderr);
        assert!(!ended.stderr.contains("结果待确认"), "{}", ended.stderr);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_cancels_when_writing_to_git_fails() {
    let mut lab = Lab::new();
    lab.serve(script(|_, outbox| async move {
        outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
        tokio::time::sleep(Duration::from_millis(300)).await;
        for _ in 0..8 {
            outbox.send(Frame::Data(vec![b'x'; frame::MAX_DATA]));
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }));
    let mut helper = lab.helper();
    helper.connect("git-upload-pack").await;
    // git 不在了：stdout 的讀取端關閉。
    drop(helper.stdout.take());
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(1));
    assert_eq!(lab.log.cancel().await, "本机的 git 已结束");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_cancels_when_git_disappears() {
    let mut lab = Lab::new();
    lab.serve(script(|_, outbox| async move {
        outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
        // 等 helper 自己發現 git 不在、送 CANCEL 後關閉。
        tokio::time::sleep(Duration::from_secs(10)).await;
    }));
    // 只結束 git（這裡是 sh）：helper 收不到任何訊號，stdin 也還開著。
    let pidfile = lab.root.join("helper.pid");
    let mut git = Command::new("sh");
    lab.isolate(&mut git);
    git.arg("-c")
        .arg(r#"exec 3<&0; "$@" <&3 3<&- & echo $! > "$PIDFILE"; sleep 1"#)
        .arg("sh")
        .arg(SERVER)
        .arg("--data-dir")
        .arg(&lab.data)
        .args(["pool-helper", "origin", lab.url.as_str()])
        .env("PIDFILE", &pidfile)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut git = git.spawn().unwrap();
    let mut stdin = git.stdin.take().unwrap();
    stdin.write_all(b"connect git-upload-pack\n").await.unwrap();
    stdin.flush().await.unwrap();
    let mut byte = [0u8; 1];
    let mut stdout = git.stdout.take().unwrap();
    tokio::time::timeout(WAIT, stdout.read_exact(&mut byte))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&byte, b"\n");
    let status = tokio::time::timeout(WAIT, git.wait())
        .await
        .unwrap()
        .unwrap();
    assert!(status.success());
    let started = Instant::now();
    assert_eq!(lab.log.cancel().await, "本机的 git 已结束");
    assert!(started.elapsed() < Duration::from_secs(5));

    let pid: u32 = std::fs::read_to_string(&pidfile)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let deadline = Instant::now() + WAIT;
    while tap_code_server::system::alive(pid)
        && !tap_code_server::system::process(pid).is_some_and(|process| process.zombie)
    {
        assert!(Instant::now() < deadline, "helper 没有退出");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    drop(stdin);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn helper_treats_data_beyond_its_window_as_protocol_error() {
    let mut lab = Lab::new();
    lab.serve(script(|open, outbox| async move {
        outbox.send(Frame::Ready(ready(frame::DEFAULT_WINDOW)));
        // 不等 WINDOW 就送超過對方宣告的窗口。
        let total = open.window as usize * 4;
        for _ in 0..total / frame::MAX_DATA {
            outbox.send(Frame::Data(vec![b'y'; frame::MAX_DATA]));
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }));
    let window = frame::MIN_WINDOW.to_string();
    let mut helper = lab.helper_env(&[("TAP_CODE_POOL_WINDOW", window.as_str())]);
    helper.connect("git-upload-pack").await;
    // 不讀 stdout：管線滿了之後資料一直累積在 helper。
    let stdout = helper.stdout.take();
    let ended = helper.end().await;
    drop(stdout);
    assert_eq!(ended.code, Some(128));
    assert!(ended.stderr.contains("传输协议出错"), "{}", ended.stderr);
    assert_eq!(lab.log.cancel().await, "传输协议出错，已中止");
}

// ---------------------------------------------------------------- 通道

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn clone_fetch_and_push_through_the_channel() {
    let mut lab = Lab::new();
    let (bare, work) = lab.seed().await;
    lab.serve(lab.git_service(&bare, Options::default()));

    for (round, version) in ["0", "2"].into_iter().enumerate() {
        let config = format!("protocol.version={version}");
        let dest = lab.root.join(format!("b-{version}"));
        lab.git(&["-c", &config, "clone", "-q", &lab.url, path(&dest)])
            .await;
        assert_eq!(
            lab.rev(&dest, "HEAD^{tree}").await,
            lab.rev(&bare, "main^{tree}").await
        );
        lab.git(&["-C", path(&dest), "fsck", "--no-progress"]).await;

        // A 有新提交：fetch。
        std::fs::write(
            work.join(format!("a-{round}.txt")),
            noise(200_000, round as u64),
        )
        .unwrap();
        lab.commit(&work, &format!("a {round}")).await;
        lab.git(&["-C", path(&work), "push", "-q", "origin", "main"])
            .await;
        lab.git(&["-C", path(&dest), "-c", &config, "fetch", "-q"])
            .await;
        assert_eq!(
            lab.rev(&dest, "origin/main").await,
            lab.rev(&bare, "main").await
        );

        // B 推回：先合進 A 的新提交，再加自己的。
        lab.git(&["-C", path(&dest), "merge", "-q", "--ff-only", "origin/main"])
            .await;
        std::fs::write(
            dest.join(format!("b-{round}.bin")),
            noise(300_000, 100 + round as u64),
        )
        .unwrap();
        lab.commit(&dest, &format!("b {round}")).await;
        lab.git(&["-C", path(&dest), "push", "-q", "origin", "HEAD:main"])
            .await;
        assert_eq!(lab.rev(&bare, "main").await, lab.rev(&dest, "HEAD").await);
        lab.git(&["-C", path(&bare), "fsck", "--no-progress"]).await;
        lab.git(&[
            "-C",
            path(&work),
            "pull",
            "-q",
            "--ff-only",
            "origin",
            "main",
        ])
        .await;
    }
    let opens = lab.log.opens();
    let pushes = opens
        .iter()
        .filter(|open| open.service == "git-receive-pack")
        .count();
    assert_eq!(pushes, 2);
    for (end, status, group) in lab.log.served() {
        assert_eq!((end, status), (End::Exited, Some(0)));
        group_gone(group).await;
    }
}

/// 經 helper 送 `size` 位元組給 A 的 `cat`，讀回來的要一模一樣。
async fn echo(helper_window: u32, a_window: u32, size: usize) {
    let mut lab = Lab::new();
    let options = Options {
        window: a_window,
        ..Options::default()
    };
    lab.serve(run(options, |_| Command::new("cat")));
    let window = helper_window.to_string();
    let mut helper = lab.helper_env(&[("TAP_CODE_POOL_WINDOW", window.as_str())]);
    helper.connect("git-upload-pack").await;
    let data = noise(size, u64::from(helper_window ^ a_window));
    let mut stdin = helper.stdin.take().unwrap();
    let sent = data.clone();
    let writer = tokio::spawn(async move {
        stdin.write_all(&sent).await.unwrap();
        // 關閉 stdin：A 的 cat 讀到結尾後結束。
    });
    let ended = helper.end().await;
    writer.await.unwrap();
    assert_eq!(ended.code, Some(0), "{}", ended.stderr);
    assert_eq!(ended.stdout.len(), data.len());
    assert!(ended.stdout == data, "资料不一致");
    let (end, status, group) = lab.log.nth_served(1).await;
    assert_eq!((end, status), (End::Exited, Some(0)));
    assert_eq!(lab.log.opens()[0].window, helper_window);
    group_gone(group).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn binary_data_both_ways_with_every_window() {
    for window in [
        frame::MIN_WINDOW,
        1 << 20,
        frame::DEFAULT_WINDOW,
        frame::MAX_WINDOW,
    ] {
        echo(window, window, 8 << 20).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fifty_megabytes_both_ways_with_mismatched_windows() {
    echo(frame::MIN_WINDOW, frame::MAX_WINDOW, 50_000_000).await;
    echo(frame::MAX_WINDOW, frame::MIN_WINDOW, 50_000_000).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn twenty_clones_and_pushes_all_receive_exit() {
    let mut lab = Lab::new();
    let (bare, _) = lab.seed().await;
    lab.serve(lab.git_service(&bare, Options::default()));
    let dest = lab.root.join("b");
    for round in 0..20 {
        let target = if round == 0 {
            dest.clone()
        } else {
            lab.root.join(format!("clone-{round}"))
        };
        lab.git(&["clone", "-q", &lab.url, path(&target)]).await;
    }
    for round in 0..20 {
        std::fs::write(dest.join("round.txt"), format!("{round}\n")).unwrap();
        lab.commit(&dest, &format!("round {round}")).await;
        let output = lab
            .git_output(&["-C", path(&dest), "push", "-q", "origin", "HEAD:main"])
            .await;
        assert!(
            output.status.success(),
            "第 {round} 次推送：{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    assert_eq!(lab.rev(&bare, "main").await, lab.rev(&dest, "HEAD").await);
    let served = lab.log.served();
    assert_eq!(served.len(), 40);
    assert!(served
        .iter()
        .all(|(end, status, _)| *end == End::Exited && *status == Some(0)));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn output_left_when_the_service_exits_is_still_delivered() {
    let mut lab = Lab::new();
    let file = lab.root.join("payload.bin");
    let payload = noise(3 << 20, 3);
    std::fs::write(&file, &payload).unwrap();
    // 組長馬上結束，背景的 cat 還有 3 MiB 要寫：A 要繼續處理 WINDOW 直到 stdout 結束。
    lab.serve(shell(
        Options::default(),
        r#"cat "$1" & exit 0"#,
        vec![file.display().to_string()],
    ));
    let window = frame::MIN_WINDOW.to_string();
    let mut helper = lab.helper_env(&[("TAP_CODE_POOL_WINDOW", window.as_str())]);
    helper.connect("git-upload-pack").await;
    drop(helper.stdin.take());
    tokio::time::sleep(Duration::from_millis(300)).await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(0), "{}", ended.stderr);
    assert_eq!(ended.stdout.len(), payload.len());
    assert!(ended.stdout == payload, "资料不一致");
    let (end, status, _) = lab.log.nth_served(1).await;
    assert_eq!((end, status), (End::Exited, Some(0)));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn service_stderr_is_capped_without_deadlock() {
    let mut lab = Lab::new();
    lab.serve(shell(
        Options::default(),
        "head -c 4194304 /dev/zero >&2; echo done",
        Vec::new(),
    ));
    let mut helper = lab.helper();
    helper.connect("git-upload-pack").await;
    drop(helper.stdin.take());
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(0));
    assert_eq!(ended.stdout, b"done\n");
    assert_eq!(ended.stderr.len(), frame::STDERR_LIMIT);
    assert!(ended.stderr.bytes().all(|byte| byte == 0));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_with_a_hook_writing_four_megabytes_does_not_deadlock() {
    let mut lab = Lab::new();
    let (bare, _) = lab.seed().await;
    let hook = bare.join("hooks/post-receive");
    std::fs::write(
        &hook,
        "#!/bin/sh\nhead -c 4194304 /dev/zero | tr '\\0' x >&2\necho >&2\n",
    )
    .unwrap();
    set_mode(&hook, 0o755);
    lab.serve(lab.git_service(&bare, Options::default()));
    let dest = lab.root.join("b");
    lab.git(&["clone", "-q", &lab.url, path(&dest)]).await;
    std::fs::write(dest.join("hook.txt"), "hook\n").unwrap();
    lab.commit(&dest, "hook").await;
    let output = lab
        .git_output(&["-C", path(&dest), "push", "origin", "HEAD:main"])
        .await;
    assert!(output.status.success());
    let xs = output.stderr.iter().filter(|byte| **byte == b'x').count();
    assert!(xs >= 4 << 20, "hook 的输出没有全部送到：{xs}");
    assert_eq!(lab.rev(&bare, "main").await, lab.rev(&dest, "HEAD").await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_rejects_missing_open_and_unknown_versions() {
    let mut lab = Lab::new();
    lab.serve_with(
        refuse(frame::codes::NOT_SHARED, "不该走到这里"),
        Duration::from_millis(300),
    );
    let socket = tap_code_server::sockets::fitted(&lab.data.join("pool.sock"));

    // 連上之後什麼都不送。
    let mut stream = UnixStream::connect(&socket).await.unwrap();
    let first = tokio::time::timeout(WAIT, frame::read_frame(&mut stream))
        .await
        .unwrap()
        .unwrap();
    let Some(Frame::Error(failure)) = first else {
        panic!("应收到 ERROR：{first:?}");
    };
    assert_eq!(failure.code, frame::codes::PROTOCOL_ERROR);
    drop(stream);

    // 不認得的版本。
    let mut stream = UnixStream::connect(&socket).await.unwrap();
    let open = Open {
        branches: false,
        v: 99,
        service: "git-upload-pack".into(),
        folder: FOLDER_ID.into(),
        git_protocol: None,
        window: frame::DEFAULT_WINDOW,
        session: None,
        server: None,
        via: None,
    };
    frame::write_frame(&mut stream, &Frame::Open(open))
        .await
        .unwrap();
    let first = tokio::time::timeout(WAIT, frame::read_frame(&mut stream))
        .await
        .unwrap()
        .unwrap();
    let Some(Frame::Error(failure)) = first else {
        panic!("应收到 ERROR：{first:?}");
    };
    assert_eq!(failure.code, frame::codes::UNSUPPORTED_VERSION);
    let rejected: Vec<_> = lab
        .log
        .all()
        .into_iter()
        .filter_map(|record| match record {
            Record::Rejected(code) => Some(code),
            _ => None,
        })
        .collect();
    assert_eq!(
        rejected,
        [
            frame::codes::PROTOCOL_ERROR,
            frame::codes::UNSUPPORTED_VERSION
        ]
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn idle_and_total_time_limits_cancel_and_end_the_group() {
    // 兩個方向都沒有資料。
    let mut lab = Lab::new();
    let options = Options {
        idle: Duration::from_secs(1),
        ..Options::default()
    };
    lab.serve(lab.lingering(options));
    let mut helper = lab.helper();
    helper.connect("git-upload-pack").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(1));
    assert!(ended.stderr.contains("长时间无数据"), "{}", ended.stderr);
    let (end, _, group) = lab.log.nth_served(1).await;
    assert_eq!(end, End::Idle);
    group_gone(group).await;

    // 一直有資料，但超過總時限。
    let mut lab = Lab::new();
    let options = Options {
        total: Duration::from_secs(1),
        ..Options::default()
    };
    lab.serve(shell(
        options,
        "while :; do echo x; sleep 0.1; done",
        Vec::new(),
    ));
    let mut helper = lab.helper();
    helper.connect("git-upload-pack").await;
    let ended = helper.end().await;
    assert_eq!(ended.code, Some(1));
    assert!(ended.stderr.contains("超过时限"), "{}", ended.stderr);
    assert!(ended.stdout.starts_with(b"x\n"));
    let (end, _, group) = lab.log.nth_served(1).await;
    assert_eq!(end, End::TimedOut);
    group_gone(group).await;
}

/// 不經 helper：送 OPEN、等 READY，送一段資料（看 `eof` 決定送不送 EOF）後直接斷線。
async fn push_then_drop(lab: &Lab, eof: bool) {
    let socket = tap_code_server::sockets::fitted(&lab.data.join("pool.sock"));
    let mut stream = UnixStream::connect(&socket).await.unwrap();
    let open = Open {
        branches: false,
        v: frame::VERSION,
        service: "git-receive-pack".into(),
        folder: FOLDER_ID.into(),
        git_protocol: None,
        window: frame::DEFAULT_WINDOW,
        session: None,
        server: Some(SERVER_ID.into()),
        via: None,
    };
    frame::write_frame(&mut stream, &Frame::Open(open))
        .await
        .unwrap();
    let first = tokio::time::timeout(WAIT, frame::read_frame(&mut stream))
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(first, Some(Frame::Ready(_))), "{first:?}");
    frame::write_frame(&mut stream, &Frame::Data(b"pack done".to_vec()))
        .await
        .unwrap();
    if eof {
        frame::write_frame(&mut stream, &Frame::Eof).await.unwrap();
    }
    drop(stream);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn receive_pack_finishes_after_eof_but_not_before() {
    let mut lab = Lab::new();
    let out = lab.root.join("received");
    lab.serve(shell(
        Options::default(),
        r#"cat > "$1.part" && sleep 0.5 && mv "$1.part" "$1""#,
        vec![out.display().to_string()],
    ));

    // pack 已送完才斷線：照樣做完。
    push_then_drop(&lab, true).await;
    let (end, status, group) = lab.log.nth_served(1).await;
    assert_eq!((end, status), (End::Exited, Some(0)));
    assert_eq!(std::fs::read(&out).unwrap(), b"pack done");
    group_gone(group).await;
    std::fs::remove_file(&out).unwrap();

    // 還沒送完就斷線：結束整組。
    push_then_drop(&lab, false).await;
    let (end, _, group) = lab.log.nth_served(2).await;
    assert_eq!(end, End::PeerGone);
    group_gone(group).await;
    assert!(!out.exists());
}
