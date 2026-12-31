//! Codex 的啟動與設定（見 [`crate::harness::cli::Cli`]）：`resume <id>` 與它最近的對話、`-c hooks.…` 只對
//! 這個會話掛上審批與提問的 hook（要它先信任）、config.toml 與 AGENTS.md、prompts、供應者與模型目錄。

use crate::{
    agents::{
        checks::Auth,
        current::{self, Current},
        files::{ConfigFile, Format},
        hooks::Hook,
        install::Install,
        probe::Target,
        releases::{Notes, Registry, Source},
        Profile,
    },
    approvals::{Decision, REASON_CHARS},
    commands::{self, Command},
    harness::{
        cli::{given, kept_args, Cli, Verdict},
        ui_cards::{self, UiCards},
    },
    models::Model,
    native::Native,
    sessions::reconnect::Last,
    startup::Prompt,
};
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::{
    cmp::Ordering,
    collections::HashSet,
    path::{Path, PathBuf},
};

use super::rollout;

pub struct Codex;

/// hook（`-c hooks.…`）照 0.166.0 核對過；更早的版本設定的寫法可能不同，不加上，免得開不起來。
const HOOKS_SINCE: &str = "0.166.0";
/// 0.157.0 起互動式 Codex 預設連向共用的背景 app-server 守護程序：會話之間會共用啟動時的 config.toml、
/// 環境變數（含 TAP_CODE_SESSION）與開啟的 rollout，結束第一個會話時也會連帶終止守護程序。支援的版本一律
/// 改為進程內執行（`--no-daemon`），讓每個會話獨立讀取最新設定與環境。
const NO_DAEMON_SINCE: &str = "0.157.0";
/// 打開計畫工具 update_plan 的設定項（0.177 起預設關閉；設定 → Agent →「任务清单」）。
const UPDATE_PLAN: &str = "tools.update_plan.enabled";
/// 帶「互动式卡片」說明用的設定項：Codex 的技能資料夾不能用 `-c` 指定，能只對一個會話加說明的只有它。`-c` 會整個
/// 蓋掉其他地方設的同一項，所以使用者自己設了就不加。
const DEVELOPER_INSTRUCTIONS: &str = "developer_instructions";
const CARDS_TAKEN: &str = "Codex 配置已设置 developer_instructions，为避免覆盖，不会加入卡片说明";
/// 說明檔的名稱。
const CARDS_FILE: &str = "ui-cards.md";
/// hook 命令在 `-c hooks.…` 裡的欄位（`command="…"`；Windows 另有 `commandWindows`）。命令裡不放會話 ID（hook 照
/// 環境變數 TAP_CODE_SESSION）。
///
/// Unix 照舊：`<執行檔> --data-dir <資料目錄> permission`，路徑加單引號，放不進去（有引號或反斜線）時不掛。Windows
/// 官方沒寫 `commandWindows` 用哪一種殼層跑（cmd 與 PowerShell 都有人回報），寫成兩種都照一樣的參數跑的一行
/// （`cmdline::cmd_or_powershell`，路徑放不進去時改用 8.3 短名稱），`command` 與 `commandWindows` 都放這一行，TOML
/// 字串照規則跳脫。
fn hook_command(server: &crate::cmdline::Server) -> Option<String> {
    use crate::cmdline::{cmd_or_powershell, Shell};
    if !cfg!(windows) {
        let command = format!("{} permission", server.base(Shell::Posix)?);
        return Some(format!("command=\"{command}\""));
    }
    let line = |server: &crate::cmdline::Server| {
        cmd_or_powershell(
            &server.program_text(Shell::Cmd)?,
            &["--data-dir", &server.data_text(Shell::Cmd)?, "permission"],
        )
    };
    let line = line(server).or_else(|| line(&server.shortened()?))?;
    let text = toml_string(&line);
    Some(format!("command={text},commandWindows={text}"))
}

/// 會影響這個會話的 Codex 設定檔：使用者的 config.toml 與配置檔（`<名稱>.config.toml`，不管這次選不選它）、專案（目前
/// 資料夾與每一層上層的 `.codex/config.toml`）、整台機器的。
fn config_files(native: &Native, cwd: Option<&Path>) -> Vec<PathBuf> {
    let mut files = vec![native.codex_dir.join("config.toml")];
    files.extend(
        std::fs::read_dir(&native.codex_dir)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|item| item.file_name().to_string_lossy().ends_with(".config.toml"))
            .map(|item| item.path()),
    );
    files.extend(
        cwd.into_iter()
            .flat_map(Path::ancestors)
            .map(|dir| dir.join(".codex").join("config.toml")),
    );
    if cfg!(unix) {
        files.extend(
            ["config.toml", "managed_config.toml"].map(|name| Path::new("/etc/codex").join(name)),
        );
    }
    if cfg!(windows) {
        files.push(windows_system_config(
            std::env::var_os("PROGRAMDATA").as_deref(),
        ));
    }
    files
}

/// Windows 上整台機器的設定檔（0.157.0 至 0.180.0 的原始碼）。Codex 的設定目錄裡也可能有 `managed_config.toml`，但它在 Windows
/// 上只提示已忽略、不採用內容，所以不看。
fn windows_system_config(program_data: Option<&std::ffi::OsStr>) -> PathBuf {
    program_data
        .filter(|value| !value.is_empty())
        .map_or_else(|| PathBuf::from(r"C:\ProgramData"), PathBuf::from)
        .join("OpenAI")
        .join("Codex")
        .join("config.toml")
}

/// 這個設定檔有沒有設 `key`（最上層，或舊寫法的 `[profiles.<名稱>]`）；讀不到時是 Err。只看有沒有，不取出內容。
fn sets_key(path: &Path, key: &str) -> std::io::Result<bool> {
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    if !text.contains(key) {
        return Ok(false);
    }
    // 格式有誤、讀不出是哪一層時當成有：寧可不加說明，也不蓋掉使用者的。
    let Ok(config) = text.parse::<toml::Table>() else {
        return Ok(true);
    };
    let in_profile = config
        .get("profiles")
        .and_then(toml::Value::as_table)
        .is_some_and(|profiles| {
            profiles
                .values()
                .filter_map(toml::Value::as_table)
                .any(|profile| profile.contains_key(key))
        });
    Ok(config.contains_key(key) || in_profile)
}

