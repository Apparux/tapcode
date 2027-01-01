//! Antigravity 單一會話的 statusLine，保存在 Tap-Code 資料目錄；不改原生設定與 hook。
use crate::agents::hooks::Hook;
use serde_json::{json, Value};
use std::{
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Stdio,
    time::{Duration, Instant},
};

pub const HOOKS: &[Hook] = &[Hook {
    id: "statusline",
    event: "statusLine",
    title: "会话状态与上下文",
    purpose: "读取当前会话标识、模型、工作状态与上下文，仅用于 Tap-Code 启动的会话。",
    without: "关闭后，新的会话可能无法关联对话记录；终端仍可使用。",
    since: Some("1.5.17"),
    trust_key: None,
}];

/// 狀態列的命令（`<執行檔> --data-dir <資料目錄> statusline <會話> --agent agy`）：Unix 經 sh（加單引號）；Windows
/// 官方沒寫 agy 用哪一種殼層跑，用 cmd 與 PowerShell 都能跑的一行（`cmdline::cmd_or_powershell`；路徑放不進去時
/// 改用 8.3 短名稱）。放不進去時是 `None`（不掛）。
pub fn command(server: &crate::cmdline::Server, session: &str) -> Option<String> {
    use crate::cmdline::{cmd_or_powershell, Shell};
    if !cfg!(windows) {
        return Some(format!(
            "{} statusline {session} --agent agy",
            server.base(Shell::Posix)?
        ));
    }
    let line = |server: &crate::cmdline::Server| {
        cmd_or_powershell(
            &server.program_text(Shell::Cmd)?,
            &[
                "--data-dir",
                &server.data_text(Shell::Cmd)?,
                "statusline",
                session,
                "--agent",
                "agy",
            ],
        )
    };
    line(server).or_else(|| line(&server.shortened()?))
}

/// 合併單次啟動的設定，不寫入 agy 的 settings.json。已有自訂狀態列時保留使用者的命令。`command` 是 `command` 組的
/// 狀態列命令（None 時掛不上）。
pub fn attach(command: Option<&str>, args: Vec<String>, hooks: &[&str]) -> (Vec<String>, bool) {
    let Some(command) = command.filter(|_| hooks.contains(&"statusline")) else {
        return (args, false);
    };
    let mut merged = json!({});
    let mut kept = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        let settings = if arg == "--settings" {
            i += 1;
            args.get(i).map(String::as_str)
        } else {
            arg.strip_prefix("--settings=")
        };
        if arg == "--settings" || arg.starts_with("--settings=") {
            let Some(settings) = settings else {
                return (args, false);
            };
            let parsed = serde_json::from_str::<Value>(settings).ok().or_else(|| {
                std::fs::read_to_string(settings)
                    .ok()
                    .and_then(|s| serde_json::from_str(&s).ok())
            });
            let Some(Value::Object(fields)) = parsed else {
                return (args, false);
            };
            for (key, value) in fields {
                merged[&key] = value;
            }
        } else {
            kept.push(arg.clone());
        }
        i += 1;
    }
    if merged["statusLine"]["command"].as_str().is_some() {
        return (args, false);
    }
    merged["statusLine"] = json!({
        "type": "command", "enabled": true, "stack_with_default": true,
        "command": command
    });
    kept.extend(["--settings".to_string(), merged.to_string()]);
    (kept, true)
}

pub fn pick(value: &Value) -> Value {
    let account_id = std::env::var(super::profile::STATUSLINE_ACCOUNT_ID_ENV)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let generation = std::env::var(super::profile::STATUSLINE_ACCOUNT_GENERATION_ENV)
        .ok()
        .and_then(|s| s.trim().parse::<u64>().ok());
    pick_with_account(value, account_id.as_deref(), generation)
}

