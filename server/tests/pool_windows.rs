//! Windows 當 B 的本機端點與原生 helper：真的 Git for Windows 照 PATH
//! 找到真的 `git-remote-tap-pool.exe`，經 named pipe 的本機端點（與正式的一樣是 `ipc::AsyncListener` 加
//! `<資料目錄>\pool.sock` 標記檔）連到程序內的假 B；假 B 收下 OPEN 之後直接以 `pool::service` 跑
//! `git upload-pack`／`git receive-pack`（省掉往 A 的 WebSocket，那一段與 Linux 共用）。假 B 跟 B 的 relay 一樣，
//! 把 EXIT 交給 helper 之後不再讀 helper 送來的 WINDOW、隨即關閉連線。只用暫存目錄裡的合成倉庫，git 只帶 PATH、
//! 隔離的 HOME 與空的設定檔。
//!
//! `tests/all` 有多個模組直接用 Unix 的介面，在 Windows 上編譯不過，所以 Windows 的整合測試另成這個測試目標；
//! 其他平台是空的。
#![cfg(windows)]

#[path = "common/mod.rs"]
mod common;
#[path = "portable/pool_waiting.rs"]
mod pool_waiting;

use std::{
    ffi::OsString,
    path::{Path, PathBuf},
    process::Output,
    time::Duration,
};
use tap_code_server::{
    pool::{
        channel::{FrameRead, FrameWrite, StreamRead, StreamWrite},
        frame::{self, Exit, Frame, Limits, Ready},
        service::{self, End, Options},
    },
    system::ipc::AsyncListener,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    process::Command,
    sync::watch,
    task::JoinHandle,
};

const HELPER: &str = env!("CARGO_BIN_EXE_git-remote-tap-pool");
const SERVER_ID: &str = "6f1c2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b";
const FOLDER_ID: &str = "0b9d7c4e-5f1a-4c2b-9e3d-7a6b5c4d3e2f";

/// 一個測試的暫存環境：資料目錄（本機端點與 `bin\git-remote-tap-pool.exe`）、隔離的 HOME 與 git 設定、A 的倉庫。
struct Lab {
    _dir: tempfile::TempDir,
    root: PathBuf,
    data: PathBuf,
    home: PathBuf,
    config: PathBuf,
    path: OsString,
    bare: PathBuf,
    task: Option<JoinHandle<()>>,
}

impl Drop for Lab {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}

/// 假 B 讀 helper 的那一頭：EXIT 送出之後當成對方已關閉（B 的 relay 轉完 EXIT 就不再讀）。
struct UntilExit<R> {
    inner: StreamRead<R>,
    exited: watch::Receiver<bool>,
}

impl<R: AsyncRead + Unpin + Send> FrameRead for UntilExit<R> {
    async fn recv(&mut self) -> std::io::Result<Option<Frame>> {
        if *self.exited.borrow() {
            return Ok(None);
        }
        tokio::select! {
            next = self.inner.recv() => next,
            _ = self.exited.changed() => Ok(None),
        }
    }
}

/// 假 B 寫給 helper 的那一頭：送出 EXIT 時通知讀的那一頭。
struct MarkExit<W> {
    inner: StreamWrite<W>,
    exited: watch::Sender<bool>,
}

impl<W: AsyncWrite + Unpin + Send + 'static> FrameWrite for MarkExit<W> {
    async fn send(&mut self, frame: Frame) -> std::io::Result<()> {
        let exit = matches!(frame, Frame::Exit(_));
        self.inner.send(frame).await?;
        if exit {
            self.exited.send_replace(true);
        }
        Ok(())
    }

    async fn finish(&mut self) -> std::io::Result<()> {
        self.inner.finish().await
    }
}

