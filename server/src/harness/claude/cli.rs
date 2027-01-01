//! Claude Code 的啟動與設定（見 [`crate::harness::cli::Cli`]）：`--session-id` 對上對話、`--settings` 只對
//! 這個會話掛上 statusLine 與審批的 hook、settings.json 與 CLAUDE.md、`.claude/commands` 與技能、`/model`
//! 的別名清單。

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
    cmdline::{Server, Shell},
    commands::{self, Command},
    harness::{
        cli::{given, kept_args, Cli, Verdict},
        ui_cards::{self, UiCards},
    },
    models::Model,
    native::Native,
    sessions::reconnect::Last,
    startup::Prompt,
    transcript::Status,
};
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::{cmp::Ordering, path::Path};

pub struct Claude;

/// 一個 hook 的命令（`<執行檔> --data-dir <資料目錄> <子命令> <會話>`）。Unix 經 sh（路徑加單引號）。Windows 用官方的
/// exec 形式：`command` 是執行檔、`args` 是一個一個的參數，Claude Code 直接開 `tap-code-server.exe`、不經 Git Bash
/// 或 PowerShell，路徑寫正斜線；沒有殼層，路徑裡有空白、引號也不必跳脫。
fn hook_handler(server: &Server, sub: &str, session: &str) -> Option<Value> {
    if !cfg!(windows) {
        let base = server.base(Shell::Posix)?;
        return Some(json!({"type": "command", "command": format!("{base} {sub} {session}")}));
    }
    Some(json!({
        "type": "command",
        "command": server.program_text(Shell::Posix)?,
        "args": ["--data-dir", server.data_text(Shell::Posix)?, sub, session],
    }))
}

/// statusLine 的命令。statusLine 沒有 exec 形式：Windows 上 Claude Code 有 Git Bash 就用它跑，沒有就用 PowerShell，
/// 所以寫成兩種都照一樣的參數跑的一行（`cmdline::bash_or_powershell`）；路徑放不進去（使用者名稱有空白之類）時
/// 改用 8.3 短名稱，還是不行就是 `None`（不掛 statusLine，hook 照掛）。
fn statusline_command(server: &Server, session: &str) -> Option<String> {
    if !cfg!(windows) {
        return Some(format!(
            "{} statusline {session}",
            server.base(Shell::Posix)?
        ));
    }
    let line = |server: &Server| {
        crate::cmdline::bash_or_powershell(
            &server.program_text(Shell::Posix)?,
            &[
                "--data-dir",
                &server.data_text(Shell::Posix)?,
                "statusline",
                session,
            ],
        )
    };
    line(server).or_else(|| line(&server.shortened()?))
}

/// hook 的 exec 形式（`args`：直接開執行檔、不經殼層），2.1.139 起。
const EXEC_FORM_SINCE: &str = "2.1.139";
/// 提問前的說明要它在顯示回覆時交來原文（MessageDisplay，2.1.152 起）。
const MESSAGE_DISPLAY_SINCE: &str = "2.1.152";
/// 這一版起 `--plugin-dir` 一次只收一個路徑；更舊的會把後面的參數一起當成路徑。
const PLUGIN_DIR_SINCE: &str = "2.1.76";
/// `--effort` 收的值（不支援的等級 CLI 自己退到比它低的那一級）。
pub const EFFORTS: [&str; 6] = ["low", "medium", "high", "xhigh", "max", "ultracode"];
/// 開始時可以帶的審批模式（`manual` 是明確帶 `default`，每次先問你）。
const MODES: [&str; 5] = ["manual", "acceptEdits", "plan", "auto", "dontAsk"];
/// 這些旗標後面跟著一個值（Claude Code 的 -c 是 --continue，不帶值）。
const VALUED: [&str; 8] = [
    "--autocompact",
    "--session-id",
    "--resume",
    "-r",
    "--settings",
    "--model",
    "--permission-mode",
    "--effort",
];