/// 抽取狀態列欄位並附帶所屬會話的帳號識別（僅寫入不透明 ID 與世代，不寫任何憑證或信箱）。
pub fn pick_with_account(
    value: &Value,
    account_id: Option<&str>,
    generation: Option<u64>,
) -> Value {
    let mut picked = crate::statusline::pick(value);
    picked["rate_limits"] = rates(value, picked["at"].as_u64().unwrap_or(0));
    for key in [
        "conversation_id",
        "agent_state",
        "cycle_mode",
        "auto_mode_available",
        "tool_confirmation_pending",
        "quota",
        "sandbox",
        "subagents",
        "task_count",
    ] {
        if let Some(field) = value.get(key) {
            picked[key] = field.clone();
        }
    }
    if let Some(effort) = value["model"].get("effort") {
        picked["effort"] = json!({"level":effort});
    }
    // 啟動與恢復認證期間（agent_state == "authenticating"）CLI 尚未套用 --model，會先回報全域 settings.json 的預設模型；
    // 剝離 model 與 effort，避免前端在認證期間短暫閃現錯誤模型。
    if value["agent_state"] == "authenticating" {
        if let Some(fields) = picked.as_object_mut() {
            fields.remove("model");
            fields.remove("effort");
        }
    }
    // CLI 的估算不能混入目前沒有估算標記的共用金額欄位。
    if value["cost"]["estimated"] == false {
        if let Some(cost) = value["cost"].get("total_usd") {
            picked["cost"]["total_cost_usd"] = cost.clone();
        }
    }
    picked["permission_mode"] = value
        .get("cycle_mode")
        .cloned()
        .unwrap_or_else(|| json!("manual"));
    picked["product"] = json!("antigravity");
    if let Some(id) = account_id.filter(|id| !id.is_empty()) {
        picked["account_id"] = json!(id);
    }
    if let Some(generation) = generation {
        picked["account_generation"] = json!(generation);
    }
    normalize_context_window(&mut picked);
    picked
}

/// 推算並正規化 Antigravity `statusLine` 的實際上下文上限：
/// - Antigravity 新版將 `used_percentage` 對齊自動壓縮上限，而 `context_window_size` 仍維持模型原始容量；
///   此處以 `total_input_tokens ÷ used_percentage × 100` 四捨五入推算實際上限寫回 `context_window_size`，
///   並以 `raw_context_window_size` 保留模型原始容量供模型目錄記錄使用。
/// - 僅處理 `product == "antigravity"`，且重複呼叫結果完全相同（冪等）。
pub fn normalize_context_window(value: &mut Value) {
    const MIN_REASONABLE_WINDOW: u64 = 1_024;
    const MAX_REL_ROUNDING_ERROR: f64 = 0.01;

    if value.get("product").and_then(Value::as_str) != Some("antigravity") {
        return;
    }
    let Some(ctx) = value
        .get_mut("context_window")
        .and_then(Value::as_object_mut)
    else {
        return;
    };

    // 已正規化過的資料不再以可能已被截頂至 100 的百分比重新反推，確保重複處理結果完全一致。
    if ctx
        .get("raw_context_window_size")
        .and_then(Value::as_u64)
        .is_some_and(|n| n > 0)
    {
        clamp_percentage_ceiling(ctx);
        return;
    }

    let Some(raw_size) = ctx
        .get("context_window_size")
        .and_then(Value::as_u64)
        .filter(|n| *n > 0)
    else {
        return;
    };

    let effective_size =
        infer_effective_window(ctx, raw_size, MIN_REASONABLE_WINDOW, MAX_REL_ROUNDING_ERROR)
            .unwrap_or(raw_size);

    ctx.insert("raw_context_window_size".into(), json!(raw_size));
    ctx.insert("context_window_size".into(), json!(effective_size));
    clamp_percentage_ceiling(ctx);
}

fn clamp_percentage_ceiling(ctx: &mut serde_json::Map<String, Value>) {
    if ctx
        .get("used_percentage")
        .and_then(Value::as_f64)
        .is_some_and(|pct| pct.is_finite() && pct > 100.0)
    {
        ctx.insert("used_percentage".into(), json!(100.0));
    }
    if ctx
        .get("remaining_percentage")
        .and_then(Value::as_f64)
        .is_some_and(|rem| rem.is_finite() && rem < 0.0)
    {
        ctx.insert("remaining_percentage".into(), json!(0.0));
    }
}