/// TOML 的基本字串（雙引號）：`\`、`"` 與控制字元照規則跳脫。
fn toml_string(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            ch if ch.is_control() => out.push_str(&format!("\\u{:04X}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

/// 開始時的權限組合（照它自己 /permissions 選單裡的）：auto 是 Ask for approval（舊的寫法），auto-review
/// 是 Approve for me。Full access 跟 Claude Code 的跳過權限一樣不能設成預設。
const MODES: [&str; 3] = ["read-only", "auto", "auto-review"];
/// 這些旗標後面跟著一個值（Codex 的 -c 是設定，帶值）。
const VALUED: [&str; 4] = ["--model", "-m", "-c", "--config"];

const APPROVALS: Hook = Hook {
    id: "approvals",
    event: "PermissionRequest",
    title: "审批卡",
    purpose: "Codex 请求批准命令或改动时，在对话页上显示审批卡，可以直接允许、拒绝或拒绝并说明。",
    without: "关闭后只能在终端里批准。",
    since: Some(HOOKS_SINCE),
    trust_key: Some("permission_request"),
};

const QUESTIONS: Hook = Hook {
    id: "questions",
    event: "PreToolUse · request_user_input",
    title: "提问卡",
    purpose:
        "Codex 在 Plan 模式里提问时，在对话页上显示提问卡，回答后由 Tap-Code 在终端里替你选择。",
    without: "关闭后只能在终端里回答。",
    since: Some(HOOKS_SINCE),
    trust_key: Some("pre_tool_use"),
};

/// Windows：讀不到 Codex 開著哪些檔案，會話開始時由它交來紀錄的位置（見 rollout.rs 的 `bind`）。
const BINDING: Hook = Hook {
    id: "binding",
    event: "SessionStart",
    title: "对话关联",
    purpose: "Codex 启动或开始新对话时交来对话记录的位置，Tap-Code 据此关联对话、判断是否忙碌。",
    without: "关闭后（或 Codex 低于 0.166.0 时），在 Windows 上无法关联这个会话的对话记录：对话页看不到内容，也无法判断是否忙碌。",
    since: Some(HOOKS_SINCE),
    trust_key: Some("session_start"),
};

const HOOKS: &[Hook] = if cfg!(windows) {
    &[APPROVALS, QUESTIONS, BINDING]
} else {
    &[APPROVALS, QUESTIONS]
};

/// 選項的長名稱（短的換成長的，`--x=y` 只看 `--x`）；不是選項時是 `None`。
fn flag(arg: &str) -> Option<&str> {
    if !arg.starts_with('-') || arg == "-" {
        return None;
    }
    if arg.starts_with("-C") && arg.len() > 2 {
        return Some("--cd");
    }
    let flag = match arg.split_once('=') {
        Some((flag, _)) if arg.starts_with("--") => flag,
        _ => arg,
    };
    Some(match flag {
        "-m" => "--model",
        "-s" => "--sandbox",
        "-a" => "--ask-for-approval",
        "-p" => "--profile",
        "-C" => "--cd",
        "-i" => "--image",
        "-c" => "--config",
        other => other,
    })
}

/// 預設的參數去掉請求裡已經有的選項（連同它後面的值）；可以給好幾次的（`-c` 設定、附圖、多的
/// 目錄、開關功能）照樣帶。
fn without_given(defaults: &[String], args: &[String]) -> Vec<String> {
    const REPEATABLE: [&str; 5] = ["--config", "--image", "--add-dir", "--enable", "--disable"];
    let given: HashSet<&str> = args.iter().filter_map(|arg| flag(arg)).collect();
    let mut kept = Vec::new();
    let mut keep = true;
    for arg in defaults {
        if let Some(flag) = flag(arg) {
            keep = REPEATABLE.contains(&flag) || !given.contains(flag);
        }
        if keep {
            kept.push(arg.clone());
        }
    }
    kept
}

/// 去掉參數裡 Tap-Code 之前掛的 hook（`-c hooks.PermissionRequest=…`、`-c hooks.PreToolUse=…`，
/// 命令是 `… permission`）：恢復時沿用原本的參數，再照現在的重掛。使用者自己的其他設定不動。
pub fn without_hooks(args: Vec<String>) -> Vec<String> {
    let ours = |value: &str| {
        (value.starts_with("hooks.PermissionRequest=")
            || value.starts_with("hooks.PreToolUse=")
            || value.starts_with("hooks.SessionStart="))
            && value.contains(" permission\"")
    };
    let mut out = Vec::with_capacity(args.len());
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if (arg == "-c" || arg == "--config")
            && args.get(index + 1).is_some_and(|value| ours(value))
        {
            index += 2;
            continue;
        }
        if arg.strip_prefix("--config=").is_some_and(ours) {
            index += 1;
            continue;
        }
        out.push(arg.clone());
        index += 1;
    }
    out
}

/// 信任紀錄的鍵屬於啟動參數（`-c`）加上的 hook 時，取出來源之後的部分。來源不是真的檔案，Codex 仍把它寫成絕對路徑：
/// Unix 是 `/<session-flags>/config.toml`，Windows 是 `C:\<session-flags>\config.toml`（0.166.0 至 0.180.0 的原始碼）。
/// 兩種都認，不看這台電腦的系統。
fn session_flags_key(key: &str) -> Option<&str> {
    ["/<session-flags>/", r"C:\<session-flags>\"]
        .iter()
        .find_map(|source| key.strip_prefix(source))
}

/// 信任過的、經啟動參數（`-c`）加上的 hook 事件：它把信任記在 config.toml 的
/// `[hooks.state."<來源>:<事件>:<組>:<序>"]`，帶著 `trusted_hash`（來源見 `session_flags_key`）。
/// 雜湊照 hook 的內容算，命令換了它會再問一次（對話頁上的信任卡片）；這裡只看記錄在不在。
pub fn trusted(config: &str) -> Vec<String> {
    let Ok(table) = config.parse::<toml::Table>() else {
        return Vec::new();
    };
    let Some(state) = table
        .get("hooks")
        .and_then(|hooks| hooks.get("state"))
        .and_then(toml::Value::as_table)
    else {
        return Vec::new();
    };
    let mut events = Vec::new();
    for (key, entry) in state {
        let Some(rest) = session_flags_key(key) else {
            continue;
        };
        let trusted = entry
            .get("trusted_hash")
            .and_then(toml::Value::as_str)
            .is_some_and(|hash| !hash.is_empty())
            && entry.get("enabled").and_then(toml::Value::as_bool) != Some(false);
        let parts = rest.split(':').collect::<Vec<_>>();
        if trusted && parts.len() >= 4 {
            let event = parts[parts.len() - 3].to_string();
            if !events.contains(&event) {
                events.push(event);
            }
        }
    }
    events
}

impl Cli for Codex {
    fn protects_memory_guard_process(
        &self,
        child: &crate::memory_guard::targets::Identity,
    ) -> bool {
        child.exe == "codex-code-mode-host"
    }

    fn memory_guard_min_version(&self) -> Option<(u32, u32, u32)> {
        Some((0, 170, 0))
    }

    fn classify_memory_guard_child(
        &self,
        edge: &crate::harness::cli::GuardProcessEdge<'_>,
    ) -> crate::harness::cli::GuardBranch {
        use crate::harness::cli::{
            classify_proven_command, classify_sandbox_exec, guard_service_command, guard_version,
            GuardBoundary, GuardBranch::*, GuardParent,
        };
        if edge.child.exe == "codex-code-mode-host" {
            return ProtectedService;
        }
        if !guard_version(edge.version, (0, 170, 0)) || edge.root.exe != "codex" {
            return Unknown;
        }
        // 程序樹形狀：原執行檔換成 codex-linux-sandbox 入口，經套件
        // 的 bwrap，才在子 PID 命名空間執行同一映像。bwrap 的 comm 不可靠。
        // arg0-linux 的暫存入口曾出現短名 codex-linux-san，仍須同映像及沙箱旗標。
        match edge.parent_role {
            GuardParent::Root => {
                if edge.child.image == edge.root.image
                    && edge.argv.is_some_and(|argv| {
                        matches!(
                            argv.arg0_name(),
                            Some(b"codex-linux-sandbox" | b"codex-linux-san")
                        ) && argv.has_flag(b"--sandbox-policy-cwd")
                    })
                {
                    Sandbox {
                        stage: 1,
                        boundary: GuardBoundary::Same,
                    }
                } else {
                    Unknown
                }
            }
            GuardParent::Sandbox(1) => {
                if edge.child.exe == "bwrap"
                    && edge
                        .child
                        .exe_path
                        .as_deref()
                        .is_some_and(|path| path.ends_with("/codex-resources/bwrap"))
                {
                    Sandbox {
                        stage: 2,
                        boundary: GuardBoundary::PreparePid,
                    }
                } else {
                    Unknown
                }
            }
            GuardParent::Sandbox(2) if edge.child.image == edge.root.image => Sandbox {
                stage: 3,
                boundary: GuardBoundary::EnterPid,
            },
            GuardParent::Sandbox(3) => {
                let Some(body) = edge.argv.and_then(|argv| argv.bash_command(edge.child)) else {
                    // 單一簡單命令執行時，bash 可能已原地 exec，仍是輔助程序的直屬工作。
                    return classify_sandbox_exec(edge);
                };
                if guard_service_command(body) {
                    return ProtectedService;
                }
                let marker = b"__CODEX_SNAPSHOT_OVERRIDE_";
                if body
                    .get(..body.len().min(3072))
                    .unwrap_or_default()
                    .windows(marker.len() + 1)
                    .position(|part| {
                        part.starts_with(marker) && part[marker.len()].is_ascii_alphabetic()
                    })
                    .is_some_and(|offset| {
                        let suffix = &body[offset + marker.len()..];
                        suffix
                            .iter()
                            .position(|byte| !byte.is_ascii_alphanumeric() && *byte != b'_')
                            .is_some_and(|end| suffix[end] == b'=')
                    })
                {
                    CommandExecutor
                } else {
                    Unknown
                }
            }
            GuardParent::Sandbox(_) => Unknown,
            role => classify_proven_command(role, edge.child, edge.launch),
        }
    }

    fn directory_args(&self, args: Vec<String>, directory: &Path) -> Vec<String> {
        let mut kept = Vec::new();
        let mut index = 0;
        while index < args.len() {
            match args[index].as_str() {
                "--cd" | "-C" => index += 2,
                arg if arg.starts_with("--cd=") || (arg.starts_with("-C") && arg.len() > 2) => {
                    index += 1
                }
                _ => {
                    kept.push(args[index].clone());
                    index += 1;
                }
            }
        }
        // 全域選項放在 resume 子命令之前，避免恢復時重新套用舊的工作目錄。
        kept.splice(
            0..0,
            ["--cd".to_string(), directory.to_string_lossy().into_owned()],
        );
        kept
    }

    fn id(&self) -> &'static str {
        "codex"
    }

    fn name(&self) -> &'static str {
        "Codex"
    }

    fn home_env(&self) -> Option<&'static str> {
        Some("CODEX_HOME")
    }

    fn windows_install_dirs(&self, dirs: &crate::agents::WindowsDirs<'_>) -> Vec<String> {
        // https://chatgpt.com/codex/install.ps1
        let mut out: Vec<String> =
            crate::agents::windows_dir(dirs.local_app_data, r"Programs\OpenAI\Codex\bin")
                .into_iter()
                .collect();
        let codex_root = dirs
            .codex_dir
            .map(Path::to_path_buf)
            .or_else(|| crate::agents::windows_dir(dirs.home, ".codex").map(PathBuf::from));
        if let Some(root) = codex_root {
            out.extend(standalone_release_dirs(&root));
        }
        out
    }

    // npm 的套件（裡面是編譯好的程式，Node.js 16 以上就能裝）。
    fn installs(&self) -> &'static [Install] {
        &[Install::Npm {
            package: "@openai/codex",
            node: 16,
        }]
    }

    fn release(&self) -> Option<Source> {
        Some(Source {
            registry: Registry::Npm("@openai/codex"),
            notes: Notes::Github {
                repo: "openai/codex",
                prefix: "rust-v",
            },
        })
    }

    // 終端標題是「主題 | 目錄」；沒有主題時是這些。
    fn titles(&self) -> &'static [&'static str] {
        &["codex", "codex cli"]
    }

    fn leader_handoff_start_flags(&self) -> &'static [&'static str] {
        &[
            "--approve-for-me",
            "--sandbox",
            "--ask-for-approval",
            "-m",
            "-c",
        ]
    }
    fn check_leader_handoff_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()> {
        // 開始會話可由使用者逐次選擇完整權限，不能存為配置的預設值。
        self.check_profile(effort, mode.filter(|mode| *mode != "full-access"))
    }
    fn reserved_arg(&self, flag: &str) -> Option<&'static str> {
        match flag {
            "resume" | "fork" | "exec" | "e" | "review" | "app-server" | "exec-server"
            | "remote-control" => Some("是 Codex 的子命令，由 Tap-Code 决定怎么启动，不能放在这里"),
            "--remote" | "--cloud" => Some("Tap-Code 管理本机 CLI 会话，不能改为远程或云端会话"),
            _ => None,
        }
    }

    // 只有 `resume <id>` 時能在啟動前知道對話 ID（`resume --last` 照它最近的那一段）；其餘等它開檔後從程序讀出。
    fn bind(
        &self,
        args: Vec<String>,
        native: &Native,
        cwd: &Path,
    ) -> (Vec<String>, Option<String>) {
        let id = self
            .explicit_conversation(&args)
            .or_else(|| rollout::last_thread(&native.codex_dir, &args, &cwd.to_string_lossy()));
        (args, id)
    }

    fn explicit_conversation(&self, args: &[String]) -> Option<String> {
        rollout::resume_id(args)
    }

    // 選項要放在 resume 子命令前面（分叉出來的會話原本是 fork 子命令）。
    fn resume_args(&self, args: &[String], conversation: Option<&str>, last: &Last) -> Vec<String> {
        let at = args
            .iter()
            .position(|arg| arg == "resume" || arg == "fork")
            .unwrap_or(args.len());
        let mut out = kept_args(&args[..at], &VALUED, |flag, value| {
            (matches!(flag, "--model" | "-m") && last.model.is_some())
                || (matches!(flag, "-c" | "--config")
                    && last.effort.is_some()
                    && value.is_some_and(|value| value.starts_with("model_reasoning_effort")))
        });
        if let Some(model) = &last.model {
            out.extend(["-m".to_string(), model.clone()]);
        }
        if let Some(effort) = &last.effort {
            out.extend([
                "-c".to_string(),
                format!("model_reasoning_effort=\"{effort}\""),
            ]);
        }
        if let Some(id) = conversation {
            out.extend(["resume".to_string(), id.to_string()]);
        }
        out
    }

    fn check_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()> {
        if effort.is_some_and(|effort| {
            !effort
                .chars()
                .all(|character| character.is_ascii_lowercase())
                || effort.len() > 16
        }) {
            bail!("未识别的思考强度");
        }
        if mode.is_some_and(|mode| !MODES.contains(&mode)) {
            bail!("未识别的审批模式");
        }
        Ok(())
    }

    fn profile_defaults(&self, profile: &Profile, args: &[String]) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        if let Some(model) = profile
            .model
            .as_deref()
            .filter(|_| !given(args, &["--model", "-m"]))
        {
            out.extend(["-m".into(), model.into()]);
        }
        if let Some(effort) = profile.effort.as_deref().filter(|_| {
            !args.iter().any(|arg| {
                arg.trim_start_matches("--config=")
                    .starts_with("model_reasoning_effort")
            })
        }) {
            out.extend(["-c".into(), format!("model_reasoning_effort=\"{effort}\"")]);
        }
        let sandboxed = given(
            args,
            &[
                "--sandbox",
                "-s",
                "--ask-for-approval",
                "-a",
                "--full-auto",
                "--approve-for-me",
                "--dangerously-bypass-approvals-and-sandbox",
            ],
        );
        match profile.mode.as_deref().filter(|_| !sandboxed) {
            Some("read-only") => out.extend(
                ["--sandbox", "read-only", "--ask-for-approval", "on-request"].map(String::from),
            ),
            Some("auto") => out.extend(
                [
                    "--sandbox",
                    "workspace-write",
                    "--ask-for-approval",
                    "on-request",
                ]
                .map(String::from),
            ),
            // Approve for me：0.166 起有這個參數（自動審查 + workspace-write）。
            Some("auto-review") => out.push("--approve-for-me".into()),
            _ => {}
        }
        out
    }

    // 不收重複的選項（給兩次就不啟動）：請求裡已經有的，這裡那一組（選項連同後面的值）就不帶。
    fn preset(&self, args: &[String], defaults: &[String]) -> Vec<String> {
        without_given(defaults, args)
    }

    fn supports_no_tui(&self) -> bool {
        true
    }

    fn apply_no_tui(&self, args: &mut Vec<String>, _env: &mut Vec<(String, String)>) {
        if given(args, &["--no-alt-screen"]) {
            return;
        }
        // 非互動子命令（exec / review）不進入全螢幕 TUI，不另外補旗標。
        if args.iter().any(|arg| {
            matches!(
                arg.as_str(),
                "exec" | "e" | "review" | "app-server" | "exec-server" | "remote-control"
            )
        }) {
            return;
        }
        args.insert(0, "--no-alt-screen".into());
    }

    fn supports_task_tools(&self) -> bool {
        true
    }

    // 0.177 起預設不提供 update_plan：以全域的 `-c` 打開（放最前面，子命令也吃得到）。配置的參數裡已經寫了
    // 這一項時照配置的。
    fn apply_task_tools(&self, args: &mut Vec<String>, _env: &mut Vec<(String, String)>) {
        if args.iter().any(|arg| arg.contains(UPDATE_PLAN)) {
            return;
        }
        args.splice(0..0, ["-c".to_string(), format!("{UPDATE_PLAN}=true")]);
    }

    fn ui_cards(&self) -> Option<UiCards> {
        Some(UiCards {
            // 原始碼從這一版起核對過這一項的寫法。
            since: HOOKS_SINCE,
            note: Some("项目配置或启动参数已设置 developer_instructions 的会话不会加入卡片说明"),
            files: vec![(CARDS_FILE, ui_cards::GUIDE.into())],
        })
    }

    fn ui_cards_taken(
        &self,
        native: &Native,
        cwd: Option<&Path>,
        args: &[String],
    ) -> Option<String> {
        // 遠端的 Codex 讀不到這台機器上的說明檔。
        if given(args, &["--remote", "--cloud"]) {
            return Some("连接远程 Codex 时不会加入卡片说明".into());
        }
        let taken = args
            .iter()
            .take_while(|arg| arg.as_str() != "--")
            .any(|arg| arg.contains(DEVELOPER_INSTRUCTIONS));
        if taken {
            return Some(CARDS_TAKEN.into());
        }
        config_files(native, cwd).iter().find_map(|file| {
            match sets_key(file, DEVELOPER_INSTRUCTIONS) {
                Ok(false) => None,
                Ok(true) => Some(CARDS_TAKEN.into()),
                Err(_) => {
                    Some("无法读取 Codex 配置，不能确认是否已设置 developer_instructions".into())
                }
            }
        })
    }

    // 常駐一段加上說明檔的位置，模型用到時自己讀檔（唯讀沙箱也讀得到，不必批准）。放最前面，子命令也吃得到。
    fn apply_ui_cards(&self, args: &mut Vec<String>, folder: &Path) {
        let step = format!("first read {}", folder.join(CARDS_FILE).display());
        let text = toml_string(&ui_cards::when(&step));
        args.splice(
            0..0,
            ["-c".to_string(), format!("{DEVELOPER_INSTRUCTIONS}={text}")],
        );
    }

    fn configure_terminal(
        &self,
        args: &mut Vec<String>,
        env: &mut Vec<(String, String)>,
        no_tui: bool,
        _cwd: &Path,
        version: Option<&str>,
    ) {
        if no_tui {
            self.apply_no_tui(args, env);
        }
        let supports_no_daemon = version.is_some_and(|ver| {
            crate::agents::releases::compare(ver, NO_DAEMON_SINCE) != Ordering::Less
        });
        if !supports_no_daemon || given(args, &["--no-daemon", "--remote", "--cloud"]) {
            return;
        }
        if args.iter().any(|arg| {
            matches!(
                arg.as_str(),
                "exec"
                    | "e"
                    | "review"
                    | "app-server"
                    | "exec-server"
                    | "remote-control"
                    | "mcp"
                    | "login"
                    | "logout"
            )
        }) {
            return;
        }
        args.insert(0, "--no-daemon".into());
    }

    fn hooks(&self) -> &'static [Hook] {
        HOOKS
    }

    /// 網頁上的審批卡與提問卡（見 approvals.rs）：經 `-c hooks.…` 只對這個會話掛上，不改設定檔。命令裡不放
    /// 會話 ID（hook 照環境變數 TAP_CODE_SESSION）：Codex 照命令記著你信任過，每個會話一樣就只要在終端信任
    /// 一次。PermissionRequest 等你在網頁上決定（上限設得很長）；PreToolUse 只看提問（request_user_input），
    /// 記下題目就回，Codex 照常在終端問。恢復時沿用的參數裡有上次掛的：拿掉，照現在的重掛（放在最前面，
    /// 子命令之前）。
    fn attach_hooks(
        &self,
        server: Option<&crate::cmdline::Server>,
        _session: &str,
        args: Vec<String>,
        hooks: &[&str],
    ) -> (Vec<String>, bool) {
        let mut args = without_hooks(args);
        let Some(command) = server.and_then(hook_command) else {
            return (args, false);
        };
        let mut extra: Vec<String> = Vec::new();
        if hooks.contains(&"approvals") {
            extra.push("-c".into());
            extra.push(format!(
                "hooks.PermissionRequest=[{{hooks=[{{type=\"command\",{command},timeout=86400}}]}}]"
            ));
        }
        if hooks.contains(&"questions") {
            extra.push("-c".into());
            extra.push(format!(
                "hooks.PreToolUse=[{{matcher=\"request_user_input\",hooks=[{{type=\"command\",{command},timeout=30}}]}}]"
            ));
        }
        // Windows：會話開始時交來紀錄的路徑（綁定對話，見 rollout.rs 的 `bound`）。Unix 照舊看程序開著的檔案。
        if hooks.contains(&"binding") {
            extra.push("-c".into());
            extra.push(format!(
                "hooks.SessionStart=[{{hooks=[{{type=\"command\",{command},timeout=30}}]}}]"
            ));
        }
        let attached = !extra.is_empty();
        args.splice(0..0, extra);
        (args, attached)
    }

    fn trusted_hooks(&self, native: &Native) -> Option<Vec<String>> {
        Some(
            std::fs::read_to_string(native.codex_dir.join("config.toml"))
                .ok()
                .map(|text| trusted(&text))
                .unwrap_or_default(),
        )
    }

    /// PermissionRequest 只收 behavior 與 message：帶 interrupt、updatedInput、updatedPermissions 它就當成
    /// 失敗（照它的設定拒絕），也沒有「本会话都允许」。拒絕時寫了理由，Codex 收到這段說明接著做。
    fn decision(&self, verdict: Verdict) -> Option<Value> {
        let reason = verdict
            .reason
            .map(str::trim)
            .filter(|reason| !reason.is_empty());
        match verdict.decision {
            Decision::Allow | Decision::AllowSession | Decision::Answer => {
                Some(json!({ "behavior": "allow" }))
            }
            Decision::Deny => Some(json!({
                "behavior": "deny",
                "message": match reason {
                    Some(reason) => format!(
                        "用户在 Tap-Code 里拒绝了这次操作，并说明该怎么做：{}",
                        crate::transcript::keep_head(reason, REASON_CHARS)
                    ),
                    None => "用户在 Tap-Code 里拒绝了这次操作".to_string(),
                },
            })),
            Decision::Terminal => None,
        }
    }

    fn drives_question(&self, input: &Value) -> bool {
        input["tool_name"] == "request_user_input"
    }

    fn resolves_permission_wait(&self, state: &str, kind: Option<&str>) -> bool {
        state == "blocked" && kind == Some("permission")
    }

    // 這一輪開始時的審查者（紀錄裡那一輪的 turn_context）是自動審查時，交給它決定。會話中途在 /permissions
    // 換了的，照請求所在的那一輪記的。
    fn reviews_itself(&self, input: &Value) -> bool {
        let (Some(path), Some(turn)) =
            (input["transcript_path"].as_str(), input["turn_id"].as_str())
        else {
            return false;
        };
        super::rollout::reviewer_of(Path::new(path), turn).as_deref() == Some("auto_review")
    }

    fn startup_prompt(&self, output: &[u8], rows: usize, cols: usize) -> Option<Prompt> {
        super::startup::prompt(output, rows, cols)
    }

    fn detects_screen_reconnecting(&self) -> bool {
        true
    }

    fn screen_reconnecting_from_lines(
        &self,
        lines: &[String],
    ) -> Option<crate::harness::CliReconnecting> {
        super::startup::reconnecting_from_lines(lines)
    }

    // 信任這個資料夾的「Trust and continue」是第 1 項，「Hooks need review」的「Trust all and continue」是第 2 項。
    fn startup_cursor(
        &self,
        prompt: Prompt,
        output: &[u8],
        rows: usize,
        cols: usize,
    ) -> Option<Ordering> {
        let target = match prompt {
            Prompt::Trust => 1,
            Prompt::Hooks => 2,
            Prompt::Choice => return None,
        };
        super::startup::selected(output, rows, cols).map(|at| at.cmp(&target))
    }

    // 照 CODEX_HOME。
    fn files(&self, native: &Native) -> Vec<ConfigFile> {
        let dir = &native.codex_dir;
        vec![
            ConfigFile {
                id: "config",
                label: "config.toml",
                path: dir.join("config.toml"),
                format: Format::Toml,
                note: "Codex 的设置：模型、供应者、审批与沙箱…，所有项目都用".into(),
            },
            ConfigFile {
                id: "agents",
                label: "AGENTS.md",
                path: dir.join("AGENTS.md"),
                format: Format::Markdown,
                note: "全局说明：每个项目的对话一开始都会读到".into(),
            },
            ConfigFile {
                id: "rules",
                label: "rules/default.rules",
                path: dir.join("rules/default.rules"),
                format: Format::Text,
                note:
                    "批准过的命令：在 Codex 里选「不再询问」的记在这里（prefix_rule），所有项目都用"
                        .into(),
            },
        ]
    }

    fn edit_file(
        &self,
        file: &str,
        content: &str,
        edit: &serde_json::Value,
        profiles: &[crate::agents::Profile],
    ) -> anyhow::Result<String> {
        if file != "config" {
            anyhow::bail!("此设置文件不支持表单编辑");
        }
        super::providers::check_profiles(edit, profiles)?;
        super::providers::edit(content, edit)
    }

    // AGENTS.md 與 .codex/config.toml。
    fn project_files(&self, dir: &Path) -> Vec<ConfigFile> {
        vec![
            ConfigFile {
                id: "agents",
                label: "AGENTS.md",
                path: dir.join("AGENTS.md"),
                format: Format::Markdown,
                note: "项目说明：这个项目的对话一开始都会读到".into(),
            },
            ConfigFile {
                id: "config",
                label: ".codex/config.toml",
                path: dir.join(".codex/config.toml"),
                format: Format::Toml,
                note: "这个项目的 Codex 设置：项目被信任时才生效".into(),
            },
        ]
    }

    fn current(&self, native: &Native) -> Option<Current> {
        Some(super::current::read(
            &native.codex_dir,
            native.home.as_deref(),
            current::inherited(std::env::vars(), &["OPENAI_", "CODEX_"]),
        ))
    }

    fn commands(
        &self,
        native: &Native,
        project: &Path,
        found: &mut Vec<Command>,
        budget: &mut usize,
    ) {
        commands::prompts(&native.codex_dir.join("prompts"), found, budget);
        super::skill_commands::collect(
            &native.codex_dir,
            native.home.as_deref(),
            project,
            found,
            budget,
        );
    }

    // 本機零聯網模型目錄（config.toml 的 model_catalog_json、models_cache.json 與預設模型）。
    fn cached_models(&self, native: &Native) -> Vec<Model> {
        super::models::cached_models(&native.codex_dir)
    }

    // config.toml 的模型、推理強度與速度。
    fn context_window_flag(&self) -> Option<(&'static str, &'static str)> {
        Some(("-c", "model_context_window="))
    }
    fn model_defaults(&self, native: &Native) -> Value {
        let fallback = rollout::defaults(&native.codex_dir, &[]).unwrap_or_default();
        let mut value = json!({
            "model": fallback.model,
            "modelName": fallback.model_name,
            "effort": fallback.effort,
            "speed": fallback.speed,
        });
        if let Some(window) = super::models::default_window(&native.codex_dir) {
            value["contextWindow"] = json!(window);
        }
        value
    }

    fn auth_args(&self) -> &'static [&'static str] {
        &["login", "status"]
    }

    // 照配置的參數選的供應者（自訂的供應者用金鑰，不必登入）。
    fn auth(
        &self,
        native: &Native,
        stdout: &str,
        stderr: &str,
        args: Option<&[String]>,
    ) -> Option<Auth> {
        let provider = args.and_then(|args| rollout::provider(&native.codex_dir, args));
        Some(super::auth::read(
            &format!("{stdout}\n{stderr}"),
            provider.as_deref(),
        ))
    }

    fn probe_target(
        &self,
        native: &Native,
        args: &[String],
        env: &dyn Fn(&str) -> Option<String>,
    ) -> Target {
        let codex_dir = &native.codex_dir;
        super::probe::target(
            &std::fs::read_to_string(codex_dir.join("config.toml")).unwrap_or_default(),
            rollout::provider(codex_dir, args).as_deref(),
            env,
        )
    }

    fn configured_model(&self, native: &Native, args: &[String]) -> Option<String> {
        rollout::defaults(&native.codex_dir, args).and_then(|status| status.model)
    }
}