impl Lab {
    /// 照正式的位置放 helper：`<資料目錄>\bin\git-remote-tap-pool.exe`（helper 從自己的位置回到資料目錄）。
    /// 資料目錄的路徑含空白與非 ASCII 字元。
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let data = root.join("资料 data");
        let bin = data.join("bin");
        let home = root.join("home");
        for folder in [&bin, &home] {
            std::fs::create_dir_all(folder).unwrap();
        }
        std::fs::copy(HELPER, bin.join("git-remote-tap-pool.exe")).unwrap();
        let config = root.join("gitconfig");
        std::fs::write(&config, "").unwrap();
        // 跟會話的 PATH 一樣把 bin 放最後；cargo test 會把 target/<profile> 放在 PATH 前面，裡面有尚未部署到
        // <資料目錄>\bin 的 git-remote-tap-pool.exe，先排除那個目錄。
        let helper_dir = Path::new(HELPER).parent();
        let path = std::env::join_paths(
            std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
                .filter(|dir| {
                    helper_dir.is_none_or(|skip| dir != skip)
                        && !dir.join("git-remote-tap-pool.exe").exists()
                })
                .chain([bin]),
        )
        .unwrap();
        Self {
            _dir: dir,
            bare: root.join("a.git"),
            root,
            data,
            home,
            config,
            path,
            task: None,
        }
    }

    fn url(&self) -> String {
        format!("tap-pool://{SERVER_ID}/{FOLDER_ID}")
    }

    /// 只帶 git 要的環境：PATH、隔離的 HOME 與空的設定檔、不跳出輸入憑據的提示。
    fn git_command(&self, args: &[&str]) -> Command {
        let mut command = Command::new("git");
        command.env_clear();
        for keep in ["SystemRoot", "SystemDrive", "TEMP", "TMP", "ComSpec"] {
            if let Some(value) = std::env::var_os(keep) {
                command.env(keep, value);
            }
        }
        command
            .env("PATH", &self.path)
            .env("HOME", &self.home)
            .env("USERPROFILE", &self.home)
            .env("GIT_CONFIG_GLOBAL", &self.config)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_AUTHOR_NAME", "pool test")
            .env("GIT_AUTHOR_EMAIL", "pool@example.invalid")
            .env("GIT_COMMITTER_NAME", "pool test")
            .env("GIT_COMMITTER_EMAIL", "pool@example.invalid")
            .current_dir(&self.root)
            .args(args)
            .kill_on_drop(true);
        command
    }

    async fn git_output(&self, command: &mut Command) -> Output {
        tokio::time::timeout(Duration::from_secs(180), command.output())
            .await
            .expect("git 超时")
            .unwrap()
    }

    /// 跑 git，要求成功，傳回 stdout。
    async fn git(&self, args: &[&str]) -> String {
        let output = self.git_output(&mut self.git_command(args)).await;
        assert!(
            output.status.success(),
            "git {args:?} 失败：{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }

    /// A 的 bare 倉庫：工作目錄裡的檔案提交一次、推進去。
    async fn seed(&self, files: &[(&str, &[u8])]) {
        let work = self.root.join("a-work");
        self.git(&["init", "-q", "--bare", "-b", "main", path(&self.bare)])
            .await;
        self.git(&["init", "-q", "-b", "main", path(&work)]).await;
        for (name, bytes) in files {
            std::fs::write(work.join(name), bytes).unwrap();
        }
        self.git(&["-C", path(&work), "add", "-A"]).await;
        self.git(&["-C", path(&work), "commit", "-q", "-m", "first"])
            .await;
        self.git(&["-C", path(&work), "push", "-q", path(&self.bare), "main"])
            .await;
    }

    /// 開假 B 的本機端點：每條連線收下 OPEN，以 `pool::service` 跑對應的 git 服務；服務結束時送 EXIT，
    /// 隨即關閉連線。
    fn serve(&mut self, options: Options) {
        let listener = AsyncListener::bind_private(&self.data.join("pool.sock")).unwrap();
        let (bare, home, config, path) = (
            self.bare.clone(),
            self.home.clone(),
            self.config.clone(),
            self.path.clone(),
        );
        self.task = Some(tokio::spawn(async move {
            loop {
                let Ok(stream) = listener.accept().await else {
                    continue;
                };
                let (bare, home, config, path) =
                    (bare.clone(), home.clone(), config.clone(), path.clone());
                let options = options.clone();
                tokio::spawn(async move {
                    let (read, write) = stream.into_split();
                    let (exited, watch_exit) = watch::channel(false);
                    let mut reader = UntilExit {
                        inner: StreamRead(read),
                        exited: watch_exit,
                    };
                    let Ok((open, _)) =
                        service::accept_open(&mut reader, frame::OPEN_TIMEOUT).await
                    else {
                        return;
                    };
                    let mut command = Command::new("git");
                    command
                        .env("PATH", &path)
                        .env("HOME", &home)
                        .env("GIT_CONFIG_GLOBAL", &config)
                        .env("GIT_CONFIG_NOSYSTEM", "1")
                        .env_remove("GIT_PROTOCOL");
                    if let Some(protocol) = &open.git_protocol {
                        command.env("GIT_PROTOCOL", protocol);
                    }
                    let service = match open.service.as_str() {
                        "git-receive-pack" => "receive-pack",
                        _ => "upload-pack",
                    };
                    command.arg(service).arg(&bare);
                    let ready = Ready {
                        source: Default::default(),
                        v: frame::VERSION,
                        stream: "stream-test".into(),
                        head: None,
                        window: options.window,
                        limits: Limits::default(),
                    };
                    let Ok(served) = service::serve(
                        reader,
                        MarkExit {
                            inner: StreamWrite(write),
                            exited,
                        },
                        &open,
                        ready,
                        command,
                        options,
                        std::future::pending::<String>(),
                    )
                    .await
                    else {
                        return;
                    };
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
                });
            }
        }));
    }
}

fn path(path: &Path) -> &str {
    path.to_str().unwrap()
}

/// 固定種子的雜訊（含各種位元組值，必有 0x00、0x0a、0x0d、0x1a、0xff）。
fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state >> 24) as u8
        })
        .collect()
}