/// 估算百分比欄位若經取整可能帶來的半步誤差：整數為 0.5、一位小數為 0.05、兩位小數為 0.005，三位以上視為完整浮點。
fn percentage_half_ulp(val: &Value, pct: f64) -> f64 {
    if val.is_i64() || val.is_u64() || (pct - pct.round()).abs() < 1e-9 {
        0.5
    } else if (pct * 10.0 - (pct * 10.0).round()).abs() < 1e-8 {
        0.05
    } else if (pct * 100.0 - (pct * 100.0).round()).abs() < 1e-7 {
        0.005
    } else {
        0.0
    }
}

fn infer_effective_window(
    ctx: &serde_json::Map<String, Value>,
    raw_size: u64,
    min_reasonable: u64,
    max_rel_error: f64,
) -> Option<u64> {
    let tokens = ctx
        .get("total_input_tokens")
        .and_then(Value::as_u64)
        .filter(|n| *n > 0)?;
    let pct_val = ctx.get("used_percentage")?;
    let pct = pct_val
        .as_f64()
        .filter(|p| p.is_finite() && *p > 0.0 && *p <= 10_000.0)?;

    let half_ulp = percentage_half_ulp(pct_val, pct);
    if half_ulp / pct > max_rel_error {
        return None;
    }

    let estimated = (tokens as f64 / pct) * 100.0;
    if !estimated.is_finite() || estimated <= 0.0 || estimated > u64::MAX as f64 {
        return None;
    }

    // 與模型原始容量僅差浮點誤差時視為相同，維持原始容量。
    let float_tol = (raw_size as f64 * 1e-6).max(2.0);
    if (estimated - raw_size as f64).abs() <= float_tol {
        return Some(raw_size);
    }

    let rounded = estimated.round() as u64;
    if rounded < min_reasonable || rounded > raw_size {
        return None;
    }
    Some(rounded)
}

fn settings_path_from_env(
    override_path: Option<PathBuf>,
    home: Option<PathBuf>,
) -> Option<PathBuf> {
    override_path
        .filter(|path| !path.as_os_str().is_empty())
        .or_else(|| home.map(|p| p.join(".gemini/antigravity-cli/settings.json")))
}

/// 官方 quota 回報剩餘比例，共用介面顯示已用百分比；沒有比例的絕對餘額不能假造百分比。
pub fn rates(value: &Value, at: u64) -> Value {
    let mut rates = serde_json::Map::new();
    for (kind, bucket) in value["quota"].as_object().into_iter().flatten() {
        if bucket["disabled"] == true || kind.is_empty() || kind.len() > 120 {
            continue;
        }
        let Some(remaining) = bucket["remaining_fraction"]
            .as_f64()
            .filter(|n| n.is_finite())
        else {
            continue;
        };
        if !(0.0..=1.0).contains(&remaining) {
            continue;
        }
        let reset = bucket["reset_time"]
            .as_str()
            .and_then(crate::transcript::parse_timestamp)
            .filter(|ms| *ms > 0)
            .map(|ms| ms / 1000)
            .or_else(|| {
                bucket["reset_in_seconds"]
                    .as_u64()
                    .filter(|seconds| *seconds > 0)
                    .and_then(|seconds| (at / 1000).checked_add(seconds))
            });
        let mut rate = json!({"used_percentage":(1.0 - remaining) * 100.0});
        if let Some(reset) = reset {
            rate["resets_at"] = json!(reset);
        }
        let minutes = if kind.ends_with("-5h") {
            Some(300)
        } else if kind.ends_with("-weekly") {
            Some(10080)
        } else {
            None
        };
        if let Some(minutes) = minutes {
            rate["window_minutes"] = json!(minutes);
        }
        rates.insert(kind.clone(), rate);
    }
    Value::Object(rates)
}

