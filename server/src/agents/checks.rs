//! 設定 → Agent 的狀態與檢查：版本、登入狀態、更新，以及用某一組配置實際跑一次（測試連接）。
//! 都是在執行機器上照 Tap-Code 啟動 CLI 的方式（同一個程序、PATH、那一組配置的環境變數）跑 CLI
//! 自己的命令，有時間上限；不改 CLI 自己的設定。這裡只有跑命令與讀輸出，接到哪個 CLI、哪一組配置
//! 在 sessions/checks.rs。

use anyhow::{Context, Result};
use serde::Serialize;
use std::{
    ffi::OsString,
    io::Read,
    path::Path,
    process::{Command, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

/// 輸出各留多少（太長的留最後這麼多，錯誤通常在最後）。
const OUTPUT_LIMIT: usize = 64 * 1024;

/// 跑完一個命令的結果。
#[derive(Debug, Default)]
pub struct Run {
    pub code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
    pub ms: u64,
}

impl Run {
    pub fn ok(&self) -> bool {
        !self.timed_out && self.code == Some(0)
    }

    /// 給人看的輸出：stdout 與 stderr 接起來，留最後 `limit` 個字。
    pub fn tail(&self, limit: usize) -> String {
        let text = format!("{}\n{}", self.stdout.trim_end(), self.stderr.trim_end());
        tail(text.trim(), limit)
    }
}

/// 留最後 `limit` 個字（前面加「…」）。
pub fn tail(text: &str, limit: usize) -> String {
    let count = text.chars().count();
    if count <= limit {
        return text.to_string();
    }
    let kept: String = text.chars().skip(count - limit).collect();
    format!("…{kept}")
}

/// 跑一個命令到結束（或逾時強制結束），收下 stdout、stderr。環境照服務自己的，去掉 Tap-Code 自己的
/// 設定（`TAP_CODE_*`），再蓋上 `env`；`path` 是子程序的 PATH（照 `agents::child_path`）。
pub fn run(
    program: &Path,
    args: &[String],
    env: &[(String, String)],
    path: Option<&OsString>,
    cwd: &Path,
    timeout: Duration,
) -> Result<Run> {
    let cwd = crate::winpath::strip_verbatim_path(cwd.to_path_buf());
    let unwrapped = super::unwrap_windows_cmd_shim(program, path, env);
    let mut command = match &unwrapped {
        Some(target) => {
            let mut cmd = Command::new(&target.program);
            cmd.args(&target.prefix_args);
            cmd
        }
        None => Command::new(program),
    };
    command
        .args(args)
        .current_dir(&cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for (name, _) in std::env::vars_os() {
        if name.to_string_lossy().starts_with("TAP_CODE_") {
            command.env_remove(name);
        }
    }
    // 不讓它以為在終端裡（不畫顏色、不等鍵盤）。
    command.env("TERM", "dumb").env("NO_COLOR", "1");
    super::apply_default_child_env_std(&mut command, env);
    for (name, value) in env {
        command.env(name, value);
    }
    if let Some(node_path) = unwrapped.as_ref().and_then(|t| t.node_path.as_deref()) {
        command.env("NODE_PATH", node_path);
    }
    if let Some(path) = path {
        command.env("PATH", path);
    }
    // 自己一個程序群組：逾時時連它開的子程序（npm 裝套件、背景的 daemon）一起結束（Windows 照一開好就放進去的
    // Job，見 `system::process::Group`）。
    crate::system::process::detach_group(&mut command);
    let started = Instant::now();
    let mut child = command
        .spawn()
        .with_context(|| format!("启动不了 {}", program.display()))?;
    let group = crate::system::process::Group::of(&child);
    let read = |stream: Option<Box<dyn Read + Send>>, buffer: Arc<Mutex<Vec<u8>>>| {
        std::thread::spawn(move || {
            let Some(mut stream) = stream else {
                return;
            };
            let mut chunk = [0u8; 8192];
            while let Ok(count) = stream.read(&mut chunk) {
                if count == 0 {
                    break;
                }
                let mut buffer = buffer.lock().unwrap();
                buffer.extend_from_slice(&chunk[..count]);
                // 只留最後的：錯誤通常在最後。
                if buffer.len() > OUTPUT_LIMIT * 2 {
                    let extra = buffer.len() - OUTPUT_LIMIT;
                    buffer.drain(..extra);
                }
            }
        })
    };
    let (out, err) = (
        Arc::new(Mutex::new(Vec::new())),
        Arc::new(Mutex::new(Vec::new())),
    );
    let readers = [
        read(
            child
                .stdout
                .take()
                .map(|stream| Box::new(stream) as Box<dyn Read + Send>),
            Arc::clone(&out),
        ),
        read(
            child
                .stderr
                .take()
                .map(|stream| Box::new(stream) as Box<dyn Read + Send>),
            Arc::clone(&err),
        ),
    ];
    let mut timed_out = false;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if started.elapsed() >= timeout {
            timed_out = true;
            group.kill();
            let _ = child.kill();
            break child.wait().ok();
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    // 把剩下的輸出讀完；它開的背景程序還拿著輸出不放時不等它（最多兩秒）。
    let settle = Instant::now();
    while readers.iter().any(|reader| !reader.is_finished())
        && settle.elapsed() < Duration::from_secs(2)
    {
        std::thread::sleep(Duration::from_millis(20));
    }
    let text = |buffer: &Arc<Mutex<Vec<u8>>>| {
        String::from_utf8_lossy(&buffer.lock().unwrap()).into_owned()
    };
    Ok(Run {
        code: status.and_then(|status| status.code()),
        stdout: text(&out),
        stderr: text(&err),
        timed_out,
        ms: started.elapsed().as_millis() as u64,
    })
}

/// `--version` 印出來的版本號：第一個「數字.數字」開頭的字（去掉前面的 v），例如「2.1.308 (Claude
/// Code)」是 2.1.308、「codex-cli 0.164.0」是 0.164.0。
pub fn version_of(text: &str) -> Option<String> {
    text.split(|character: char| character.is_whitespace() || character == ',')
        .map(|word| word.trim_start_matches('v'))
        .find(|word| {
            let mut parts = word.split('.');
            let numeric = |part: Option<&str>| {
                part.is_some_and(|part| {
                    !part.is_empty() && part.chars().all(|character| character.is_ascii_digit())
                })
            };
            numeric(parts.next()) && numeric(parts.next())
        })
        .map(|word| word.trim_end_matches(|character: char| !character.is_ascii_alphanumeric()))
        .map(str::to_string)
}

/// 登入狀態：登入了沒有，與一句說明。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Auth {
    pub ok: bool,
    pub text: String,
}

/// 測試連線的結果（不送任何內容給模型，見 probe.rs）：連不連得上、花了多久、連到哪裡、有哪些模型。
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct Test {
    pub ok: bool,
    pub text: String,
    pub ms: u64,
    /// 連到哪裡（主機）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    /// 供應者（或 CLI 自己的清單）列出的模型。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<String>,
    /// 能用但要注意的（配置要用的模型不在清單裡、尚未確認金鑰）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warning: Option<String>,
}

/// 沒讀到結果時的說明：逾時、程序的錯誤輸出，或退出碼。
pub fn failure(run: &Run) -> String {
    if run.timed_out {
        return "等太久没有回应，已经停下".into();
    }
    let output = run.tail(300);
    if !output.is_empty() {
        return output;
    }
    match run.code {
        Some(code) => format!("退出码 {code}"),
        None => "程序被结束了".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_come_from_the_first_numbered_word() {
        assert_eq!(
            version_of("2.1.308 (Claude Code)").as_deref(),
            Some("2.1.308")
        );
        assert_eq!(
            version_of("codex-cli 0.164.0\n").as_deref(),
            Some("0.164.0")
        );
        assert_eq!(version_of("aider v0.86.1").as_deref(), Some("0.86.1"));
        assert_eq!(
            version_of("gemini 0.9.0-nightly.1").as_deref(),
            Some("0.9.0-nightly.1")
        );
        assert_eq!(version_of("no version here"), None);
        assert_eq!(version_of("build 12"), None);
    }

    #[cfg(unix)]
    #[test]
    fn commands_stop_at_the_time_limit_and_keep_their_output() {
        let directory = std::env::temp_dir();
        let shell = Path::new("/bin/sh");
        let quick = run(
            shell,
            &[
                "-c".into(),
                "echo out; echo err >&2; echo \"$MODE\"; exit 3".into(),
            ],
            &[("MODE".into(), "fast".into())],
            None,
            &directory,
            Duration::from_secs(5),
        )
        .unwrap();
        assert_eq!(quick.code, Some(3));
        assert_eq!(quick.stdout, "out\nfast\n");
        assert_eq!(quick.stderr, "err\n");
        assert!(!quick.ok());
        let slow = run(
            shell,
            &["-c".into(), "sleep 5".into()],
            &[],
            None,
            &directory,
            Duration::from_millis(200),
        )
        .unwrap();
        assert!(slow.timed_out && !slow.ok());
        assert!(slow.ms < 3000);
    }

    #[cfg(unix)]
    #[test]
    fn run_injects_agy_auto_update_disable_by_default_and_respects_explicit_override() {
        if std::env::var_os(crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some() {
            crate::agents::rerun_exact_test_with_env(
                "agents::checks::tests::run_injects_agy_auto_update_disable_by_default_and_respects_explicit_override",
                &[],
                &[crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV],
            );
            return;
        }
        let directory = std::env::temp_dir();
        let shell = Path::new("/bin/sh");
        let default_run = run(
            shell,
            &[
                "-c".into(),
                "printf '%s' \"$AGY_CLI_DISABLE_AUTO_UPDATE\"".into(),
            ],
            &[],
            None,
            &directory,
            Duration::from_secs(5),
        )
        .unwrap();
        assert!(default_run.ok());
        assert_eq!(default_run.stdout, "true");

        let overridden = run(
            shell,
            &[
                "-c".into(),
                "printf '%s' \"$AGY_CLI_DISABLE_AUTO_UPDATE\"".into(),
            ],
            &[(
                crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV.into(),
                "false".into(),
            )],
            None,
            &directory,
            Duration::from_secs(5),
        )
        .unwrap();
        assert!(overridden.ok());
        assert_eq!(overridden.stdout, "false");
    }

    #[cfg(unix)]
    #[test]
    fn respects_existing_server_environment_variable_without_overwriting() {
        if std::env::var("TAP_CODE_TEST_INHERITED_AGY_ENV").as_deref() != Ok("1") {
            crate::agents::rerun_exact_test_with_env(
                "agents::checks::tests::respects_existing_server_environment_variable_without_overwriting",
                &[
                    ("TAP_CODE_TEST_INHERITED_AGY_ENV", "1"),
                    (crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV, "keep-user-choice"),
                ],
                &[],
            );
            return;
        }

        let mut session_env = vec![("TERM".to_string(), "xterm-256color".to_string())];
        crate::agents::apply_default_child_env_vec(&mut session_env);
        assert!(!session_env
            .iter()
            .any(|(k, _)| k == crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV));

        let res = run(
            Path::new("/bin/sh"),
            &[
                "-c".into(),
                "printf '%s' \"$AGY_CLI_DISABLE_AUTO_UPDATE\"".into(),
            ],
            &[],
            None,
            &std::env::temp_dir(),
            Duration::from_secs(5),
        )
        .unwrap();
        assert!(res.ok());
        assert_eq!(res.stdout, "keep-user-choice");
    }
}
