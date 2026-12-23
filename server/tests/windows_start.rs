//! Windows 上 debug 版執行檔的啟動測試。Windows 主執行緒的堆疊大小寫在 PE 標頭裡，MSVC 預設只有 1 MB，
//! debug 版一進 main 就溢位（連 `--version` 都是）；build.rs 照 Linux、macOS 加大到 8 MB。這裡用 cargo 建的
//! debug 執行檔跑幾個命令，確認開得起來。
//!
//! 獨立成一個測試目標、只在 Windows 上有內容：windows-check 只編這一個，不編整套 tests/all（大多是 Unix 的
//! 測試，在代管的 Windows runner 上編譯很花時間）。
#![cfg(windows)]

use std::{
    io::{BufRead, BufReader},
    process::{Command, ExitStatus, Output, Stdio},
    sync::mpsc::{self, RecvTimeoutError},
    time::Duration,
};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

/// Windows 的 STATUS_STACK_OVERFLOW：溢位時程序以這個結束碼結束。
const STACK_OVERFLOW: u32 = 0xC000_00FD;

fn run(args: &[&str]) -> Output {
    Command::new(SERVER)
        .args(args)
        .env_remove("TAP_CODE_SESSION")
        .output()
        .expect("開不起 tap-code-server")
}

/// 結束碼寫成十六進位，堆疊溢位另外註明。
fn describe(status: Option<ExitStatus>) -> String {
    match status
        .and_then(|status| status.code())
        .map(|code| code as u32)
    {
        Some(STACK_OVERFLOW) => format!("{STACK_OVERFLOW:#x}（堆疊溢位）"),
        Some(code) => format!("{code:#x}"),
        None => "讀不到".to_string(),
    }
}

/// 成功結束；失敗時把結束碼與輸出印出來。
fn assert_ok(args: &[&str], output: &Output) {
    assert!(
        output.status.success(),
        "tap-code-server {args:?} 沒有成功結束：結束碼 {}\nstdout：{}\nstderr：{}",
        describe(Some(output.status)),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );
}

#[test]
fn version_prints_without_stack_overflow() {
    let args = ["--version"];
    let output = run(&args);
    assert_ok(&args, &output);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.starts_with("tap-code-server "),
        "版本輸出不對：{stdout}"
    );
}

#[test]
fn subcommand_help_prints_without_stack_overflow() {
    let args = ["token", "create", "--help"];
    let output = run(&args);
    assert_ok(&args, &output);
    assert!(String::from_utf8_lossy(&output.stdout).contains("--label"));
}

/// 走到非同步的執行環境與資料庫（`run` 那一段），不只是命令列解析。
#[test]
fn token_create_and_list_run_without_stack_overflow() {
    let data = tempfile::tempdir().unwrap();
    let dir = data.path().to_str().unwrap();
    let create = ["--data-dir", dir, "token", "create", "--label", "start"];
    let output = run(&create);
    assert_ok(&create, &output);
    let list = ["--data-dir", dir, "token", "list"];
    let output = run(&list);
    assert_ok(&list, &output);
    assert!(String::from_utf8_lossy(&output.stdout).contains("\"start\""));
}

/// 後端真的開起來、印出監聽位址；之後直接結束它。
#[test]
fn serve_starts_listening_without_stack_overflow() {
    let data = tempfile::tempdir().unwrap();
    let dir = data.path().to_str().unwrap();
    let mut child = Command::new(SERVER)
        .args(["--data-dir", dir, "serve", "--listen", "127.0.0.1:0"])
        .env("TAP_CODE_PRICES_AUTO_SYNC", "0")
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("開不起 tap-code-server serve");
    let stdout = child.stdout.take().unwrap();
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            let Ok(line) = line else { break };
            if line.contains("Tap-Code listening http://127.0.0.1:") {
                let _ = sender.send(line);
            }
        }
    });
    // debug 版在代管 runner 上啟動較慢，給足時間；沒等到就是當掉或卡住。
    let listening = receiver.recv_timeout(Duration::from_secs(60));
    // 輸出已關閉表示程序自己結束了（例如堆疊溢位），等它拿結束碼；其他情況直接結束它。
    let exited = matches!(listening, Err(RecvTimeoutError::Disconnected));
    if !exited {
        let _ = child.kill();
    }
    let status = child.wait().ok();
    let reason = if exited {
        "程序已結束"
    } else {
        "60 秒內未印出"
    };
    assert!(
        listening.is_ok(),
        "serve 沒有印出監聽位址（{reason}）：結束碼 {}",
        describe(status)
    );
}