pub fn run(data: &Path, session: &str) {
    // 先記本程序收到呼叫的時間；等待 stdin 或檔案鎖不能把較舊一輪變成最新。
    let observed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as u64;
    let mut input = Vec::new();
    let _ = std::io::stdin().take(1024 * 1024).read_to_end(&mut input);
    if crate::native::session_uuid(session).is_none() {
        return;
    }
    if let Ok(value) = serde_json::from_slice::<Value>(&input) {
        if value["product"] == "antigravity" {
            let _ = save(data, session, pick(&value), observed);
        }
    }
    // 原生設定中的自訂狀態列照常執行，避免監看功能改變使用者原有終端內容。
    // 若此會話使用獨立設定檔目錄，優先讀取該目錄下的 settings.json。
    let path = settings_path_from_env(
        std::env::var_os(super::profile::STATUSLINE_SETTINGS_ENV).map(PathBuf::from),
        crate::native::user_home(),
    );
    let config = path
        .and_then(|p| std::fs::read(p).ok())
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok());
    let command = config
        .as_ref()
        .filter(|v| v["statusLine"]["enabled"] != false)
        .and_then(|v| v["statusLine"]["command"].as_str())
        .filter(|s| !s.contains("--agent agy"));
    if let Some(command) = command {
        // Unix 是 `sh -c`；Windows 用 PowerShell，沒有才用 cmd（見 cmdline.rs）。
        let mut proc = crate::cmdline::user_command(command, false);
        proc.stdin(Stdio::piped())
            .stdout(Stdio::inherit())
            .stderr(Stdio::null());
        crate::agents::apply_default_child_env_std(&mut proc, &[]);
        if let Ok(mut child) = proc.spawn() {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(&input);
            }
            let start = Instant::now();
            while matches!(child.try_wait(), Ok(None)) {
                if start.elapsed() >= Duration::from_secs(3) {
                    let _ = child.kill();
                    let _ = child.wait();
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    }
}

fn save(data: &Path, session: &str, mut value: Value, observed: u64) -> std::io::Result<()> {
    let directory = data.join("statusline");
    std::fs::create_dir_all(&directory)?;
    crate::system::access::set_mode(&directory, 0o700)?;
    let target = directory.join(format!("{session}.json"));
    let _lock = crate::system::access::lock_exclusive(&directory.join(format!("{session}.lock")))?;
    let previous = match std::fs::read(&target) {
        Ok(bytes) => serde_json::from_slice::<Value>(&bytes).ok(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let at = observed / 1_000_000;
    if previous.as_ref().is_some_and(|p| {
        // 短暫逆序來自並行 hook；大幅領先表示牆鐘已回撥，不讓舊狀態凍結。
        let prev_at = p["at"].as_u64().unwrap_or(0);
        prev_at.saturating_sub(at) <= 10_000
            && (prev_at, p["observedNs"].as_u64().unwrap_or(0)) > (at, observed)
    }) {
        return Ok(());
    }
    value["at"] = json!(at);
    value["observedNs"] = json!(observed);
    let temporary = directory.join(format!(
        "{session}.json.{}.{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::write(&temporary, value.to_string())?;
    let renamed = std::fs::rename(&temporary, &target);
    if renamed.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    renamed
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(any(unix, windows))]
    #[test]
    fn concurrent_writes_preserve_the_latest_observation_even_in_the_same_millisecond() {
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().join("statusline");
        std::fs::create_dir(&dir).unwrap();
        let guard = crate::system::access::lock_exclusive(&dir.join("test.lock")).unwrap();
        std::thread::scope(|scope| {
            let (tx, rx) = std::sync::mpsc::channel();
            for (time, state) in [(9000001, "working"), (9000002, "idle")] {
                let tx = tx.clone();
                let path = d.path();
                scope.spawn(move || {
                    tx.send(()).unwrap();
                    save(path, "test", json!({"agent_state":state}), time).unwrap();
                });
            }
            rx.recv().unwrap();
            rx.recv().unwrap();
            assert!(!dir.join("test.json").exists());
            drop(guard);
        });
        save(d.path(), "test", json!({"agent_state":"tool_use"}), 8000000).unwrap();
        let got: Value =
            serde_json::from_slice(&std::fs::read(dir.join("test.json")).unwrap()).unwrap();
        assert_eq!(got["agent_state"], "idle");
        assert_eq!(got["at"], 9);
        assert!(dir.join("test.lock").is_file());
    }
    #[test]
    fn equal_observations_clock_rollback_and_corrupt_files_allow_new_reports() {
        let d = tempfile::tempdir().unwrap();
        let file = d.path().join("statusline/test.json");
        let put = |time, v| save(d.path(), "test", json!({"state":v}), time).unwrap();
        let read = || {
            serde_json::from_slice::<Value>(&std::fs::read(&file).unwrap()).unwrap()["state"]
                .clone()
        };
        let now = 20_000_000_005;
        put(now, "working");
        put(now - 1, "older");
        assert_eq!(read(), "working");
        put(now, "idle");
        assert_eq!(read(), "idle");
        put(1, "reviewing");
        assert_eq!(read(), "reviewing");
        std::fs::write(&file, "{").unwrap();
        put(0, "recovered");
        assert_eq!(read(), "recovered");
    }
    #[test]
    fn subscription_quota_uses_remaining_fraction_and_native_reset_times() {
        let mut source: Value =
            serde_json::from_str(include_str!("testdata/1.5.17-quota.json")).unwrap();
        source["quota"]["gemini-5h"]["remaining_fraction"] = json!(0.75);
        source["quota"]["gemini-weekly"]["remaining_fraction"] = json!(0.9831232);
        let rates = rates(&source, source["at"].as_u64().unwrap());
        assert_eq!(rates["gemini-5h"]["used_percentage"], 25.0);
        assert!(
            (rates["gemini-weekly"]["used_percentage"].as_f64().unwrap() - 1.68768).abs() < 0.00001
        );
        assert_eq!(rates["gemini-5h"]["window_minutes"], 300);
        assert_eq!(rates["gemini-weekly"]["window_minutes"], 10080);
        assert_eq!(rates["gemini-5h"]["resets_at"], 1795689031_u64);
        assert!(rates["3p-5h"].get("resets_at").is_none());
        let picked = pick(&source);
        assert_eq!(picked["rate_limits"], rates);
        assert_eq!(picked["quota"], source["quota"]);
    }

    #[test]
    fn missing_disabled_or_absolute_only_buckets_do_not_invent_percentages() {
        let source = json!({"quota":{
            "valid-5h":{"remaining_fraction":0.0,"reset_in_seconds":60},
            "full-weekly":{"remaining_fraction":1.0},
            "disabled":{"remaining_fraction":0.3,"disabled":true},
            "absolute":{"remaining_amount":100},
            "negative":{"remaining_fraction":-0.1},
            "overflow":{"remaining_fraction":1.1},
            "text":{"remaining_fraction":"0.3"}
        }});
        let found = rates(&source, 100_000);
        assert_eq!(found.as_object().unwrap().len(), 2);
        assert_eq!(found["valid-5h"]["used_percentage"], 100.0);
        assert_eq!(found["valid-5h"]["resets_at"], 160);
        assert_eq!(found["full-weekly"]["used_percentage"], 0.0);
        assert!(rates(&json!({}), 0).as_object().unwrap().is_empty());
    }

    #[test]
    fn session_settings_are_merged_without_replacing_custom_status_commands() {
        let args = vec![
            "--model".into(),
            "example".into(),
            "--settings".into(),
            r#"{"modelProvider":"gemini","notifications":true}"#.into(),
        ];
        let (args, on) = attach(
            Some("tap-code-server statusline session --agent agy"),
            args,
            &["statusline"],
        );
        assert!(on);
        let settings: Value = serde_json::from_str(args.last().unwrap()).unwrap();
        assert_eq!(settings["modelProvider"], "gemini");
        assert_eq!(settings["notifications"], true);
        assert!(settings["statusLine"]["command"]
            .as_str()
            .unwrap()
            .ends_with("--agent agy"));
        let custom = vec![
            "--settings".into(),
            r#"{"statusLine":{"command":"own-status"}}"#.into(),
        ];
        assert_eq!(
            attach(Some("tap"), custom.clone(), &["statusline"]),
            (custom, false)
        );
        // 命令組不起來（路徑放不進去）：不掛。
        assert_eq!(
            attach(None, vec!["--model".into()], &["statusline"]),
            (vec!["--model".to_string()], false)
        );
        let malformed = vec!["--settings".into(), "{".into()];
        assert_eq!(
            attach(Some("tap"), malformed.clone(), &["statusline"]),
            (malformed, false)
        );
    }
    #[test]
    fn private_account_and_arbitrary_paths_are_not_persisted() {
        let picked = pick_with_account(
            &json!({"conversation_id":"id","agent_state":"working","model":{"id":"model","effort":"high"},"cost":{"total_usd":1.2,"estimated":false},"email":"secret@example.com","transcript_path":"/private/log","cwd":"/private"}),
            Some("acct-alpha"),
            Some(3),
        );
        assert_eq!(picked["effort"]["level"], "high");
        assert_eq!(picked["cost"]["total_cost_usd"], 1.2);
        assert_eq!(picked["account_id"], "acct-alpha");
        assert_eq!(picked["account_generation"], 3);
        assert!(picked.get("email").is_none());
        assert!(picked.get("transcript_path").is_none());
        assert!(picked.get("cwd").is_none());
    }

    #[test]
    fn statusline_settings_path_prefers_session_profile_directory() {
        let profile_settings = PathBuf::from("/tmp/profile-a/antigravity-cli/settings.json");
        let home = PathBuf::from("/tmp/fake-home");
        assert_eq!(
            settings_path_from_env(Some(profile_settings.clone()), Some(home.clone())),
            Some(profile_settings)
        );
        assert_eq!(
            settings_path_from_env(Some(PathBuf::new()), Some(home.clone())),
            Some(home.join(".gemini/antigravity-cli/settings.json"))
        );
        assert_eq!(
            settings_path_from_env(None, Some(home.clone())),
            Some(home.join(".gemini/antigravity-cli/settings.json"))
        );
    }

    #[test]
    fn authenticating_statusline_strips_transient_global_model_and_effort() {
        let picked = pick_with_account(
            &json!({
                "product": "antigravity",
                "conversation_id": "",
                "agent_state": "authenticating",
                "effort": {"level": "medium"},
                "model": {
                    "id": "Gemini Carbon (Medium)",
                    "display_name": "Gemini Carbon (Medium)",
                    "effort": "medium"
                },
                "quota": {
                    "gemini-5h": { "remaining_fraction": 0.9, "reset_in_seconds": 1800 }
                }
            }),
            None,
            None,
        );
        assert_eq!(picked["agent_state"], "authenticating");
        assert!(picked.get("model").is_none());
        assert!(picked.get("effort").is_none());
        assert!(
            (picked["rate_limits"]["gemini-5h"]["used_percentage"]
                .as_f64()
                .unwrap()
                - 10.0)
                .abs()
                < 0.00001
        );
    }

    #[test]
    fn context_window_normalizes_auto_compact_ceiling_preserves_raw_and_stays_idempotent() {
        // 1. 新版（如 1.6.4）：411925 ÷ 80.4541015625% → 推算上限正好為 512000，保留原始容量 1048576。
        let mut v164 = pick(&json!({
            "product": "antigravity",
            "agent_state": "idle",
            "context_window": {
                "total_input_tokens": 411_925,
                "used_percentage": 80.4541015625,
                "remaining_percentage": 19.5458984375,
                "context_window_size": 1_048_576
            }
        }));
        assert_eq!(v164["context_window"]["context_window_size"], 512_000);
        assert_eq!(v164["context_window"]["raw_context_window_size"], 1_048_576);
        let snapshot_v164 = v164.clone();
        normalize_context_window(&mut v164);
        assert_eq!(v164, snapshot_v164, "重複正規化結果必須完全相同");

        // 自訂 AGY_CLI_AUTO_COMPACT_OVERRIDE（例如 320000）亦依實際比例動態推算，不寫死 512000。
        let custom_ceiling = pick(&json!({
            "product": "antigravity",
            "agent_state": "idle",
            "context_window": {
                "total_input_tokens": 160_000,
                "used_percentage": 50.0,
                "context_window_size": 1_048_576
            }
        }));
        assert_eq!(
            custom_ceiling["context_window"]["context_window_size"],
            320_000
        );
        assert_eq!(
            custom_ceiling["context_window"]["raw_context_window_size"],
            1_048_576
        );

        // 2. 超過 100% 用量（514274 ÷ 100.444140625%）：總量仍為 512000，百分比截頂為 100，且重複正規化不漂移。
        let mut over = pick(&json!({
            "product": "antigravity",
            "agent_state": "working",
            "context_window": {
                "total_input_tokens": 514_274,
                "used_percentage": 100.444140625,
                "remaining_percentage": -0.444140625,
                "context_window_size": 1_048_576
            }
        }));
        assert_eq!(over["context_window"]["context_window_size"], 512_000);
        assert_eq!(over["context_window"]["raw_context_window_size"], 1_048_576);
        assert_eq!(over["context_window"]["used_percentage"], 100.0);
        assert_eq!(over["context_window"]["remaining_percentage"], 0.0);
        let snapshot_over = over.clone();
        normalize_context_window(&mut over);
        normalize_context_window(&mut over);
        assert_eq!(
            over, snapshot_over,
            "超過 100% 截頂後重複正規化不得重算成 514274"
        );

        // 3. 舊版（如 1.5.26）與微小浮點誤差：推算結果接近 1048576 時維持 1048576。
        let mut legacy_1526 = pick(&json!({
            "product": "antigravity",
            "agent_state": "idle",
            "context_window": {
                "total_input_tokens": 13_685,
                "used_percentage": 1.3051033020019531,
                "context_window_size": 1_048_576
            }
        }));
        assert_eq!(
            legacy_1526["context_window"]["context_window_size"],
            1_048_576
        );
        assert_eq!(
            legacy_1526["context_window"]["raw_context_window_size"],
            1_048_576
        );
        let float_drift_pct = (411_925.0 / 1_048_576.4) * 100.0;
        let mut slight_drift = json!({
            "product": "antigravity",
            "context_window": {
                "total_input_tokens": 411_925,
                "used_percentage": float_drift_pct,
                "context_window_size": 1_048_576
            }
        });
        normalize_context_window(&mut slight_drift);
        assert_eq!(
            slight_drift["context_window"]["context_window_size"],
            1_048_576
        );
        let snapshot_legacy = legacy_1526.clone();
        normalize_context_window(&mut legacy_1526);
        assert_eq!(legacy_1526, snapshot_legacy);

        // 4. 用量為 0、缺少欄位、超過原始容量或明顯不合理時維持原值。
        for unchanged in [
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 0,
                    "used_percentage": 0,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 120_000,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 800_000,
                    "used_percentage": 50.0,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 10,
                    "used_percentage": 95.123456,
                    "context_window_size": 1_048_576
                }
            }),
        ] {
            let mut item = unchanged.clone();
            normalize_context_window(&mut item);
            assert_eq!(
                item["context_window"]["context_window_size"], 1_048_576,
                "{unchanged}"
            );
        }

        // 5. 低用量且百分比已取整（精度不足）時維持原值，避免顯示來回跳動的數字。
        for low_rounded in [
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 7_000,
                    "used_percentage": 1,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 12_000,
                    "used_percentage": 2,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 6_682,
                    "used_percentage": 1.3,
                    "context_window_size": 1_048_576
                }
            }),
            json!({
                "product": "antigravity",
                "context_window": {
                    "total_input_tokens": 700,
                    "used_percentage": 0.14,
                    "context_window_size": 1_048_576
                }
            }),
        ] {
            let mut item = low_rounded.clone();
            normalize_context_window(&mut item);
            assert_eq!(
                item["context_window"]["context_window_size"], 1_048_576,
                "低用量取整應維持原始視窗：{low_rounded}"
            );
        }

        // 6. 非 antigravity 的資料不得改動。
        let claude = json!({
            "context_window": {
                "total_input_tokens": 411_925,
                "used_percentage": 80.4541015625,
                "context_window_size": 1_000_000
            }
        });
        let mut claude_copy = claude.clone();
        normalize_context_window(&mut claude_copy);
        assert_eq!(claude_copy, claude);
    }
}
