//! 後端收到 SIGTERM 時要很快結束：macOS 的 Tap-Code.app 一直連著通知串流（Server-Sent Events），優雅關閉
//! 會等每個回應送完，以前要半分鐘才結束，App 開著時重啟、更新、換簽名都被拖慢（見 push.rs 的 stream）。

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

// Linux 的服務可能已回應 healthz，但 Tokio 的關機 future 尚未被排程安裝訊號處理器。
// 驗證優雅關機時先等目標程序確實接手 SIGTERM，避免測到作業系統的預設終止行為。
fn wait_for_sigterm_handler(pid: u32) {
    #[cfg(target_os = "linux")]
    {
        let deadline = Instant::now() + Duration::from_secs(30);
        let path = format!("/proc/{pid}/status");
        loop {
            let status = std::fs::read_to_string(&path).unwrap();
            let mask = status
                .lines()
                .find_map(|line| line.strip_prefix("SigCgt:"))
                .unwrap();
            if u64::from_str_radix(mask.trim(), 16).unwrap() & (1 << (libc::SIGTERM - 1)) != 0 {
                return;
            }
            assert!(Instant::now() < deadline, "後端未安裝 SIGTERM 處理器");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = pid;
}

#[test]
fn sigterm_ends_the_server_even_while_the_app_listens_for_notices() {
    let data = tempfile::tempdir().unwrap();
    let created = Command::new(SERVER)
        .args([
            "--data-dir",
            data.path().to_str().unwrap(),
            "token",
            "create",
        ])
        .output()
        .unwrap();
    let token: serde_json::Value = serde_json::from_slice(&created.stdout).unwrap();
    let token = token["token"].as_str().unwrap().to_string();
    let mut server = Command::new(SERVER)
        .args(["--data-dir", data.path().to_str().unwrap(), "serve"])
        .args(["--listen", "127.0.0.1:0"])
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    // 測試失敗也收掉後端。
    struct Kill(u32);
    impl Drop for Kill {
        fn drop(&mut self) {
            unsafe { libc::kill(self.0 as i32, libc::SIGKILL) };
        }
    }
    let _guard = Kill(server.id());
    let mut lines = BufReader::new(server.stdout.take().unwrap()).lines();
    let address = loop {
        let line = lines.next().expect("server exited").unwrap();
        if let Some(at) = line.find("http://127.0.0.1:") {
            break line[at + "http://".len()..].trim().to_string();
        }
    };

    // App 的通知串流：連上、收到回應的開頭，之後一直開著。
    let mut app = TcpStream::connect(&address).unwrap();
    write!(
        app,
        "GET /api/v1/push/stream HTTP/1.1\r\nHost: {address}\r\nAuthorization: Bearer {token}\r\nAccept: text/event-stream\r\n\r\n"
    )
    .unwrap();
    app.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let mut head = [0u8; 12];
    app.read_exact(&mut head).unwrap();
    assert_eq!(&head, b"HTTP/1.1 200");

    wait_for_sigterm_handler(server.id());
    let asked = Instant::now();
    unsafe { libc::kill(server.id() as i32, libc::SIGTERM) };
    let ended = loop {
        if server.try_wait().unwrap().is_some() {
            break asked.elapsed();
        }
        assert!(
            asked.elapsed() < Duration::from_secs(5),
            "通知串流連著時，SIGTERM 之後 5 秒還沒結束"
        );
        std::thread::sleep(Duration::from_millis(50));
    };
    assert!(ended < Duration::from_secs(3), "{ended:?}");
    // 串流照常結束（App 照它知道連線斷了、會重連）。
    let mut rest = Vec::new();
    let _ = app.read_to_end(&mut rest);
}

/// 正常停止（SIGTERM）時把 WAL 寫回主資料庫：停止後卸載引擎的 --purge 照 WAL 大小判斷有沒有待保存的
/// 記錄（停止服務後若仍殘留 WAL 檔案，不可因此誤拒 --purge）。
#[test]
fn sigterm_writes_the_wal_back_into_the_database() {
    let data = tempfile::tempdir().unwrap();
    let created = Command::new(SERVER)
        .args([
            "--data-dir",
            data.path().to_str().unwrap(),
            "token",
            "create",
        ])
        .output()
        .unwrap();
    assert!(created.status.success());
    let mut server = Command::new(SERVER)
        .args(["--data-dir", data.path().to_str().unwrap(), "serve"])
        .args(["--listen", "127.0.0.1:0"])
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    struct Kill(u32);
    impl Drop for Kill {
        fn drop(&mut self) {
            unsafe { libc::kill(self.0 as i32, libc::SIGKILL) };
        }
    }
    let _guard = Kill(server.id());
    let mut lines = BufReader::new(server.stdout.take().unwrap()).lines();
    let address = loop {
        let line = lines.next().expect("server exited").unwrap();
        if let Some(at) = line.find("http://127.0.0.1:") {
            break line[at + "http://".len()..].trim().to_string();
        }
    };
    // 健康檢查回自己的 pid：部署腳本照它確認回應的不是同一連接埠上的另一個實例。
    let mut probe = TcpStream::connect(&address).unwrap();
    write!(
        probe,
        "GET /healthz HTTP/1.1\r\nHost: {address}\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    let mut reply = String::new();
    probe.read_to_string(&mut reply).unwrap();
    let body: serde_json::Value =
        serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(body["ok"], true);
    assert_eq!(body["pid"], server.id());
    let wal = data.path().join("tap-code.sqlite3-wal");
    let size = |path: &std::path::Path| std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
    // 啟動時的建表與遷移寫在 WAL 裡，還沒寫回。
    assert!(size(&wal) > 32, "啟動後應有待寫回的 WAL");

    wait_for_sigterm_handler(server.id());
    unsafe { libc::kill(server.id() as i32, libc::SIGTERM) };
    let asked = Instant::now();
    let status = loop {
        if let Some(status) = server.try_wait().unwrap() {
            break status;
        }
        assert!(
            asked.elapsed() < Duration::from_secs(10),
            "SIGTERM 之後 10 秒還沒結束"
        );
        std::thread::sleep(Duration::from_millis(50));
    };
    assert!(status.success(), "{status:?}");
    assert!(size(&wal) <= 32, "停止後 WAL 仍有 {} 位元組", size(&wal));
    // 只讀主資料庫（不看 WAL）也讀得到停止前建立的憑據。
    let reader = rusqlite::Connection::open_with_flags(
        format!(
            "file:{}?mode=ro&immutable=1",
            data.path().join("tap-code.sqlite3").display()
        ),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_URI,
    )
    .unwrap();
    let tokens: i64 = reader
        .query_row("SELECT COUNT(*) FROM tokens", [], |row| row.get(0))
        .unwrap();
    assert_eq!(tokens, 1);
}