const HOOKS: &[Hook] = &[
    Hook {
        id: "approvals",
        event: "PermissionRequest",
        title: "审批卡与提问卡",
        purpose: "Claude Code 请求权限或提问时，在对话页上显示审批卡与提问卡，可以直接允许、拒绝或回答。",
        without: "关闭后只能在终端里批准与回答。",
        // Windows 用 exec 形式（`args`），2.1.139 起才有：更舊的版本不認 `args`、照殼層只跑執行檔本身，結束碼 2
        // 會被當成拒絕。
        since: if cfg!(windows) {
            Some(EXEC_FORM_SINCE)
        } else {
            None
        },
        trust_key: None,
    },
    Hook {
        id: "display",
        event: "MessageDisplay",
        title: "提问前的说明",
        purpose: "Claude Code 显示回复时交来原文，提问卡上方完整显示提问前的说明。",
        without: "关闭后改从终端读取，读不到时只能到终端查看。",
        since: Some(MESSAGE_DISPLAY_SINCE),
        trust_key: None,
    },
    Hook {
        id: "statusline",
        event: "statusLine",
        title: "额度",
        purpose: "读取 Claude Code 交给状态栏命令的 5 小时与每周额度，显示在状态栏与用量中；原本的状态栏照常显示。",
        without: "关闭后不显示 Claude Code 的额度。",
        since: None,
        trust_key: None,
    },
];

/// 查新版本的頻道：照 settings.json 的 autoUpdatesChannel（stable、rc），沒設是 latest。
fn channel(dir: &Path) -> String {
    let channel = std::fs::read_to_string(dir.join("settings.json"))
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|settings| settings["autoUpdatesChannel"].as_str().map(str::to_string));
    match channel.as_deref() {
        Some("stable") => "stable".into(),
        Some("rc") => "next".into(),
        _ => "latest".into(),
    }
}

impl Cli for Claude {
    fn memory_guard_min_version(&self) -> Option<(u32, u32, u32)> {
        Some((2, 1, 321))
    }

    fn classify_memory_guard_child(
        &self,
        edge: &crate::harness::cli::GuardProcessEdge<'_>,
    ) -> crate::harness::cli::GuardBranch {
        use crate::harness::cli::{
            classify_proven_command, guard_service_command, guard_version, GuardBranch::*,
            GuardParent,
        };
        if !guard_version(edge.version, (2, 1, 321)) {
            return Unknown;
        }
        if edge.parent_role != GuardParent::Root {
            return classify_proven_command(edge.parent_role, edge.child, edge.launch);
        }
        // 程序樹形狀：claude.exe → bash -c，開頭載入本 CLI 的
        // shell-snapshots/snapshot-bash-…，再用 eval 執行，之後還有 pwd -P；實測 bash 未被
        // 單一命令取代。一般 bash -c 不足以區分 MCP。
        if !matches!(edge.root.exe.as_str(), "claude" | "claude.exe") {
            return Unknown;
        }
        let Some(body) = edge.argv.and_then(|argv| argv.bash_command(edge.child)) else {
            return Unknown;
        };
        if guard_service_command(body) {
            return ProtectedService;
        }
        let Some(source) = body.strip_prefix(b"source ") else {
            return Unknown;
        };
        let path = source
            .split(|byte| byte.is_ascii_whitespace())
            .next()
            .unwrap_or_default();
        let path = match path.first() {
            Some(b'\'' | b'"') if path.len() > 2 && path.last() == path.first() => {
                &path[1..path.len() - 1]
            }
            _ => path,
        };
        let marker = b"/.claude/shell-snapshots/snapshot-bash-";
        let snapshot = path
            .windows(marker.len())
            .position(|part| part == marker)
            .and_then(|offset| path[offset + marker.len()..].strip_suffix(b".sh"));
        if path.starts_with(b"/")
            && snapshot.is_some_and(|id| {
                !id.is_empty()
                    && id
                        .iter()
                        .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
            })
            && source[path.len()..]
                .windows(b"&& eval ".len())
                .any(|part| part == b"&& eval ")
        {
            CommandExecutor
        } else {
            Unknown
        }
    }