fn valid_standalone_release_name(raw: &str) -> Option<String> {
    let name = raw.trim();
    if name.is_empty()
        || name == "."
        || name.contains("..")
        || name.contains(['/', '\\'])
        || name.chars().any(char::is_control)
    {
        return None;
    }
    Some(name.to_owned())
}

/// 掃描 `<codex_root>/packages/standalone/releases/*` 的實體目錄：優先排入 `auto-update-version` 與
/// `selection-history` 首行記錄的作用中版本，其餘依語意化版本由新到舊，同時涵蓋 `bin\codex.exe` 與根目錄 `codex.exe` 兩種版面。
fn standalone_release_dirs(codex_root: &Path) -> Vec<String> {
    let standalone = codex_root.join("packages").join("standalone");
    let releases_dir = standalone.join("releases");
    if !releases_dir.is_dir() {
        return Vec::new();
    }
    let mut ordered_names = Vec::new();
    let mut seen = HashSet::new();
    let mut push_name = |name: String| {
        if seen.insert(name.to_ascii_lowercase()) {
            ordered_names.push(name);
        }
    };

    if let Some(active) = std::fs::read_to_string(standalone.join("auto-update-version"))
        .ok()
        .and_then(|s| valid_standalone_release_name(&s))
        .filter(|name| releases_dir.join(name).is_dir())
    {
        push_name(active);
    }
    if let Some(selected) = std::fs::read_to_string(standalone.join("selection-history"))
        .ok()
        .and_then(|s| s.lines().next().and_then(valid_standalone_release_name))
        .filter(|name| releases_dir.join(name).is_dir())
    {
        push_name(selected);
    }

    let mut discovered: Vec<String> = std::fs::read_dir(&releases_dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            if !entry.path().is_dir() {
                return None;
            }
            let raw = entry.file_name().into_string().ok()?;
            if raw.starts_with('.') {
                return None;
            }
            valid_standalone_release_name(&raw)
        })
        .collect();
    discovered.sort_by(|a, b| crate::agents::cmp_semver_desc(a, b));
    for name in discovered {
        push_name(name);
    }

    let mut out = Vec::new();
    for name in ordered_names {
        let release_dir = releases_dir.join(&name);
        let bin_dir = release_dir.join("bin");
        if bin_dir.is_dir() {
            out.push(bin_dir.to_string_lossy().into_owned());
        }
        if release_dir.is_dir() {
            out.push(release_dir.to_string_lossy().into_owned());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    #[test]
    fn ui_cards_add_one_developer_instruction_with_the_guide_path() {
        let folder = Path::new("/data/带 \"引号\"/codex");
        let user = strings(&["-c", "model=\"x\"", "resume", "id-1"]);
        let mut args = user.clone();
        Codex.apply_ui_cards(&mut args, folder);
        // 放在子命令之前，其餘逐字不變。
        assert_eq!(args[0], "-c");
        assert_eq!(args[2..], user);
        // `-c` 的值是 TOML：解回來的內容要跟原本的一字不差。
        let parsed: toml::Table = args[1].parse().unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(
            parsed[DEVELOPER_INSTRUCTIONS].as_str().unwrap(),
            ui_cards::when("first read /data/带 \"引号\"/codex/ui-cards.md")
        );
        let cards = Codex.ui_cards().unwrap();
        assert_eq!(cards.files, [("ui-cards.md", ui_cards::GUIDE.to_string())]);
    }

    #[test]
    fn ui_cards_step_aside_when_the_user_already_has_instructions() {
        const SET: &str = "developer_instructions = \"秘密内容\"\n";
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("codex");
        let cwd = root.path().join("app/sub");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(cwd.join(".codex")).unwrap();
        std::fs::create_dir_all(root.path().join("app/.codex")).unwrap();
        let native = Native::new(root.path().join("claude"), home.clone());
        let taken = |args: &[&str]| Codex.ui_cards_taken(&native, Some(&cwd), &strings(args));
        let write = |path: &str, text: &str| std::fs::write(root.path().join(path), text).unwrap();
        let clear = |path: &str| std::fs::remove_file(root.path().join(path)).unwrap();

        // 沒有設定檔、設了別的、只寫在註解或別的表格裡：可以加。
        assert_eq!(taken(&["resume", "id-1"]), None);
        write(
            "codex/config.toml",
            "# developer_instructions = \"x\"\nmodel = \"m\"\n[notes]\ndeveloper_instructions = \"x\"\n",
        );
        assert_eq!(taken(&[]), None);

        // 使用者設定、配置檔（兩種寫法）、專案與上層的設定，任何一處有就算有。
        for (path, text) in [
            ("codex/config.toml", SET.to_string()),
            ("codex/config.toml", format!("[profiles.mine]\n{SET}")),
            ("codex/mine.config.toml", SET.to_string()),
            ("app/.codex/config.toml", SET.to_string()),
            ("app/sub/.codex/config.toml", SET.to_string()),
            // 格式有誤而讀不出是哪一層時也不加。
            ("codex/broken.config.toml", format!("[[[\n{SET}")),
        ] {
            write(path, &text);
            let problem = taken(&[]).unwrap_or_else(|| panic!("{path} 沒有認出來"));
            assert_eq!(problem, CARDS_TAKEN);
            assert!(!problem.contains("秘密内容"));
            clear(path);
        }
        assert_eq!(taken(&[]), None);
        // 設定頁還不知道在哪個專案：只看使用者的設定。
        write("app/.codex/config.toml", SET);
        assert_eq!(Codex.ui_cards_taken(&native, None, &[]), None);
        clear("app/.codex/config.toml");

        // 參數的每一種寫法；`--` 之後是提示詞，不算。
        for args in [
            &["-c", "developer_instructions=\"x\""][..],
            &["-cdeveloper_instructions=x"],
            &["--config", "developer_instructions = 'x'"],
            &["--config=\"developer_instructions\"=x"],
        ] {
            assert_eq!(taken(args).as_deref(), Some(CARDS_TAKEN), "{args:?}");
        }
        assert_eq!(taken(&["--", "developer_instructions 是什么"]), None);
        assert!(taken(&["--remote", "ws://x"]).unwrap().contains("远程"));

        // 讀不到的設定檔（這裡是資料夾）：不能確認就不加，並說明原因。
        std::fs::create_dir(home.join("config.toml")).unwrap();
        assert!(taken(&[]).unwrap().starts_with("无法读取 Codex 配置"));
    }

    #[test]
    fn directory_changes_override_an_old_working_root_before_resume() {
        let args = [
            "--cd=/old",
            "-C",
            "/old2",
            "-C/old3",
            "-m",
            "example",
            "resume",
            "conversation",
        ]
        .map(String::from)
        .to_vec();
        assert_eq!(
            Codex.directory_args(args, Path::new("/new/nodeseek")),
            [
                "--cd",
                "/new/nodeseek",
                "-m",
                "example",
                "resume",
                "conversation"
            ]
            .map(String::from)
        );
        let defaults = ["-C/old", "--search"].map(String::from);
        let selected = ["--cd", "/new/nodeseek", "resume", "conversation"].map(String::from);
        assert_eq!(Codex.preset(&selected, &defaults), ["--search"]);
    }

    #[test]
    fn trust_records_are_read_from_its_config() {
        // Codex 0.166.0 按「Trust all and continue」之後寫進 config.toml 的（實際錄下來的）。
        let config = r#"
model = "gpt-5.5"

[hooks.state]

[hooks.state."/<session-flags>/config.toml:pre_tool_use:0:0"]
trusted_hash = "sha256:32295c57d4b48d26071ec52a7e0a304ce19ef2c619da3ca63f0eef32fff5757b"

[hooks.state."/<session-flags>/config.toml:permission_request:0:0"]
trusted_hash = "sha256:3c0c357e08ef0cc58f2cec038c00a6dc7b6a5485e774f8e6819c4c1a3924023f"

[hooks.state."/root/.codex/config.toml:stop:0:0"]
trusted_hash = "sha256:00"
"#;
        let mut events = trusted(config);
        events.sort();
        assert_eq!(events, ["permission_request", "pre_tool_use"]);
        // 使用者在 config.toml 裡停用了、或沒有雜湊的不算；讀不懂的設定當成都沒有。
        let disabled = r#"
[hooks.state."/<session-flags>/config.toml:permission_request:0:0"]
trusted_hash = "sha256:aa"
enabled = false
[hooks.state."/<session-flags>/config.toml:pre_tool_use:0:0"]
enabled = true
"#;
        assert!(trusted(disabled).is_empty());
        assert!(trusted("[broken").is_empty());
        assert!(trusted("model = \"x\"").is_empty());
        assert_eq!(HOOKS[0].trust_key, Some("permission_request"));
        assert_eq!(HOOKS[1].trust_key, Some("pre_tool_use"));
    }

    /// Windows 上同一個來源寫成 `C:\<session-flags>\config.toml`；TOML 的鍵可能是字面字串或跳脫過的。
    #[test]
    fn trust_records_written_on_windows_are_read_too() {
        let config = r#"
[hooks.state]
[hooks.state.'C:\<session-flags>\config.toml:permission_request:0:0']
trusted_hash = "sha256:aa"
[hooks.state."C:\\<session-flags>\\config.toml:session_start:0:0"]
trusted_hash = "sha256:bb"
[hooks.state.'C:\<session-flags>\config.toml:pre_tool_use:0:0']
trusted_hash = "sha256:cc"
enabled = false
[hooks.state.'C:\Users\me\.codex\config.toml:stop:0:0']
trusted_hash = "sha256:dd"
[hooks.state.'C:\work\<session-flags>\config.toml:pre_compact:0:0']
trusted_hash = "sha256:ee"
"#;
        let mut events = trusted(config);
        events.sort();
        assert_eq!(events, ["permission_request", "session_start"]);
    }

    #[test]
    fn the_folder_trust_cursor_points_at_trust_and_continue() {
        let screen: &[u8] = include_bytes!("testdata/trust-folder.bin");
        let down: &[u8] = include_bytes!("testdata/trust-folder-down.bin");
        assert_eq!(
            Codex.startup_cursor(Prompt::Trust, screen, 28, 100),
            Some(Ordering::Equal)
        );
        // 游標在「Quit」（第 2 項）：要按「↑」。
        assert_eq!(
            Codex.startup_cursor(Prompt::Trust, &[screen, down].concat(), 28, 100),
            Some(Ordering::Greater)
        );
        assert_eq!(Codex.startup_cursor(Prompt::Choice, screen, 28, 100), None);
    }

    #[test]
    fn interactive_codex_runs_in_process_on_daemon_capable_versions() {
        let mut env = Vec::new();
        // 0.157.0 起注入 --no-daemon，且排在 resume 子命令前面。
        let mut args = vec!["resume".into(), "conv-1".into()];
        Codex.configure_terminal(&mut args, &mut env, true, Path::new("."), Some("0.177.4"));
        assert_eq!(
            args,
            vec!["--no-daemon", "--no-alt-screen", "resume", "conv-1"]
        );
        // 重複呼叫不重複注入。
        Codex.configure_terminal(&mut args, &mut env, true, Path::new("."), Some("0.177.4"));
        assert_eq!(
            args,
            vec!["--no-daemon", "--no-alt-screen", "resume", "conv-1"]
        );

        // 低於 0.157.0 或未知版本不注入 --no-daemon，避免舊版拒絕未知旗標。
        for old in [None, Some("0.156.9"), Some("0.150.0")] {
            let mut legacy = vec!["resume".into(), "conv-1".into()];
            Codex.configure_terminal(&mut legacy, &mut env, false, Path::new("."), old);
            assert_eq!(legacy, vec!["resume", "conv-1"]);
        }

        // 剛好 0.157.0 起生效；非互動子命令與顯式 --remote / --cloud 不注入。
        let mut boundary = Vec::new();
        Codex.configure_terminal(
            &mut boundary,
            &mut env,
            false,
            Path::new("."),
            Some("0.157.0"),
        );
        assert_eq!(boundary, vec!["--no-daemon"]);

        for untouched in [
            vec!["exec", "hi"],
            vec!["review"],
            vec!["--remote", "ws://127.0.0.1:9000"],
            vec!["--cloud"],
        ] {
            let mut custom: Vec<String> = untouched.iter().map(|s| (*s).into()).collect();
            Codex.configure_terminal(
                &mut custom,
                &mut env,
                false,
                Path::new("."),
                Some("0.177.4"),
            );
            assert_eq!(custom, untouched);
        }

        for blocked in [
            "exec",
            "e",
            "app-server",
            "exec-server",
            "remote-control",
            "--remote",
            "--cloud",
        ] {
            assert!(Codex.reserved_arg(blocked).is_some(), "{blocked}");
        }
    }

    #[test]
    fn windows_install_dirs_prioritize_active_standalone_release_and_sort_semver() {
        let temp = tempfile::tempdir().unwrap();
        let codex_root = temp.path().join(".codex");
        let standalone = codex_root.join("packages").join("standalone");
        let releases = standalone.join("releases");

        // 建立不同版面與版本的發佈資料夾（含預覽版與舊版無 bin 子目錄版面）。
        std::fs::create_dir_all(releases.join("0.175.0/bin")).unwrap();
        std::fs::create_dir_all(releases.join("0.177.0-alpha.2/bin")).unwrap();
        std::fs::create_dir_all(releases.join("0.177.0-beta.1/bin")).unwrap();
        std::fs::create_dir_all(releases.join("0.177.0")).unwrap();
        std::fs::create_dir_all(releases.join("0.176.2/bin")).unwrap();

        std::fs::write(standalone.join("auto-update-version"), " 0.176.2 \r\n").unwrap();
        std::fs::write(standalone.join("selection-history"), "0.175.0\n0.177.0\n").unwrap();

        let dirs = crate::agents::WindowsDirs {
            local_app_data: Some(r"C:\Users\Demo\AppData\Local"),
            codex_dir: Some(&codex_root),
            ..Default::default()
        };
        let found = Codex.windows_install_dirs(&dirs);
        assert_eq!(
            found,
            vec![
                r"C:\Users\Demo\AppData\Local\Programs\OpenAI\Codex\bin".to_string(),
                releases.join("0.176.2/bin").to_string_lossy().into_owned(),
                releases.join("0.176.2").to_string_lossy().into_owned(),
                releases.join("0.175.0/bin").to_string_lossy().into_owned(),
                releases.join("0.175.0").to_string_lossy().into_owned(),
                releases.join("0.177.0").to_string_lossy().into_owned(),
                releases
                    .join("0.177.0-beta.1/bin")
                    .to_string_lossy()
                    .into_owned(),
                releases
                    .join("0.177.0-beta.1")
                    .to_string_lossy()
                    .into_owned(),
                releases
                    .join("0.177.0-alpha.2/bin")
                    .to_string_lossy()
                    .into_owned(),
                releases
                    .join("0.177.0-alpha.2")
                    .to_string_lossy()
                    .into_owned(),
            ]
        );

        // 拒絕路徑穿越或非法版本名稱。
        for invalid in [
            "",
            "  ",
            ".",
            "..",
            "../0.177.0",
            r"sub\0.177.0",
            "sub/0.177.0",
        ] {
            assert_eq!(valid_standalone_release_name(invalid), None, "{invalid:?}");
        }
    }

    #[test]
    fn windows_system_config_is_where_codex_reads_it() {
        let config = |root: Option<&str>| windows_system_config(root.map(std::ffi::OsStr::new));
        let expected = |root: &str| Path::new(root).join("OpenAI/Codex/config.toml");
        for unset in [None, Some(""), Some(r"C:\ProgramData")] {
            assert_eq!(config(unset), expected(r"C:\ProgramData"));
        }
        assert_eq!(config(Some(r"D:\Data")), expected(r"D:\Data"));
    }
}
