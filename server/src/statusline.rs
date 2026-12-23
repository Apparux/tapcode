//! Claude Code 的 statusLine 命令（使用者同意後，只對 Tap-Code 啟動的會話以 `--settings` 掛上）。
//!
//! Claude Code 把模型、上下文用量、思考強度、5 小時／每週額度等整理成 JSON 交給 statusLine 命令；
//! 這裡把需要的欄位存到資料目錄，讓網頁顯示，然後照常執行使用者自己設定的 statusLine，
//! 終端底部看到的內容和原本一樣。任何錯誤都不影響 CLI：一律以 0 結束。

use serde_json::{json, Map, Value};
use std::{
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Stdio,
    time::{Duration, Instant},
};

const INPUT_LIMIT: u64 = 1024 * 1024;

pub fn run(data_dir: &Path, session: &str) {
    let mut input = Vec::new();
    let _ = std::io::stdin().take(INPUT_LIMIT).read_to_end(&mut input);
    if uuid::Uuid::parse_str(session).is_ok() {
        if let Ok(value) = serde_json::from_slice::<Value>(&input) {
            let _ = save(data_dir, session, &value);
        }
    }
    if let Some(output) = chain(&input, session) {
        let mut stdout = std::io::stdout();
        let _ = stdout.write_all(&output);
        let _ = stdout.flush();
    }
}

/// 只留網頁需要的欄位，其餘（路徑、工作目錄等）不存。
pub fn pick(value: &Value) -> Value {
    let mut out = Map::new();
    for key in [
        "model",
        "context_window",
        "effort",
        "thinking",
        "rate_limits",
        "output_style",
        "version",
        "fast_mode",
        "exceeds_200k_tokens",
    ] {
        if let Some(field) = value.get(key) {
            if !field.is_null() {
                out.insert(key.into(), field.clone());
            }
        }
    }
    if let Some(cost) = value.get("cost").and_then(Value::as_object) {
        let keep = [
            "total_cost_usd",
            "total_lines_added",
            "total_lines_removed",
            "total_duration_ms",
        ];
        let cost: Map<String, Value> = cost
            .iter()
            .filter(|(key, _)| keep.contains(&key.as_str()))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        out.insert("cost".into(), Value::Object(cost));
    }
    out.insert("at".into(), json!(crate::storage::now()));
    Value::Object(out)
}

/// statusLine 的共用百分比格式；各外掛確認來源後再交來，不把未知數字算成額度。
pub fn limits(value: &Value) -> Vec<crate::transcript::Limit> {
    value
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(kind, window)| {
            let used = window["used_percentage"]
                .as_f64()
                .filter(|used| used.is_finite())?;
            Some(crate::transcript::Limit {
                kind: kind.clone(),
                used_percent: used.clamp(0.0, 100.0),
                resets_at: window["resets_at"]
                    .as_f64()
                    .filter(|seconds| seconds.is_finite() && *seconds > 0.0)
                    .map(|seconds| {
                        if seconds > 1e12 {
                            (seconds / 1000.0) as u64
                        } else {
                            seconds as u64
                        }
                    }),
                window_minutes: window["window_minutes"]
                    .as_u64()
                    .filter(|minutes| *minutes > 0),
            })
        })
        .collect()
}

fn save(data_dir: &Path, session: &str, value: &Value) -> std::io::Result<()> {
    let directory = data_dir.join("statusline");
    std::fs::create_dir_all(&directory)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700));
    }
    let target = directory.join(format!("{session}.json"));
    let temporary = directory.join(format!("{session}.json.{}", std::process::id()));
    std::fs::write(&temporary, pick(value).to_string())?;
    std::fs::rename(&temporary, &target)
}

/// 使用者自己設定的 statusLine 命令（使用者、專案、本機設定，後者優先）；不是 Tap-Code 自己的才執行。
fn user_command(session: &str) -> Option<String> {
    let home = std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(PathBuf::from)
        .or_else(|| crate::native::user_home().map(|home| home.join(".claude")))?;
    let cwd = std::env::current_dir().ok();
    let mut files = vec![home.join("settings.json")];
    if let Some(cwd) = cwd {
        files.push(cwd.join(".claude/settings.json"));
        files.push(cwd.join(".claude/settings.local.json"));
    }
    let mut command = None;
    for file in files {
        let Ok(text) = std::fs::read_to_string(file) else {
            continue;
        };
        let Ok(settings) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let line = &settings["statusLine"];
        if line["type"].as_str() == Some("command") {
            if let Some(text) = line["command"]
                .as_str()
                .filter(|text| !text.trim().is_empty())
            {
                command = Some(text.to_string());
            }
        }
    }
    command.filter(|command| !command.contains(&format!("statusline {session}")))
}

fn chain(input: &[u8], session: &str) -> Option<Vec<u8>> {
    let command = user_command(session)?;
    // Unix 是 `sh -c`；Windows 照 Claude Code 的規則：有 Git Bash 用它，沒有用 PowerShell（見 cmdline.rs）。
    let mut proc = crate::cmdline::user_command(&command, true);
    proc.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    crate::agents::apply_default_child_env_std(&mut proc, &[]);
    let mut child = proc.spawn().ok()?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(input);
    }
    // 使用者的命令卡住時不拖住 CLI：最多等 3 秒。
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if started.elapsed() < Duration::from_secs(3) => {
                std::thread::sleep(Duration::from_millis(20))
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let mut output = Vec::new();
    child.stdout.take()?.read_to_end(&mut output).ok()?;
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_only_display_fields() {
        let picked = pick(&json!({
            "session_id": "x",
            "transcript_path": "/secret/path.jsonl",
            "cwd": "/work",
            "model": {"id": "claude-opus-5[1m]", "display_name": "Opus 5"},
            "context_window": {"used_percentage": 12.5, "context_window_size": 1000000},
            "effort": {"level": "max"},
            "rate_limits": {"five_hour": {"used_percentage": 40, "resets_at": 1792050000}},
            "cost": {"total_cost_usd": 1.5, "total_api_duration_ms": 10}
        }));
        assert!(picked.get("transcript_path").is_none());
        assert!(picked.get("cwd").is_none());
        assert_eq!(picked["model"]["display_name"], "Opus 5");
        assert_eq!(picked["rate_limits"]["five_hour"]["used_percentage"], 40);
        assert_eq!(picked["cost"], json!({"total_cost_usd": 1.5}));
        assert!(picked["at"].as_u64().is_some());
    }

    #[test]
    fn saves_atomically_under_data_dir() {
        let directory = tempfile::tempdir().unwrap();
        let id = "6a5281ee-99a6-4d48-986e-4b46f2a8da4a";
        save(directory.path(), id, &json!({"effort": {"level": "high"}})).unwrap();
        let text = std::fs::read_to_string(directory.path().join(format!("statusline/{id}.json")))
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&text).unwrap()["effort"]["level"],
            "high"
        );
    }
}