    fn id(&self) -> &'static str {
        "claude"
    }

    fn name(&self) -> &'static str {
        "Claude Code"
    }

    fn home_env(&self) -> Option<&'static str> {
        Some("CLAUDE_CONFIG_DIR")
    }

    // 官方的安裝程式（不需要 Node.js，裝在 ~/.local/bin 與 ~/.local/share/claude/versions）或 npm（要 Node.js 22 以上，npm 上讀得到時照它寫的）。
    fn windows_install_dirs(&self, dirs: &crate::agents::WindowsDirs<'_>) -> Vec<String> {
        // https://code.claude.com/docs/en/setup
        let mut out: Vec<String> = crate::agents::windows_dir(dirs.home, r".local\bin")
            .into_iter()
            .collect();
        if let Some(home) = dirs.home.filter(|h| !h.is_empty()) {
            let versions_dir = Path::new(home)
                .join(".local")
                .join("share")
                .join("claude")
                .join("versions");
            if versions_dir.is_dir() {
                let mut subdirs: Vec<(String, std::path::PathBuf)> =
                    std::fs::read_dir(&versions_dir)
                        .into_iter()
                        .flatten()
                        .flatten()
                        .filter_map(|entry| {
                            let path = entry.path();
                            if !path.is_dir() {
                                return None;
                            }
                            let name = entry.file_name().into_string().ok()?;
                            (!name.starts_with('.')).then_some((name, path))
                        })
                        .collect();
                subdirs.sort_by(|a, b| crate::agents::cmp_semver_desc(&a.0, &b.0));
                out.extend(
                    subdirs
                        .into_iter()
                        .map(|(_, path)| path.to_string_lossy().into_owned()),
                );
                out.push(versions_dir.to_string_lossy().into_owned());
            }
        }
        out
    }
    fn windows_installs(&self) -> &'static [Install] {
        &[
            Install::PowerShell {
                url: "https://claude.ai/install.ps1",
            },
            Install::Npm {
                package: "@anthropic-ai/claude-code",
                node: 22,
            },
        ]
    }
    fn installs(&self) -> &'static [Install] {
        &[
            Install::Script {
                url: "https://claude.ai/install.sh",
            },
            Install::Npm {
                package: "@anthropic-ai/claude-code",
                node: 22,
            },
        ]
    }

    fn release(&self) -> Option<Source> {
        Some(Source {
            registry: Registry::Npm("@anthropic-ai/claude-code"),
            notes: Notes::Changelog {
                raw: "https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md",
                page: "https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md",
            },
        })
    }

    fn release_channel(&self, native: &Native) -> Option<String> {
        Some(channel(&native.claude_dir))
    }

    fn titles(&self) -> &'static [&'static str] {
        &["claude code", "claude"]
    }

    fn leader_handoff_start_flags(&self) -> &'static [&'static str] {
        &[
            "--permission-mode",
            "--model",
            "--effort",
            "--fast-mode",
            "--autocompact",
        ]
    }
    fn reserved_arg(&self, flag: &str) -> Option<&'static str> {
        match flag {
            "--session-id" | "--resume" | "-r" | "--continue" | "-c" | "--fork-session" => {
                Some("由 Tap-Code 用来对上与恢复对话，不能放在这里")
            }
            "--settings" => Some("Tap-Code 用它挂上 statusLine 与网页上的审批，不能放在这里"),
            "--print" | "-p" => Some("会让 Claude Code 不进交互画面，不能放在这里"),
            "--bg" | "--background" | "--desktop" | "--cloud" => {
                Some("会让 Claude Code 脱离当前终端或改为云端会话，不能放在这里")
            }
            "--bare" => Some("会跳过 Tap-Code 挂载的审批与状态设置，不能放在这里"),
            "--effort" => Some("思考强度请用「新会话的思考强度」"),
            _ => None,
        }
    }

    // 對話 ID 在啟動時就確定（`--session-id`），之後逐字稿才能準確對應這個會話。
    fn bind(
        &self,
        args: Vec<String>,
        _native: &Native,
        _cwd: &Path,
    ) -> (Vec<String>, Option<String>) {
        super::launch::bind_launch(args)
    }

    fn explicit_conversation(&self, args: &[String]) -> Option<String> {
        match super::launch::launch_binding(args) {
            super::launch::LaunchBinding::Given(id) => Some(id),
            _ => None,
        }
    }

    fn resume_args(&self, args: &[String], conversation: Option<&str>, last: &Last) -> Vec<String> {
        let effort = last
            .effort
            .as_deref()
            .filter(|effort| EFFORTS.contains(effort));
        let kept = kept_args(args, &VALUED, |flag, value| {
            matches!(
                flag,
                "--session-id" | "--resume" | "-r" | "--continue" | "-c" | "--fork-session"
            ) || (flag == "--settings"
                && value.is_some_and(|value| value.contains("\"statusLine\"")))
                || (flag == "--model" && last.model.is_some())
                || (flag == "--permission-mode" && last.mode.is_some())
                || (flag == "--effort" && effort.is_some())
        });
        // 「全部不问」要原本就用 --dangerously-skip-permissions 啟動才帶（不然啟動時還要再確認一次）。
        let dangerous = kept
            .iter()
            .any(|arg| arg == "--dangerously-skip-permissions");
        let mode = last
            .mode
            .as_deref()
            .filter(|mode| *mode != "default" && (*mode != "bypassPermissions" || dangerous));
        let mut out = Vec::new();
        if let Some(id) = conversation {
            out.extend(["--resume".to_string(), id.to_string()]);
        }
        out.extend(kept);
        for (flag, value) in [
            ("--model", last.model.as_deref()),
            ("--permission-mode", mode),
            ("--effort", effort),
        ] {
            if let Some(value) = value {
                out.extend([flag.to_string(), value.to_string()]);
            }
        }
        out
    }

    // statusLine 交來的模型與強度比紀錄新。
    fn last(&self, status: Status, statusline: Option<&Value>) -> Last {
        let text = |value: &Value| {
            value
                .as_str()
                .map(str::trim)
                .filter(|text| !text.is_empty() && text.len() <= 120)
                .map(String::from)
        };
        Last {
            model: statusline
                .and_then(|line| text(&line["model"]["id"]))
                .or(status.model),
            mode: status.permission_mode,
            effort: statusline
                .and_then(|line| text(&line["effort"]["level"]))
                .or(status.effort),
            picked: false,
        }
    }

    fn check_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()> {
        if effort.is_some_and(|effort| !EFFORTS.contains(&effort)) {
            bail!("未识别的思考强度");
        }
        if mode.is_some_and(|mode| !MODES.contains(&mode)) {
            bail!("未识别的审批模式");
        }
        Ok(())
    }

    // 從子命令或提示詞開始時都不帶（同 `preset`）。
    fn profile_defaults(&self, profile: &Profile, args: &[String]) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        if args.first().is_some_and(|first| !first.starts_with('-')) {
            return out;
        }
        if let Some(model) = profile
            .model
            .as_deref()
            .filter(|_| !given(args, &["--model"]))
        {
            out.extend(["--model".into(), model.into()]);
        }
        if let Some(effort) = profile
            .effort
            .as_deref()
            .filter(|effort| EFFORTS.contains(effort) && !given(args, &["--effort"]))
        {
            out.extend(["--effort".into(), effort.into()]);
        }
        if let Some(mode) = profile.mode.as_deref().filter(|_| {
            !given(
                args,
                &["--permission-mode", "--dangerously-skip-permissions"],
            )
        }) {
            let mode = if mode == "manual" { "default" } else { mode };
            out.extend(["--permission-mode".into(), mode.into()]);
        }
        out
    }

    // 從子命令或提示詞開始時不加（`--add-dir` 這類會把後面的字當成它的值）；同一個選項給兩次時它用後面的。
    fn preset(&self, args: &[String], defaults: &[String]) -> Vec<String> {
        if args.first().is_some_and(|first| !first.starts_with('-')) {
            Vec::new()
        } else {
            defaults.to_vec()
        }
    }

    fn effort_setting(&self) -> bool {
        true
    }

    fn supports_no_tui(&self) -> bool {
        true
    }

    fn apply_no_tui(&self, args: &mut Vec<String>, env: &mut Vec<(String, String)>) {
        if given(args, &["--print", "-p"]) {
            return;
        }
        // 停用 Claude Code 的備用螢幕全螢幕渲染器，保留原生終端捲動紀錄；若使用者配置已指定同名變數則尊重原值。
        if !env
            .iter()
            .any(|(name, _)| name == "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN")
        {
            env.push(("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN".into(), "1".into()));
        }
        if !env.iter().any(|(name, _)| name == "CLAUDE_CODE_NO_FLICKER") {
            env.push(("CLAUDE_CODE_NO_FLICKER".into(), "0".into()));
        }
    }

    fn supports_task_tools(&self) -> bool {
        true
    }

    // 2.1.347 起 Claude 5 系列模型預設不提供 TaskCreate、TaskUpdate、TaskList（Sonnet 4.6 仍有）；
    // 這個環境變數把它們加回延後載入的工具清單。配置裡已指定同名變數時照配置的。
    fn apply_task_tools(&self, _args: &mut Vec<String>, env: &mut Vec<(String, String)>) {
        if !env
            .iter()
            .any(|(name, _)| name == "CLAUDE_CODE_ENABLE_TODO_TOOLS")
        {
            env.push(("CLAUDE_CODE_ENABLE_TODO_TOOLS".into(), "1".into()));
        }
    }

    // 只含一份技能的插件，只對這個會話生效。`--plugin-dir` 可以重複，跟使用者自己的並存。
    fn ui_cards(&self) -> Option<UiCards> {
        Some(UiCards {
            since: PLUGIN_DIR_SINCE,
            note: None,
            files: vec![
                (
                    ".claude-plugin/plugin.json",
                    "{\n  \"name\": \"tap-code\",\n  \"version\": \"1.0.0\",\n  \"description\": \"Tap-Code\"\n}\n"
                        .into(),
                ),
                ("skills/ui-cards/SKILL.md", ui_cards::skill()),
            ],
        })
    }

    // 放最前面：`--` 之後的會被當成提示詞。
    fn apply_ui_cards(&self, args: &mut Vec<String>, folder: &Path) {
        args.splice(
            0..0,
            [
                "--plugin-dir".to_string(),
                folder.to_string_lossy().into_owned(),
            ],
        );
    }

    fn configure_terminal(
        &self,
        args: &mut Vec<String>,
        env: &mut Vec<(String, String)>,
        no_tui: bool,
        _cwd: &Path,
        _version: Option<&str>,
    ) {
        if no_tui {
            self.apply_no_tui(args, env);
        }
        // Windows：若環境尚未指定 Git Bash，依會話 PATH 與常見安裝目錄自動注入，避免 Bash 工具與 hook 找不到 bash.exe。
        if cfg!(windows)
            && !env
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case("CLAUDE_CODE_GIT_BASH_PATH"))
            && std::env::var_os("CLAUDE_CODE_GIT_BASH_PATH").is_none()
        {
            if let Some(bash) = crate::cmdline::git_bash_for_env(env) {
                env.push((
                    "CLAUDE_CODE_GIT_BASH_PATH".into(),
                    bash.to_string_lossy().into_owned(),
                ));
            }
        }
    }

    fn hooks(&self) -> &'static [Hook] {
        HOOKS
    }

    // Windows：Bash 工具有 Git Bash 就用它（POSIX，路徑寫正斜線），沒有改用 PowerShell 工具。
    fn command_shell(&self) -> Shell {
        if cfg!(windows) && crate::cmdline::git_bash().is_none() {
            Shell::PowerShell
        } else {
            Shell::Posix
        }
    }

    /// `--settings`：`hooks` 裡有的才放（statusline、approvals、display）；一個都沒有、或使用者自己帶了
    /// --settings（避免覆蓋）時不加。命令的寫法見 `hook_handler`、`statusline_command`。
    fn attach_hooks(
        &self,
        server: Option<&Server>,
        session: &str,
        mut args: Vec<String>,
        hooks: &[&str],
    ) -> (Vec<String>, bool) {
        if hooks.is_empty()
            || args
                .iter()
                .any(|arg| arg == "--settings" || arg.starts_with("--settings="))
        {
            return (args, false);
        }
        let Some(server) = server else {
            return (args, false);
        };
        // Unix 照舊：路徑放不進單引號時一個都不掛。
        if !cfg!(windows) && server.base(Shell::Posix).is_none() {
            return (args, false);
        }
        let mut settings = json!({});
        if hooks.contains(&"statusline") {
            match statusline_command(server, session) {
                Some(command) => {
                    settings["statusLine"] =
                        json!({"type": "command", "command": command, "padding": 0})
                }
                None => crate::log_warn!(
                    "执行内核或数据目录的路径无法放进 statusLine 命令，这个会话不显示模型与上下文"
                ),
            }
        }
        let mut events = serde_json::Map::new();
        // 在手機上批准權限（使用者同意後）：CLI 要問你權限時交給後端，你在網頁上按了再交回
        // （見 approvals.rs）；終端裡的選單照樣出現。等很久也沒關係，所以上限設得很長。
        if let Some(mut permission) = hooks
            .contains(&"approvals")
            .then(|| hook_handler(server, "permission", session))
            .flatten()
        {
            permission["timeout"] = json!(86400);
            events.insert(
                "PermissionRequest".into(),
                json!([{ "matcher": "*", "hooks": [permission] }]),
            );
        }
        // 提問前的說明：回覆串流時一段一段交出原文（見 approvals.rs 的 `Shown`）。async：畫面不等它。
        if let Some(mut display) = hooks
            .contains(&"display")
            .then(|| hook_handler(server, "display", session))
            .flatten()
        {
            display["async"] = json!(true);
            display["timeout"] = json!(10);
            events.insert("MessageDisplay".into(), json!([{ "hooks": [display] }]));
        }
        if !events.is_empty() {
            settings["hooks"] = Value::Object(events);
        }
        args.push("--settings".into());
        args.push(settings.to_string());
        (args, true)
    }

    // 舊的保管程序沒記這一項：Claude Code 一定掛了 statusLine 與審批（加上記著的 MessageDisplay）。
    fn legacy_hooks(&self, shows: bool) -> Vec<String> {
        let mut hooks = vec!["statusline".to_string(), "approvals".to_string()];
        if shows {
            hooks.push("display".into());
        }
        hooks
    }

    /// 拒絕時寫了理由（`reason`，該怎麼做）：不停下這一輪，CLI 帶著這段話接著做；沒寫就停下來。
    /// 回答提問：允許，工具的輸入照原本的加上 `answers`。本会话都允许：照 CLI 建議的規則，destination
    /// 改成 session（不寫進設定檔）。
    fn decision(&self, verdict: Verdict) -> Option<Value> {
        let reason = verdict
            .reason
            .map(str::trim)
            .filter(|reason| !reason.is_empty());
        match verdict.decision {
            Decision::Allow => Some(json!({ "behavior": "allow" })),
            Decision::Answer => {
                let (input, answers) = verdict.answer?;
                let mut updated = input.as_object().cloned().unwrap_or_default();
                updated.insert("answers".into(), Value::Object(answers));
                Some(json!({ "behavior": "allow", "updatedInput": updated }))
            }
            Decision::AllowSession => {
                let updated: Vec<Value> = verdict
                    .suggestions
                    .iter()
                    .map(|suggestion| {
                        let mut suggestion = suggestion.clone();
                        if suggestion.get("destination").is_some() {
                            suggestion["destination"] = json!("session");
                        }
                        suggestion
                    })
                    .collect();
                Some(if updated.is_empty() {
                    json!({ "behavior": "allow" })
                } else {
                    json!({ "behavior": "allow", "updatedPermissions": updated })
                })
            }
            Decision::Deny => Some(match reason {
                Some(reason) => json!({
                    "behavior": "deny",
                    "message": format!(
                        "用户在 Tap-Code 里拒绝了这次操作，并说明该怎么做：{}",
                        crate::transcript::keep_head(reason, REASON_CHARS)
                    ),
                    "interrupt": false,
                }),
                None => json!({
                    "behavior": "deny",
                    "message": "用户在 Tap-Code 里拒绝了这次操作",
                    "interrupt": true,
                }),
            }),
            Decision::Terminal => None,
        }
    }

    fn startup_prompt(&self, output: &[u8], _rows: usize, _cols: usize) -> Option<Prompt> {
        super::startup::prompt(output)
    }

    // 信任畫面是「No, exit」在上、「Yes, I trust this folder」在下（2.1.308）。
    fn startup_cursor(
        &self,
        prompt: Prompt,
        output: &[u8],
        _rows: usize,
        _cols: usize,
    ) -> Option<Ordering> {
        match prompt {
            Prompt::Trust => super::startup::trust_selected(output).map(|trusted| {
                if trusted {
                    Ordering::Equal
                } else {
                    Ordering::Less
                }
            }),
            Prompt::Choice | Prompt::Hooks => None,
        }
    }

    // 照它的設定目錄（CLAUDE_CONFIG_DIR）。
    fn files(&self, native: &Native) -> Vec<ConfigFile> {
        let dir = &native.claude_dir;
        vec![
            ConfigFile {
                id: "settings",
                label: "settings.json",
                path: dir.join("settings.json"),
                format: Format::Json,
                note: "Claude Code 的设置：模型、环境变量、权限…，所有项目都用".into(),
            },
            ConfigFile {
                id: "memory",
                label: "CLAUDE.md",
                path: dir.join("CLAUDE.md"),
                format: Format::Markdown,
                note: "全局说明：每个项目的对话一开始都会读到".into(),
            },
        ]
    }

    // .claude/settings.json（跟專案一起提交）、.claude/settings.local.json（只給自己，選「不再询问」批准的
    // 記在這裡）、CLAUDE.md 與 CLAUDE.local.md。
    fn project_files(&self, dir: &Path) -> Vec<ConfigFile> {
        vec![
            ConfigFile {
                id: "local",
                label: ".claude/settings.local.json",
                path: dir.join(".claude/settings.local.json"),
                format: Format::Json,
                note:
                    "这个项目只给自己的设置：在这个项目选「不再询问」批准的操作记在这里，不提交 git"
                        .into(),
            },
            ConfigFile {
                id: "project",
                label: ".claude/settings.json",
                path: dir.join(".claude/settings.json"),
                format: Format::Json,
                note: "这个项目共享的设置：会提交到 git，项目里所有人都用".into(),
            },
            ConfigFile {
                id: "memory",
                label: "CLAUDE.md",
                path: dir.join("CLAUDE.md"),
                format: Format::Markdown,
                note: "项目说明：这个项目的对话一开始都会读到".into(),
            },
            ConfigFile {
                id: "memory-local",
                label: "CLAUDE.local.md",
                path: dir.join("CLAUDE.local.md"),
                format: Format::Markdown,
                note: "只给自己的项目说明，不提交 git".into(),
            },
        ]
    }

    fn current(&self, native: &Native) -> Option<Current> {
        Some(super::current::read(
            &native.claude_dir,
            native.home.as_deref(),
            current::inherited(std::env::vars(), &["ANTHROPIC_", "CLAUDE_"]),
        ))
    }

    // 專案的 .claude/commands、使用者的 commands，再來是兩邊的技能。
    fn commands(
        &self,
        native: &Native,
        project: &Path,
        found: &mut Vec<Command>,
        budget: &mut usize,
    ) {
        let local = project.join(".claude");
        commands::commands(&local.join("commands"), "project", found, budget);
        commands::commands(&native.claude_dir.join("commands"), "user", found, budget);
        commands::skills(&local.join("skills"), found, budget);
        commands::skills(&native.claude_dir.join("skills"), found, budget);
        super::plugin_commands::collect(&native.claude_dir, project, found, budget);
    }

    fn cached_models(&self, native: &Native) -> Vec<Model> {
        super::models::local_models(&native.claude_dir)
    }

    // settings.json 的模型與快速模式。
    fn context_window_flag(&self) -> Option<(&'static str, &'static str)> {
        Some(("--autocompact", ""))
    }
    fn model_defaults(&self, native: &Native) -> Value {
        let defaults = super::models::defaults(&native.claude_dir);
        let mut value = json!({ "model": defaults.model, "speed": defaults.speed });
        if let Some(window) = defaults.context_window {
            value["contextWindow"] = json!(window);
        }
        value
    }

    fn auth_args(&self) -> &'static [&'static str] {
        &["auth", "status", "--json"]
    }

    fn auth(
        &self,
        _native: &Native,
        stdout: &str,
        _stderr: &str,
        _args: Option<&[String]>,
    ) -> Option<Auth> {
        super::auth::read(stdout)
    }

    // settings.json 的 env 在啟動時寫進它自己的環境變數，蓋過配置與服務的（見 current.rs）。
    fn settings_env(&self, native: &Native) -> Vec<(String, String)> {
        super::current::read(&native.claude_dir, None, Vec::new())
            .env
            .into_iter()
            .map(|var| (var.name, var.value))
            .collect()
    }

    fn probe_target(
        &self,
        _native: &Native,
        _args: &[String],
        env: &dyn Fn(&str) -> Option<String>,
    ) -> Target {
        super::probe::target(env)
    }

    // 別名（opus、sonnet…）不在供應者的清單裡，只比完整名稱。
    fn listed_name(&self, model: &str) -> bool {
        model.starts_with("claude-")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ui_cards_add_one_more_plugin_folder() {
        let folder = Path::new("/data/agent-guides/ui-cards/claude");
        let ours = ["--plugin-dir", "/data/agent-guides/ui-cards/claude"];
        let user = [
            "--plugin-dir",
            "/home/me/plugin",
            "--resume",
            "id-1",
            "--",
            "问题",
        ];
        let mut args: Vec<String> = user.map(String::from).to_vec();
        Claude.apply_ui_cards(&mut args, folder);
        // 接在最前面，使用者自己的插件與其餘參數逐字不變。
        assert_eq!(args[..2], ours);
        assert_eq!(args[2..], user);
        let cards = Claude.ui_cards().unwrap();
        assert_eq!(cards.since, "2.1.76");
        let paths: Vec<_> = cards.files.iter().map(|(path, _)| *path).collect();
        assert_eq!(
            paths,
            [".claude-plugin/plugin.json", "skills/ui-cards/SKILL.md"]
        );
        let plugin: Value = serde_json::from_str(&cards.files[0].1).unwrap();
        assert_eq!(plugin["name"], "tap-code");
        assert!(cards.files[1].1.starts_with("---\nname: ui-cards\n"));
    }

    #[test]
    fn detaching_and_hook_skipping_flags_are_rejected_in_startup_args() {
        for blocked in ["--bg", "--background", "--desktop", "--cloud", "--bare"] {
            assert!(Claude.reserved_arg(blocked).is_some(), "{blocked}");
        }
    }

    #[test]
    fn windows_install_dirs_include_physical_versions_sorted_newest_first() {
        let temp = tempfile::tempdir().unwrap();
        let versions = temp.path().join(".local/share/claude/versions");
        for ver in ["2.1.139", "2.1.321", "2.1.200"] {
            std::fs::create_dir_all(versions.join(ver)).unwrap();
        }
        let dirs = crate::agents::WindowsDirs {
            home: temp.path().to_str(),
            ..Default::default()
        };
        assert_eq!(
            Claude.windows_install_dirs(&dirs),
            vec![
                versions.join("2.1.321").to_string_lossy().into_owned(),
                versions.join("2.1.200").to_string_lossy().into_owned(),
                versions.join("2.1.139").to_string_lossy().into_owned(),
                versions.to_string_lossy().into_owned(),
            ]
        );
    }
}