/// 二進位、CRLF、Ctrl-Z（0x1a）與中文檔名經 helper 與 named pipe 原樣取得；fetch 也照常。
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn windows_pool_clone_through_the_native_helper_keeps_every_byte() {
    let mut lab = Lab::new();
    let blob = noise(3_000_000, 7);
    let edge = b"\x00\r\n\xff\x1a\x00".to_vec();
    lab.seed(&[
        ("blob.bin", &blob),
        ("crlf.txt", b"a\r\nb\nc\r\n"),
        ("edge.bin", &edge),
        ("说明 文件.txt", "中文\n".as_bytes()),
    ])
    .await;
    lab.serve(Options::default());
    let out = lab.root.join("b-clone");
    let output = lab
        .git_output(&mut lab.git_command(&["clone", &lab.url(), path(&out)]))
        .await;
    assert!(
        output.status.success(),
        "clone 失败：{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(std::fs::read(out.join("blob.bin")).unwrap() == blob);
    assert_eq!(std::fs::read(out.join("edge.bin")).unwrap(), edge);
    assert_eq!(
        std::fs::read(out.join("crlf.txt")).unwrap(),
        b"a\r\nb\nc\r\n"
    );
    assert_eq!(
        std::fs::read(out.join("说明 文件.txt")).unwrap(),
        "中文\n".as_bytes()
    );
    lab.git(&["-C", path(&out), "fsck", "--full"]).await;
    lab.git(&["-C", path(&out), "fetch", "-q"]).await;
}

/// push（receive-pack）經 helper 送到 A，再 clone 一次拿到剛推的二進位檔。
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn windows_pool_push_then_clone_round_trips() {
    let mut lab = Lab::new();
    lab.seed(&[("README.md", "核心池\n".as_bytes())]).await;
    lab.serve(Options::default());
    let first = lab.root.join("b-first");
    lab.git(&["clone", "-q", &lab.url(), path(&first)]).await;
    let pushed = noise(1 << 20, 11);
    std::fs::write(first.join("from-windows.bin"), &pushed).unwrap();
    lab.git(&["-C", path(&first), "add", "from-windows.bin"])
        .await;
    lab.git(&["-C", path(&first), "commit", "-q", "-m", "from windows"])
        .await;
    lab.git(&["-C", path(&first), "push", "-q", "origin", "main"])
        .await;
    let head = lab.git(&["-C", path(&first), "rev-parse", "HEAD"]).await;
    let remote = lab.git(&["-C", path(&lab.bare), "rev-parse", "main"]).await;
    assert_eq!(head, remote);
    let second = lab.root.join("b-second");
    lab.git(&["clone", "-q", &lab.url(), path(&second)]).await;
    assert!(std::fs::read(second.join("from-windows.bin")).unwrap() == pushed);
}

/// 兩端都用最小的窗口（256 KiB）傳約 24 MB：要一直靠 WINDOW 補額度，資料照樣完整。
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn windows_pool_large_clone_with_the_smallest_windows() {
    let mut lab = Lab::new();
    let parts: Vec<Vec<u8>> = (0..3).map(|i| noise(8_000_000, 100 + i)).collect();
    lab.seed(&[
        ("part-1.bin", &parts[0]),
        ("part-2.bin", &parts[1]),
        ("part-3.bin", &parts[2]),
    ])
    .await;
    lab.serve(Options {
        window: frame::MIN_WINDOW,
        ..Options::default()
    });
    let out = lab.root.join("b-large");
    let mut command = lab.git_command(&["clone", "-q", &lab.url(), path(&out)]);
    command.env("TAP_CODE_POOL_WINDOW", frame::MIN_WINDOW.to_string());
    let output = lab.git_output(&mut command).await;
    assert!(
        output.status.success(),
        "clone 失败：{}",
        String::from_utf8_lossy(&output.stderr)
    );
    for (i, part) in parts.iter().enumerate() {
        assert!(std::fs::read(out.join(format!("part-{}.bin", i + 1))).unwrap() == *part);
    }
}
