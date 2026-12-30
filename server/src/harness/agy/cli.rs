//! Antigravity CLI 的啟動與設定；旗標依官方 `agy --help`，不修改原生設定檔。

use crate::{
    agents::{
        current::{self, Current, Item},
        defs::Update,
        files::{ConfigFile, Format},
        hooks::Hook,
        install::Install,
        probe::Target,
        Profile,
    },
    harness::{
        cli::{given, kept_args, Cli, Verdict},
        ui_cards::{self, UiCards},
    },
    models::Model,
    native::{session_uuid, Native},
    sessions::reconnect::Last,
    transcript::Status,
};
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

pub struct Antigravity;

/// 調整 Antigravity 自動壓縮閾值的官方環境變數（接受 token 數、K／M 簡寫或百分比）。
pub const AUTO_COMPACT_OVERRIDE_ENV: &str = "AGY_CLI_AUTO_COMPACT_OVERRIDE";

/// 這一版起，附加的資料夾不會被當成工作目錄（更舊的會排在使用者的專案前面，對話記到錯的專案）。
const EXTRA_DIR_SINCE: &str = "1.5.32";

pub(super) const MODES: [&str; 4] = ["manual", "accept-edits", "auto", "plan"];
const VALUED: [&str; 18] = [
    "--conversation",
    "--resume",
    "-r",
    "--model",
    "--effort",
    "--mode",
    "--settings",
    "--agent",
    "--add-dir",
    "--project",
    "--log-file",
    "--prompt-interactive",
    "-i",
    "--prompt",
    "--print",
    "-p",
    "--gemini_dir",
    "--app_data_dir",
];

/// 模型可新增自己的強度名稱；格式限制與 CLI 對值的驗證分開。
fn valid_effort(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 16
        && value
            .chars()
            .all(|character| character.is_ascii_lowercase())
}

use super::models::{cased_effort, is_display_label, label_effort};

/// 同一個模型、另一個強度的完整標籤：
/// - 先在已知清單（`known`）中尋找對應檔位；
/// - 若該家族已存在於 `known`（例如 Gemini 3.1 Pro 僅支援 High／Low），只允許清單中列出的檔位；
/// - 若該家族完全未出現在 `known`（尚未收錄的雲端新模型家族），直接合成對應強度的完整標籤。
fn label_with_effort(label: &str, effort: &str, known: &[String]) -> Option<String> {
    let (family, current) = label_effort(label)?;
    if current == effort {
        return Some(label.into());
    }
    let cased = cased_effort(effort)?;
    let wanted = format!("{family} ({cased})");
    if let Some(found) = known
        .iter()
        .find(|entry| entry.eq_ignore_ascii_case(&wanted))
    {
        return Some(found.clone());
    }
    let family_listed = known.iter().any(|entry| {
        label_effort(entry)
            .is_some_and(|(listed_family, _)| listed_family.eq_ignore_ascii_case(family))
    });
    (!family_listed).then_some(wanted)
}

/// 啟動參數裡最後一個 `--model` 的位置、是不是 `--model=值` 的寫法，與它的值。
fn model_at(args: &[String]) -> Option<(usize, bool, String)> {
    let end = args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len());
    let mut found = None;
    let mut index = 0;
    while index < end {
        let raw = &args[index];
        if let Some(value) = raw.strip_prefix("--model=") {
            found = Some((index, true, value.to_owned()));
        } else if raw == "--model" {
            found = args
                .get(index + 1)
                .map(|value| (index, false, value.clone()));
        }
        index += if VALUED.contains(&raw.as_str()) { 2 } else { 1 };
    }
    found
}

/// 顯示標籤（含強度括號，或無強度後綴的顯示名稱如 Orchestrator (Neon)／Gemini 3 Flash）再加 `--effort`：
/// agy 會拒絕這個 `--model`（舊的已存會話參數就是這樣）。
fn rejected_pair(args: &[String]) -> bool {
    model_at(args)
        .is_some_and(|(_, _, label)| label_effort(&label).is_some() || is_display_label(&label))
        && given(args, &["--effort"])
}

/// 讓 agy 收得下模型與強度：
/// - 標籤已含強度時拿掉 `--effort`，並依 `known`（或未收錄雲端家族合成）換成指定強度的完整標籤；
/// - 標籤是不帶強度後綴的顯示名稱（如 `Orchestrator (Neon)`、`Gemini 3 Flash`）時同樣拿掉 `--effort`；
/// - 小寫自訂模型代號（如 Gemini API 的模型 ID）則保留原本的 `--effort`。
fn labelled(args: Vec<String>, known: &[String]) -> Vec<String> {
    let Some((at, inline, label)) = model_at(&args) else {
        return args;
    };
    let has_effort_suffix = label_effort(&label).is_some();
    if !has_effort_suffix && !is_display_label(&label) {
        return args;
    }
    let end = args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len());
    let next = if has_effort_suffix {
        argument(&args, &["--effort"])
            .filter(|effort| valid_effort(effort))
            .and_then(|effort| label_with_effort(&label, effort, known))
            .unwrap_or_else(|| label.clone())
    } else {
        label.clone()
    };
    let mut out = Vec::with_capacity(args.len());
    let mut index = 0;
    while index < args.len() {
        let raw = &args[index];
        let takes = index < end && VALUED.contains(&raw.as_str());
        let step = if takes { 2 } else { 1 };
        if index < end && (raw == "--effort" || raw.starts_with("--effort=")) {
            index += step;
            continue;
        }
        if index == at {
            if inline {
                out.push(format!("--model={next}"));
            } else {
                out.extend(["--model".into(), next.clone()]);
            }
        } else {
            out.extend(args[index..(index + step).min(args.len())].iter().cloned());
        }
        index += step;
    }
    out
}

fn argument<'a>(args: &'a [String], flags: &[&str]) -> Option<&'a str> {
    let mut index = 0;
    let mut matched = None;
    while index < args.len() {
        let raw = &args[index];
        if raw == "--" {
            break;
        }
        let (flag, inline) = raw
            .split_once('=')
            .filter(|_| raw.starts_with("--"))
            .map_or((raw.as_str(), None), |(flag, value)| (flag, Some(value)));
        let takes = VALUED.contains(&flag) && inline.is_none();
        if flags.contains(&flag) {
            // 重複指定時不猜 CLI 的優先順序；等 statusLine 回報精確對話再綁定。
            if matched.is_some() {
                return None;
            }
            matched = inline.or_else(|| args.get(index + 1).map(String::as_str));
        }
        index += if takes { 2 } else { 1 };
    }
    matched
}

/// 傳回目前作用中帳號對應的 `antigravity-cli` 目錄（獨立設定檔帳號用 `<profile>/antigravity-cli`，預設帳號用 `native.agy_dir`）。
fn active_agy_dir(native: &Native) -> PathBuf {
    native
        .active_profile_dir("agy")
        .map(|profile| profile.join("antigravity-cli"))
        .unwrap_or_else(|| native.agy_dir.clone())
}

fn settings(native: &Native) -> Result<Value, String> {
    let path = active_agy_dir(native).join("settings.json");
    let text = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(json!({})),
        Err(error) => return Err(format!("无法读取 settings.json：{error}")),
    };
    let value: Value =
        serde_json::from_str(&text).map_err(|error| format!("settings.json 格式有误：{error}"))?;
    if !value.is_object() {
        return Err("settings.json 必须是 JSON 对象".into());
    }
    Ok(value)
}

fn text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value[key].as_str().filter(|text| !text.trim().is_empty())
}

/// 移除上一個 Tap-Code 會話的狀態命令，保留同一份啟動設定裡的供應者與其他設定。
fn without_statusline(args: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        let separate = arg == "--settings";
        let value = if separate {
            args.get(index + 1).map(String::as_str)
        } else {
            arg.strip_prefix("--settings=")
        };
        let mut parsed = value.and_then(|value| serde_json::from_str::<Value>(value).ok());
        let ours = parsed
            .as_ref()
            .and_then(|value| value["statusLine"]["command"].as_str())
            .is_some_and(|command| {
                command.contains(" statusline ") && command.ends_with(" --agent agy")
            });
        if ours {
            if let Some(Value::Object(fields)) = parsed.as_mut() {
                fields.remove("statusLine");
                if !fields.is_empty() {
                    out.extend([
                        "--settings".into(),
                        Value::Object(fields.clone()).to_string(),
                    ]);
                }
            }
            index += if separate { 2 } else { 1 };
        } else {
            out.push(arg.clone());
            index += 1;
        }
    }
    out
}

fn append_mode(out: &mut Vec<String>, mode: &str) {
    if mode == "manual" || mode.is_empty() {
        // 空模式是 CLI 的標準模式；使用等號保留空值，避免被後一個旗標當成值。
        out.push("--mode=".into());
    } else if MODES.contains(&mode) {
        out.extend(["--mode".into(), mode.into()]);
    }
}

impl Cli for Antigravity {
    fn memory_guard_min_version(&self) -> Option<(u32, u32, u32)> {
        Some((1, 5, 25))
    }

    fn classify_memory_guard_child(
        &self,
        edge: &crate::harness::cli::GuardProcessEdge<'_>,
    ) -> crate::harness::cli::GuardBranch {
        use crate::harness::cli::{
            classify_proven_command, classify_sandbox_exec, guard_service_command, guard_version,
            GuardBoundary, GuardBranch::*, GuardParent,
        };
        if !guard_version(edge.version, (1, 5, 25)) || edge.root.exe != "agy" {
            return Unknown;
        }
        // 預設沙箱以同一 agy 映像、不帶額外引數進入子 PID 命名空間，
        // 之後才開啟 bash -c 或由 bash 原地 exec 的單一命令。
        // 沙箱輔助程序的 comm 可能是 exe；主程序直接開的服務沒有這條啟動鏈，
        // 主機直接開啟 bash -c 的程序樹形狀未經實機確認，不可據此放行。
        const VERIFIED_HOST_SHELL: bool = false;
        match edge.parent_role {
            GuardParent::Root => {
                if edge.child.image == edge.root.image
                    && edge
                        .argv
                        .is_some_and(|argv| argv.arg0_name() == Some(b"agy") && argv.only_program())
                {
                    return Sandbox {
                        stage: 1,
                        boundary: GuardBoundary::EnterPid,
                    };
                }
                if !VERIFIED_HOST_SHELL || edge.child.namespaces != edge.root.namespaces {
                    return Unknown;
                }
                match edge.argv.and_then(|argv| argv.bash_command(edge.child)) {
                    Some(body) if guard_service_command(body) => ProtectedService,
                    Some(_) => CommandExecutor,
                    None => Unknown,
                }
            }
            GuardParent::Sandbox(1) => {
                match edge.argv.and_then(|argv| argv.bash_command(edge.child)) {
                    Some(body) if guard_service_command(body) => ProtectedService,
                    Some(_) => CommandExecutor,
                    None => classify_sandbox_exec(edge),
                }
            }
            GuardParent::Sandbox(_) => Unknown,
            role => classify_proven_command(role, edge.child, edge.launch),
        }
    }

    fn startup_prompt(
        &self,
        output: &[u8],
        rows: usize,
        cols: usize,
    ) -> Option<crate::startup::Prompt> {
        super::startup::prompt(output, rows, cols)
    }

    fn startup_cursor(
        &self,
        prompt: crate::startup::Prompt,
        output: &[u8],
        rows: usize,
        cols: usize,
    ) -> Option<std::cmp::Ordering> {
        match prompt {
            crate::startup::Prompt::Trust => super::startup::trust_cursor(output, rows, cols),
            crate::startup::Prompt::Choice | crate::startup::Prompt::Hooks => None,
        }
    }

    fn uses_screen_approvals(&self) -> bool {
        true
    }

    fn has_waiting_screen(&self, lines: &[String]) -> bool {
        super::prompt::has_waiting_panel_signal(lines)
    }

    fn screen_prompt_from_lines(
        &self,
        lines: &[String],
        cols: usize,
    ) -> Option<crate::approvals::ScreenPrompt> {
        super::prompt::card(lines, cols)
    }

    fn screen_prompt(
        &self,
        output: &[u8],
        rows: usize,
        cols: usize,
    ) -> Option<crate::approvals::ScreenPrompt> {
        let mut screen = crate::startup::Screen::new(rows, cols);
        screen.feed(output);
        self.screen_prompt_from_lines(&screen.lines(), screen.cols())
    }

    fn screen_key_bindings(&self) -> Option<crate::approvals::ScreenKeyBindings> {
        Some(super::prompt::KEY_BINDINGS)
    }

    fn screen_wait_region(
        &self,
        lines: &[String],
        _cols: usize,
    ) -> Option<crate::approvals::ScreenRegion> {
        super::prompt::wait_region(lines)
    }

    fn screen_raw_keys(&self) -> &'static [crate::approvals::ScreenRawKey] {
        super::prompt::RAW_KEYS
    }

    fn plan_screen_action(
        &self,
        prompt: &crate::approvals::ScreenPrompt,
        request: &crate::approvals::ScreenActionRequest<'_>,
    ) -> std::result::Result<crate::approvals::ScreenActionPlan, crate::approvals::AnswerError>
    {
        super::prompt::plan_action(prompt, request)
    }
    fn id(&self) -> &'static str {
        "agy"
    }

    fn auto_mode(
        &self,
        program: &Path,
        input: &crate::harness::cli::AutoModeInput<'_>,
    ) -> Result<crate::harness::cli::AutoMode> {
        super::auto_mode::check(program, input)
    }

    fn name(&self) -> &'static str {
        "Antigravity"
    }

    fn limit_label(&self, kind: &str) -> Option<&'static str> {
        match kind {
            "gemini-5h" => Some("Gemini 5 小时"),
            "gemini-weekly" => Some("Gemini 每周"),
            "3p-5h" => Some("Claude and GPT 5 小时"),
            "3p-weekly" => Some("Claude and GPT 每周"),
            _ => None,
        }
    }

    fn update(&self) -> Update {
        Update::Own(&["update"])
    }

    fn windows_install_dirs(&self, dirs: &crate::agents::WindowsDirs<'_>) -> Vec<String> {
        // https://antigravity.google/cli/install.ps1
        [
            r"agy\bin",
            r"Programs\Antigravity\bin",
            r"Programs\Antigravity",
        ]
        .into_iter()
        .filter_map(|rel| crate::agents::windows_dir(dirs.local_app_data, rel))
        .collect()
    }
    fn windows_installs(&self) -> &'static [Install] {
        &[Install::PowerShell {
            url: "https://antigravity.google/cli/install.ps1",
        }]
    }
    fn installs(&self) -> &'static [Install] {
        &[Install::Script {
            url: "https://antigravity.google/cli/install.sh",
        }]
    }

    fn titles(&self) -> &'static [&'static str] {
        &["antigravity", "antigravity cli", "agy"]
    }

    fn leader_handoff_start_flags(&self) -> &'static [&'static str] {
        &["--mode=", "--mode", "--model", "--effort"]
    }
    fn reserved_arg(&self, flag: &str) -> Option<&'static str> {
        match flag {
            "--conversation" | "--resume" | "-r" | "--continue" | "-c" => {
                Some("由 Tap-Code 用来对上与恢复对话，不能放在这里")
            }
            "--settings" => Some("由 Tap-Code 设置当前会话的状态报告，不能放在这里"),
            "-p"
            | "--print"
            | "--prompt"
            | "-i"
            | "--prompt-interactive"
            | "--input-format"
            | "--output-format"
            | "--json-schema"
            | "--print-timeout"
            | "--disable-slash-commands"
            | "--headless"
            | "--acp"
            | "acp" => Some("会改变交互输入与输出方式，不能放在这里"),
            "--remote-agent" => Some("Tap-Code 管理本机 CLI 会话，不能改为远程代理"),
            "remote-control" | "mic-serve" => {
                Some("是 Antigravity 的子命令，不能进入交互对话，不能放在这里")
            }
            "--help" | "-h" | "--version" | "-v" => Some("会让 CLI 显示说明后退出，不能放在这里"),
            _ => None,
        }
    }

    fn bind(
        &self,
        args: Vec<String>,
        _native: &Native,
        _cwd: &Path,
    ) -> (Vec<String>, Option<String>) {
        // 只認明確指定的 UUID；--continue 要等 CLI 自己開啟紀錄後才能確定對話。
        let id = self.explicit_conversation(&args);
        (args, id)
    }

    fn explicit_conversation(&self, args: &[String]) -> Option<String> {
        argument(args, &["--conversation", "--resume", "-r"]).and_then(session_uuid)
    }

    fn resume_args(&self, args: &[String], conversation: Option<&str>, last: &Last) -> Vec<String> {
        // 舊的啟動參數（含強度的標籤再加 --effort）整個被 agy 拒絕：狀態列回報的是共用設定檔的模型，不是這個會話
        // 要的，照原本要的模型重新開（拿掉 --effort）。頁面剛選的模型（`picked`）照選的。
        let trusted = last.picked || !rejected_pair(args);
        let model = last.model.as_ref().filter(|_| trusted);
        let effort = last
            .effort
            .as_deref()
            .filter(|value| trusted && valid_effort(value));
        let mode = last
            .mode
            .as_deref()
            .filter(|value| value.is_empty() || MODES.contains(value));
        let mut out = kept_args(args, &VALUED, |flag, _value| {
            matches!(
                flag,
                "--conversation"
                    | "--resume"
                    | "-r"
                    | "--continue"
                    | "-c"
                    | "--prompt-interactive"
                    | "-i"
                    | "--prompt"
                    | "--print"
                    | "-p"
                    | "--gemini_dir"
            ) || (flag == "--model" && model.is_some())
                // 頁面剛換了模型時原本的強度不再沿用（agy 的強度寫在標籤裡）；照狀態列重新連接時保留，自訂的模型
                // 名稱（不含強度）要靠它。含強度的標籤另由 `labelled` 拿掉 --effort。
                || (flag == "--effort" && (effort.is_some() || (last.picked && model.is_some())))
                || (flag == "--mode" && mode.is_some())
        });
        out = without_statusline(out);
        if let Some(id) = conversation.and_then(session_uuid) {
            out.extend(["--conversation".into(), id]);
        }
        if let Some(model) = model {
            out.extend(["--model".into(), model.clone()]);
        }
        if let Some(effort) = effort {
            out.extend(["--effort".into(), effort.into()]);
        }
        if let Some(mode) = mode {
            append_mode(&mut out, mode);
        }
        labelled(out, &super::models::known())
    }

    fn last(&self, status: Status, statusline: Option<&Value>) -> Last {
        let line = statusline.filter(|line| {
            line["product"] == "antigravity" && line["agent_state"] != "authenticating"
        });
        Last {
            // transcript 的 model 是後端代號，未確認可交給 --model。只用狀態列的名稱，
            // 否則保留原本啟動參數，避免恢復時把完整模型標籤換成代號。
            model: line.and_then(|line| {
                text(&line["model"], "display_name")
                    .or_else(|| text(&line["model"], "id"))
                    .map(str::to_owned)
            }),
            // 原生標準模式省略 cycle_mode；有目前會話的狀態時，省略即回到標準模式。
            mode: line
                .map(|line| text(line, "cycle_mode").unwrap_or("").to_owned())
                .or(status.permission_mode),
            effort: line
                .and_then(|line| line["effort"].as_str())
                .map(str::to_owned)
                .or_else(|| line.and_then(|line| text(&line["model"], "effort").map(str::to_owned)))
                .or(status.effort),
            picked: false,
        }
    }

    fn check_profile(&self, effort: Option<&str>, mode: Option<&str>) -> Result<()> {
        if effort.is_some_and(|value| !valid_effort(value)) {
            bail!("思考强度格式有误");
        }
        if mode.is_some_and(|value| !MODES.contains(&value)) {
            bail!("未识别的审批模式");
        }
        Ok(())
    }

    fn profile_defaults(&self, profile: &Profile, args: &[String]) -> Vec<String> {
        if args.first().is_some_and(|arg| !arg.starts_with('-')) {
            return Vec::new();
        }
        let mut out = Vec::new();
        // 明確在此配置提供 API key 時，僅用這次會話的設定選用 Gemini API。
        // statusLine 也使用 --settings，由掛接流程合併，原生 settings.json 不變。
        if profile
            .env
            .iter()
            .any(|entry| entry.name == "GEMINI_API_KEY" && !entry.value.trim().is_empty())
            && !given(args, &["--settings"])
        {
            out.extend([
                "--settings".into(),
                json!({"modelProvider": "gemini"}).to_string(),
            ]);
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
            .filter(|value| valid_effort(value) && !given(args, &["--effort"]))
        {
            out.extend(["--effort".into(), effort.into()]);
        }
        if let Some(mode) = profile
            .mode
            .as_deref()
            .filter(|_| !given(args, &["--mode", "--dangerously-skip-permissions"]))
        {
            append_mode(&mut out, mode);
        }
        out
    }

    fn preset(&self, args: &[String], defaults: &[String]) -> Vec<String> {
        if args.first().is_some_and(|arg| !arg.starts_with('-')) {
            Vec::new()
        } else {
            defaults.to_vec()
        }
    }

    fn supports_no_tui(&self) -> bool {
        true
    }

    fn configure_terminal(
        &self,
        args: &mut Vec<String>,
        _env: &mut Vec<(String, String)>,
        no_tui: bool,
        cwd: &Path,
        _version: Option<&str>,
    ) {
        // 子命令（acp、mcp、models…）或非互動列印模式不進入 TUI，不做處理。
        if args.first().is_some_and(|arg| !arg.starts_with('-'))
            || given(args, &["--print", "-p", "--prompt"])
        {
            return;
        }
        // 新會話、團隊成員、恢復與重新連接最後都經過這裡：含強度的標籤不再另帶 --effort（見 `labelled`）。
        *args = labelled(std::mem::take(args), &super::models::known());
        // 一般訊息由 Tap-Code 排隊；使用者要求現在送進終端的訊息不可再被 agy 排到回合結束。
        // agy 只採用最後一個 --settings，啟動時與供應者、statusLine 和顯示模式合併，不寫原生設定檔。
        let mut merged = json!({});
        let mut kept = Vec::with_capacity(args.len() + 2);
        let mut i = 0;
        while i < args.len() && args[i] != "--" {
            let arg = &args[i];
            let raw = if arg == "--settings" {
                i += 1;
                args.get(i).map(String::as_str)
            } else {
                arg.strip_prefix("--settings=")
            };
            if arg == "--settings" || arg.starts_with("--settings=") {
                let Some(raw) = raw else {
                    return;
                };
                let parsed = serde_json::from_str::<Value>(raw).ok().or_else(|| {
                    std::fs::read_to_string(cwd.join(raw))
                        .ok()
                        .and_then(|s| serde_json::from_str(&s).ok())
                });
                let Some(Value::Object(fields)) = parsed else {
                    return;
                };
                for (key, value) in fields {
                    merged[&key] = value;
                }
            } else {
                kept.push(arg.clone());
                if VALUED.contains(&arg.as_str()) && i + 1 < args.len() {
                    i += 1;
                    kept.push(args[i].clone());
                }
            }
            i += 1;
        }
        merged["queuedMessages"] = json!("send-immediately");
        if no_tui && merged.get("altScreenMode").is_none() {
            merged["altScreenMode"] = json!("never");
        }
        kept.extend(["--settings".into(), merged.to_string()]);
        kept.extend_from_slice(&args[i..]);
        *args = kept;
    }

    fn ui_cards(&self) -> Option<UiCards> {
        Some(UiCards {
            since: EXTRA_DIR_SINCE,
            note: Some("说明所在的文件夹会列入 Antigravity 对话的工作区"),
            files: vec![(".agents/skills/ui-cards/SKILL.md", ui_cards::skill())],
        })
    }

    // 附加資料夾裡的技能會自動載入清單。放在使用者自己的 `--add-dir` 之後、`--` 之前。
    fn apply_ui_cards(&self, args: &mut Vec<String>, folder: &Path) {
        let end = args
            .iter()
            .position(|arg| arg == "--")
            .unwrap_or(args.len());
        args.splice(
            end..end,
            [
                "--add-dir".to_string(),
                folder.to_string_lossy().into_owned(),
            ],
        );
    }

    fn hooks(&self) -> &'static [Hook] {
        super::statusline::HOOKS
    }

    fn attach_hooks(
        &self,
        server: Option<&crate::cmdline::Server>,
        session: &str,
        args: Vec<String>,
        hooks: &[&str],
    ) -> (Vec<String>, bool) {
        let command = server.and_then(|server| super::statusline::command(server, session));
        super::statusline::attach(command.as_deref(), args, hooks)
    }

    fn statusline_run(&self, data: &Path, session: &str) {
        super::statusline::run(data, session)
    }

    fn statusline_ready(&self, statusline: &Value) -> bool {
        statusline.is_object()
            && statusline["product"] == "antigravity"
            && statusline["agent_state"].as_str() != Some("authenticating")
    }

    fn decision(&self, _verdict: Verdict) -> Option<Value> {
        // 官方 hook 的審批契約不同；目前由 CLI 的原生終端處理。
        None
    }

    fn files(&self, native: &Native) -> Vec<ConfigFile> {
        let note = match native.active_profile_label("agy") {
            Some(label) => std::borrow::Cow::Owned(format!(
                "Antigravity CLI 的模型、权限与终端设置（当前账号：{label}）"
            )),
            None if native.active_profile_dir("agy").is_some() => {
                std::borrow::Cow::Borrowed("Antigravity CLI 的模型、权限与终端设置（独立配置目录）")
            }
            None => std::borrow::Cow::Borrowed("Antigravity CLI 的模型、权限与终端设置"),
        };
        vec![ConfigFile {
            id: "settings",
            label: "settings.json",
            path: active_agy_dir(native).join("settings.json"),
            format: Format::Json,
            note,
        }]
    }

    fn current(&self, native: &Native) -> Option<Current> {
        let path = active_agy_dir(native).join("settings.json");
        let mut items = Vec::new();
        if let Some(label) = native.active_profile_label("agy") {
            items.push(Item {
                id: "account",
                label: "当前账号",
                value: label,
                from: None,
            });
        }
        let mut current = Current {
            file: current::file_info(&path, native.home.as_deref()),
            items,
            env: Vec::new(),
            inherited: current::inherited(std::env::vars(), &["GEMINI_", "GOOGLE_"]),
            providers: Vec::new(),
            profiles: Vec::new(),
            error: None,
        };
        match settings(native) {
            Ok(value) => {
                for (key, label) in [
                    ("model", "模型"),
                    ("modelProvider", "模型供应者"),
                    ("agentMode", "审批模式"),
                    ("toolPermission", "工具权限"),
                    ("enableTerminalSandbox", "终端沙盒"),
                ] {
                    let shown = match &value[key] {
                        Value::String(value) if !value.is_empty() => Some(value.clone()),
                        Value::Bool(on) => Some(if *on { "已启用" } else { "已停用" }.into()),
                        _ => None,
                    };
                    if let Some(value) = shown {
                        current.items.push(Item {
                            id: key,
                            label,
                            value,
                            from: Some(key.into()),
                        });
                    }
                }
                let counts: Vec<String> = [("allow", "允许"), ("ask", "询问"), ("deny", "拒绝")]
                    .into_iter()
                    .filter_map(|(key, label)| {
                        let count = value["permissions"][key]
                            .as_array()
                            .map(|list| list.iter().filter(|item| item.is_string()).count())
                            .unwrap_or(0);
                        (count > 0).then(|| format!("{label} {count} 条"))
                    })
                    .collect();
                if !counts.is_empty() {
                    current.items.push(Item {
                        id: "permissions",
                        label: "权限规则",
                        value: counts.join(" · "),
                        from: Some("permissions".into()),
                    });
                }
            }
            Err(error) => current.error = Some(error),
        }
        Some(current)
    }

    fn cached_models(&self, native: &Native) -> Vec<Model> {
        super::models::local_models(&active_agy_dir(native))
    }

    fn remember_models(&self, models: &[Model]) {
        super::models::remember_known(models);
    }

    fn normalize_statusline(&self, value: &mut Value) {
        super::statusline::normalize_context_window(value);
    }

    fn context_window_env(&self) -> Option<&'static str> {
        Some(AUTO_COMPACT_OVERRIDE_ENV)
    }

    fn observed_model(&self, status: Option<&Status>, statusline: Option<&Value>) -> Option<Model> {
        // 認證階段（authenticating）狀態列尚未套用本會話 --model，會送出全域預設模型，一律忽略。
        let line = statusline.filter(|line| {
            line["agent_state"] != "authenticating"
                && line.get("product").is_none_or(|p| p == "antigravity")
        });
        let line_display = line
            .and_then(|l| l["model"]["display_name"].as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let line_id = line
            .and_then(|l| l["model"]["id"].as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let status_name = status
            .and_then(|s| s.model_name.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let status_id = status
            .and_then(|s| s.model.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let is_slug = |s: &str| !s.is_empty() && !is_display_label(s);
        let resolved_slug = line_id
            .filter(|s| is_slug(s))
            .or_else(|| status_id.filter(|s| is_slug(s)));

        // 只採用 CLI 實際回報過的顯示名稱，不再拿原始 slug 反查清單硬湊成未確認的命名寫法。
        let label = line_display
            .filter(|s| is_display_label(s))
            .or_else(|| line_id.filter(|s| is_display_label(s)))
            .or_else(|| status_name.filter(|s| is_display_label(s)))
            .or_else(|| status_id.filter(|s| is_display_label(s)))
            .map(str::to_owned)?;

        let mut variants = super::models::expand_family_variants(&label, resolved_slug);
        if variants.is_empty() {
            return None;
        }
        super::models::remember_known(&variants);
        let mut primary = variants.remove(0);
        let raw_line_window = line.and_then(|l| {
            l["context_window"]["raw_context_window_size"]
                .as_u64()
                .filter(|w| *w > 0)
        });
        primary.context_window = raw_line_window
            .or_else(|| status.and_then(|s| s.context_window))
            .or_else(|| line.and_then(|l| l["context_window"]["context_window_size"].as_u64()))
            .filter(|w| *w > 0)
            .or(primary.context_window)
            .or(Some(1_048_576));
        primary.observed_at = line
            .and_then(|l| l["at"].as_u64())
            .filter(|at| *at > 0)
            .or_else(|| Some(crate::storage::now()));
        Some(primary)
    }

    fn model_defaults(&self, native: &Native) -> Value {
        let value = settings(native).unwrap_or_else(|_| json!({}));
        json!({"model": text(&value, "model")})
    }

    fn probe_target(
        &self,
        _native: &Native,
        _args: &[String],
        _env: &dyn Fn(&str) -> Option<String>,
    ) -> Target {
        Target::Broken("请在终端中运行 agy 检查登录与连接，当前尚不支持自动检测".into())
    }

    fn configured_model(&self, native: &Native, args: &[String]) -> Option<String> {
        argument(args, &["--model"]).map(str::to_owned).or_else(|| {
            settings(native)
                .ok()
                .and_then(|value| text(&value, "model").map(str::to_owned))
        })
    }

    fn profile_accounts(&self) -> Option<&'static dyn crate::harness::cli::ProfileAccounts> {
        #[cfg(any(target_os = "linux", target_os = "macos", windows))]
        {
            Some(&super::profile::AgyProfiles)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
        {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "6d480cb8-4d97-486b-b7b9-6ee0a2494e82";

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).into()).collect()
    }

    #[test]
    fn ui_cards_add_a_folder_after_the_users_and_before_the_prompt() {
        let folder = Path::new("/data/agent-guides/ui-cards/agy");
        let ours = ["--add-dir", "/data/agent-guides/ui-cards/agy"];
        let mut plain = args(&["--add-dir", "/work/shared", "--settings", "{}"]);
        Antigravity.apply_ui_cards(&mut plain, folder);
        assert_eq!(
            plain,
            args(&[
                "--add-dir",
                "/work/shared",
                "--settings",
                "{}",
                ours[0],
                ours[1]
            ])
        );
        let mut prompt = args(&["--conversation", ID, "--", "--add-dir"]);
        Antigravity.apply_ui_cards(&mut prompt, folder);
        assert_eq!(
            prompt,
            args(&["--conversation", ID, ours[0], ours[1], "--", "--add-dir"])
        );
        let cards = Antigravity.ui_cards().unwrap();
        assert_eq!(cards.since, "1.5.32");
        assert_eq!(cards.files.len(), 1);
        assert_eq!(cards.files[0].0, ".agents/skills/ui-cards/SKILL.md");
    }

    fn native() -> (tempfile::TempDir, Native) {
        let root = tempfile::tempdir().unwrap();
        let native = Native::new(root.path().join(".claude"), root.path().join(".codex"))
            .with_agy_dir(root.path().join(".gemini/antigravity-cli"));
        (root, native)
    }

    #[test]
    fn binds_only_explicit_conversations_and_recognizes_resume_aliases() {
        let (_root, native) = native();
        for flag in ["--conversation", "--resume", "-r"] {
            let (_, bound) = Antigravity.bind(args(&[flag, ID]), &native, Path::new("/tmp"));
            assert_eq!(bound.as_deref(), Some(ID));
        }
        for supplied in [
            args(&["--continue"]),
            args(&["--conversation", "../another"]),
            args(&["--", "--conversation", ID]),
            args(&["--model", "--conversation", ID]),
            args(&[
                "--conversation",
                ID,
                "--resume",
                "213d0dba-bb4c-4102-bf9c-516146919933",
            ]),
        ] {
            assert!(Antigravity
                .bind(supplied, &native, Path::new("/tmp"))
                .1
                .is_none());
        }
    }

    #[test]
    fn resumes_exact_conversation_and_replaces_last_settings_without_replaying_prompts() {
        let resumed = Antigravity.resume_args(
            &args(&[
                "--resume",
                ID,
                "--model=old",
                "--effort",
                "low",
                "--mode=auto",
                "--add-dir",
                "/work/other",
                "--",
                "do this",
            ]),
            Some(ID),
            &Last {
                model: Some("selected".into()),
                effort: Some("high".into()),
                mode: Some("manual".into()),
                picked: false,
            },
        );
        assert_eq!(
            resumed,
            args(&[
                "--add-dir",
                "/work/other",
                "--conversation",
                ID,
                "--model",
                "selected",
                "--effort",
                "high",
                "--mode="
            ])
        );
        let resumed = Antigravity.resume_args(
            &args(&["--continue", "-i", "old prompt", "--model", "chosen"]),
            Some(ID),
            &Last::default(),
        );
        assert_eq!(resumed, args(&["--model", "chosen", "--conversation", ID]));
        for flag in ["--prompt", "--print", "-p"] {
            assert_eq!(
                Antigravity.resume_args(&args(&[flag, "old prompt"]), Some(ID), &Last::default()),
                args(&["--conversation", ID]),
            );
        }
    }

    #[test]
    fn recovery_removes_only_tap_code_statusline_and_preserves_other_session_settings() {
        let settings = json!({"modelProvider": "gemini", "notifications": true, "statusLine": {"command": format!("/tmp/tap-code-server --data-dir /tmp/test statusline {ID} --agent agy")}});
        let resumed = Antigravity.resume_args(
            &vec!["--settings".into(), settings.to_string()],
            Some(ID),
            &Last::default(),
        );
        let settings: Value = serde_json::from_str(&resumed[1]).unwrap();
        assert_eq!(
            settings,
            json!({"modelProvider":"gemini", "notifications":true})
        );
        let custom = args(&[
            "--settings",
            "{\"statusLine\":{\"command\":\"my-statusline\"}}",
        ]);
        assert_eq!(without_statusline(custom.clone()), custom);
        let file = args(&["--settings", "/tmp/my-settings.json"]);
        assert_eq!(without_statusline(file.clone()), file);
    }

    #[test]
    fn reconnect_uses_the_latest_session_status_including_return_to_standard_mode() {
        let status = Status {
            model: Some("previous".into()),
            permission_mode: Some("plan".into()),
            effort: Some("low".into()),
            ..Status::default()
        };
        let latest = json!({"product": "antigravity", "model": {"id": "Gemini 4 Neon (Medium)", "effort": "medium"}, "effort": "high"});
        let last = Antigravity.last(status, Some(&latest));
        assert_eq!(last.model.as_deref(), Some("Gemini 4 Neon (Medium)"));
        assert_eq!(last.mode.as_deref(), Some(""));
        assert_eq!(last.effort.as_deref(), Some("high"));
        assert!(Antigravity
            .resume_args(&[], Some(ID), &last)
            .contains(&"--mode=".into()));
    }

    #[test]
    fn transcript_model_slug_does_not_replace_the_original_launch_label() {
        let label = "Gemini 4 Neon (Medium)";
        let status = Status {
            model: Some("gemini-4-neon-medium".into()),
            ..Status::default()
        };
        let last = Antigravity.last(status, None);
        assert!(last.model.is_none());
        assert_eq!(
            Antigravity.resume_args(&args(&["--model", label]), Some(ID), &last),
            args(&["--model", label, "--conversation", ID]),
        );
        let line = json!({"product":"antigravity", "model":{"id":"gemini-4-neon-high", "display_name":"Gemini 4 Neon (High)"}});
        let last = Antigravity.last(Status::default(), Some(&line));
        assert_eq!(last.model.as_deref(), Some("Gemini 4 Neon (High)"));
    }

    #[test]
    fn labels_that_carry_an_effort_never_get_a_separate_effort_flag() {
        let neon = "Gemini 4 Neon (High)";
        // agy 拒絕同時帶含強度標籤與 --effort 的組合：拿掉 --effort，模型照原標籤。
        assert_eq!(
            labelled(args(&["--model", neon, "--effort", "high"]), &[]),
            args(&["--model", neon])
        );
        assert_eq!(
            labelled(
                args(&[
                    &format!("--model={neon}"),
                    "--effort=high",
                    "--add-dir",
                    "/x"
                ]),
                &[]
            ),
            args(&[&format!("--model={neon}"), "--add-dir", "/x"])
        );
        // 問到了照清單：另外選的強度換成同一個模型那一檔的完整標籤。
        let known = args(&[
            "Gemini 4 Neon (High)",
            "Gemini 4 Neon (XHigh)",
            "Gemini 4 Neon (Low)",
            "Gemini 4 Carbon (High)",
        ]);
        // 清單中未收錄的雲端新模型家族（含 minimal 檔位）：直接合成對應強度的完整標籤，不靜默丟棄 --effort。
        assert_eq!(
            labelled(
                args(&["--model", "Gemini 5 Cloud (Medium)", "--effort", "high"]),
                &known
            ),
            args(&["--model", "Gemini 5 Cloud (High)"])
        );
        assert_eq!(
            labelled(
                args(&["--model", "Gemini 5 Cloud (Low)", "--effort", "minimal"]),
                &known
            ),
            args(&["--model", "Gemini 5 Cloud (Minimal)"])
        );
        assert_eq!(
            labelled(args(&["--effort", "low", "--model", neon]), &known),
            args(&["--model", "Gemini 4 Neon (Low)"])
        );
        assert_eq!(
            labelled(args(&["--model", neon, "--effort", "xhigh"]), &known),
            args(&["--model", "Gemini 4 Neon (XHigh)"])
        );
        // 清單裡已收錄該家族但沒有那一檔：保留原標籤，不帶會被拒絕的 --effort。
        assert_eq!(
            labelled(
                args(&["--model", "Gemini 4 Carbon (High)", "--effort", "xhigh"]),
                &known
            ),
            args(&["--model", "Gemini 4 Carbon (High)"])
        );
        // 不帶強度後綴的顯示標籤（如 Orchestrator (Neon)、Gemini 3 Flash）：移除 --effort 避免 CLI 拒絕 --model。
        for fixed_display in ["Orchestrator (Neon)", "Gemini 3 Flash"] {
            assert_eq!(
                labelled(
                    args(&["--model", fixed_display, "--effort", "high"]),
                    &known
                ),
                args(&["--model", fixed_display])
            );
        }
        // 1.5.17 的 Gemini 3.1 Pro 只有高、低：選中時沒有那一檔，保留原標籤。
        let listed: Vec<String> = include_str!("testdata/1.5.17-models.txt")
            .lines()
            .filter_map(|line| {
                line.split_once('\t')
                    .map(|(_, label)| label.trim().to_owned())
            })
            .collect();
        assert_eq!(
            labelled(
                args(&["--model", "Gemini 3.1 Pro (High)", "--effort", "medium"]),
                &listed
            ),
            args(&["--model", "Gemini 3.1 Pro (High)"])
        );
        // 自訂的名稱（沒有強度結尾）、只有 --effort、-- 之後的提示照原樣。
        for original in [
            args(&["--model", "selected", "--effort", "high"]),
            args(&["--effort", "high"]),
            args(&["--model", neon, "--", "--effort", "high"]),
        ] {
            let expected = if original.contains(&"--".to_string()) {
                args(&["--model", neon, "--", "--effort", "high"])
            } else {
                original.clone()
            };
            assert_eq!(labelled(original, &[]), expected);
        }
        // 每次啟動（新會話、團隊成員、恢復、重新連接）最後都經 configure_terminal。
        let mut launch = args(&["--model", neon, "--effort", "high"]);
        Antigravity.configure_terminal(&mut launch, &mut Vec::new(), false, Path::new("."), None);
        assert_eq!(launch[..2], args(&["--model", neon])[..]);
        assert!(!launch.iter().any(|arg| arg.starts_with("--effort")));
    }

    #[test]
    fn stored_rejected_launch_args_reconnect_with_the_model_they_asked_for() {
        let neon = "Gemini 4 Neon (High)";
        let stored = args(&["--model", neon, "--effort", "high", "--add-dir", "/x"]);
        // 被拒絕之後狀態列寫的是共用設定檔的 Carbon：不沿用，照原本要的 Neon，且不再帶 --effort。
        let fallback = Last {
            model: Some("Gemini 4 Carbon (High)".into()),
            effort: Some("high".into()),
            ..Last::default()
        };
        assert_eq!(
            Antigravity.resume_args(&stored, Some(ID), &fallback),
            args(&["--model", neon, "--add-dir", "/x", "--conversation", ID])
        );
        // 頁面剛選的模型照選的。
        let picked = Last {
            model: Some("Gemini 4 Neon (Low)".into()),
            picked: true,
            ..Last::default()
        };
        assert_eq!(
            Antigravity.resume_args(&stored, Some(ID), &picked),
            args(&[
                "--add-dir",
                "/x",
                "--conversation",
                ID,
                "--model",
                "Gemini 4 Neon (Low)"
            ])
        );
        // 收得下的參數照舊以狀態列為準：會話裡換過的模型不會變回開始時的。
        let accepted = args(&["--model", neon, "--add-dir", "/x"]);
        let switched = Last {
            model: Some("Gemini 4 Neon (Medium)".into()),
            effort: Some("medium".into()),
            ..Last::default()
        };
        // 自訂的模型名稱（不含強度，例如 Gemini API 供應者）：照狀態列重新連接時保留原本的 --effort。
        let custom = args(&["--model", "my-model", "--effort", "high"]);
        let reported = Last {
            model: Some("my-model".into()),
            ..Last::default()
        };
        assert_eq!(
            Antigravity.resume_args(&custom, Some(ID), &reported),
            args(&[
                "--effort",
                "high",
                "--conversation",
                ID,
                "--model",
                "my-model"
            ])
        );
        assert_eq!(
            Antigravity.resume_args(&accepted, Some(ID), &switched),
            args(&[
                "--add-dir",
                "/x",
                "--conversation",
                ID,
                "--model",
                "Gemini 4 Neon (Medium)"
            ])
        );
    }

    #[test]
    fn request_flags_take_precedence_over_profile_defaults() {
        let profile = Profile {
            model: Some("profile".into()),
            effort: Some("high".into()),
            mode: Some("plan".into()),
            ..Profile::default()
        };
        assert!(Antigravity
            .profile_defaults(
                &profile,
                &args(&["--model=request", "--effort", "low", "--mode=auto"])
            )
            .is_empty());
        assert_eq!(
            Antigravity.profile_defaults(&profile, &[]),
            args(&["--model", "profile", "--effort", "high", "--mode", "plan"])
        );
        let manual = Profile {
            mode: Some("manual".into()),
            ..Profile::default()
        };
        assert_eq!(
            Antigravity.profile_defaults(&manual, &[]),
            args(&["--mode="])
        );
        assert!(Antigravity
            .profile_defaults(&manual, &args(&["--dangerously-skip-permissions"]))
            .is_empty());
        assert!(Antigravity
            .profile_defaults(&profile, &args(&["models"]))
            .is_empty());
    }

    #[test]
    fn api_key_profile_selects_gemini_only_for_this_session() {
        let profile = Profile {
            env: vec![crate::agents::EnvVar {
                name: "GEMINI_API_KEY".into(),
                value: "test-only".into(),
            }],
            ..Profile::default()
        };
        let defaults = Antigravity.profile_defaults(&profile, &[]);
        assert_eq!(defaults.first().map(String::as_str), Some("--settings"));
        assert_eq!(
            serde_json::from_str::<Value>(&defaults[1]).unwrap(),
            json!({"modelProvider": "gemini"})
        );
        assert!(Antigravity
            .profile_defaults(
                &profile,
                &args(&["--settings", "{\"modelProvider\":\"custom\"}"])
            )
            .is_empty());
    }

    #[test]
    fn settings_are_reported_without_mutating_the_file() {
        let (_root, native) = native();
        std::fs::create_dir_all(&native.agy_dir).unwrap();
        let path = native.agy_dir.join("settings.json");
        let original =
            "{\"model\":\"Gemini selected\",\"agentMode\":\"plan\",\"enableTerminalSandbox\":true}";
        std::fs::write(&path, original).unwrap();
        let current = Antigravity.current(&native).unwrap();
        assert!(current.error.is_none());
        assert_eq!(
            current
                .items
                .iter()
                .find(|item| item.id == "model")
                .unwrap()
                .value,
            "Gemini selected"
        );
        assert_eq!(
            Antigravity.model_defaults(&native)["model"],
            "Gemini selected"
        );
        assert_eq!(std::fs::read_to_string(path).unwrap(), original);
    }

    #[test]
    fn malformed_settings_and_unsupported_modes_are_not_accepted_as_valid() {
        let (_root, native) = native();
        std::fs::create_dir_all(&native.agy_dir).unwrap();
        std::fs::write(native.agy_dir.join("settings.json"), "[]").unwrap();
        assert!(Antigravity.current(&native).unwrap().error.is_some());
        assert!(Antigravity
            .check_profile(Some("high"), Some("plan"))
            .is_ok());
        assert!(Antigravity
            .check_profile(Some("high\n--unsafe"), None)
            .is_err());
        assert!(Antigravity
            .check_profile(None, Some("bypassPermissions"))
            .is_err());
    }

    #[test]
    fn noninteractive_modes_and_session_routing_are_reserved() {
        for flag in [
            "--conversation",
            "--resume",
            "--continue",
            "--settings",
            "--print",
            "--input-format",
            "--output-format",
            "--remote-agent",
            "acp",
        ] {
            assert!(Antigravity.reserved_arg(flag).is_some(), "{flag}");
        }
        assert!(Antigravity.reserved_arg("--model").is_none());
        assert_eq!(
            Antigravity.installs(),
            &[Install::Script {
                url: "https://antigravity.google/cli/install.sh"
            }]
        );
        assert_eq!(Antigravity.update(), Update::Own(&["update"]));
        let dirs = crate::agents::WindowsDirs {
            local_app_data: Some(r"C:\Users\Demo\AppData\Local"),
            ..Default::default()
        };
        assert_eq!(
            Antigravity.windows_install_dirs(&dirs),
            vec![
                r"C:\Users\Demo\AppData\Local\agy\bin",
                r"C:\Users\Demo\AppData\Local\Programs\Antigravity\bin",
                r"C:\Users\Demo\AppData\Local\Programs\Antigravity",
            ]
        );
    }

    #[test]
    fn steering_uses_only_interactive_session_settings_and_preserves_fullscreen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("session.json");
        let source = r#"{"queuedMessages":"queue","modelProvider":"gemini"}"#;
        std::fs::write(&path, source).unwrap();
        let mut args: Vec<String> = [
            "--resume",
            "conversation-id",
            "--settings=session.json",
            "--settings",
            r#"{"statusLine":{"command":"own-status"}}"#,
            "--",
            "prompt",
        ]
        .map(str::to_string)
        .into();
        Antigravity.configure_terminal(&mut args, &mut Vec::new(), false, dir.path(), None);
        let settings: Value = serde_json::from_str(&args[3]).unwrap();
        assert_eq!(
            settings,
            json!({"queuedMessages":"send-immediately", "modelProvider":"gemini", "statusLine":{"command":"own-status"}})
        );
        assert_eq!(&args[..3], ["--resume", "conversation-id", "--settings"]);
        assert_eq!(&args[4..], ["--", "prompt"]);
        assert_eq!(std::fs::read_to_string(path).unwrap(), source);

        for original in [
            vec!["--print", "prompt"],
            vec!["acp"],
            vec!["--settings=missing.json"],
        ] {
            let mut args: Vec<String> = original.iter().map(|s| s.to_string()).collect();
            Antigravity.configure_terminal(&mut args, &mut Vec::new(), true, dir.path(), None);
            assert_eq!(args, original);
        }
    }

    #[test]
    fn task_tools_apply_to_codex_and_claude_and_respect_explicit_settings() {
        // Codex：在最前面加上全域的 -c，子命令照舊；已經有了、或配置裡已寫這一項時不重複加。
        let codex = crate::harness::codex::cli::Codex;
        assert!(codex.supports_task_tools());
        let mut codex_args = vec!["resume".into(), "id-1".into()];
        let mut env = Vec::new();
        codex.apply_task_tools(&mut codex_args, &mut env);
        assert_eq!(
            codex_args,
            vec!["-c", "tools.update_plan.enabled=true", "resume", "id-1"]
        );
        codex.apply_task_tools(&mut codex_args, &mut env);
        assert_eq!(codex_args.len(), 4);
        let mut explicit = vec!["-c".into(), "tools.update_plan.enabled=false".into()];
        codex.apply_task_tools(&mut explicit, &mut env);
        assert_eq!(explicit, vec!["-c", "tools.update_plan.enabled=false"]);
        assert!(env.is_empty());

        // Claude Code：加上環境變數；配置裡已指定同名變數時照配置的。
        let claude = crate::harness::claude::cli::Claude;
        assert!(claude.supports_task_tools());
        let mut claude_args = vec!["--resume".into(), "id-1".into()];
        let mut claude_env = Vec::new();
        claude.apply_task_tools(&mut claude_args, &mut claude_env);
        assert_eq!(
            claude_env,
            vec![("CLAUDE_CODE_ENABLE_TODO_TOOLS".to_string(), "1".to_string())]
        );
        assert_eq!(claude_args, vec!["--resume", "id-1"]);
        let mut custom = vec![("CLAUDE_CODE_ENABLE_TODO_TOOLS".to_string(), "0".to_string())];
        claude.apply_task_tools(&mut claude_args, &mut custom);
        assert_eq!(
            custom,
            vec![("CLAUDE_CODE_ENABLE_TODO_TOOLS".to_string(), "0".to_string())]
        );

        // Antigravity 不提供這個開關。
        assert!(!Antigravity.supports_task_tools());
    }

    #[test]
    fn no_tui_applies_safely_across_agy_codex_and_claude() {
        // Antigravity：合併既有 --settings（保留 statusLine）並寫入 altScreenMode: never。
        let mut agy_args = vec![
            "--model".into(),
            "gemini".into(),
            "--settings".into(),
            json!({"statusLine": {"command": "tap-code statusline s1 --agent agy"}}).to_string(),
        ];
        let mut agy_env = Vec::new();
        Antigravity.configure_terminal(&mut agy_args, &mut agy_env, true, Path::new("."), None);
        let settings_pos = agy_args.iter().position(|a| a == "--settings").unwrap();
        let parsed: Value = serde_json::from_str(&agy_args[settings_pos + 1]).unwrap();
        assert_eq!(parsed["altScreenMode"], "never");
        assert_eq!(parsed["queuedMessages"], "send-immediately");
        assert_eq!(
            parsed["statusLine"]["command"],
            "tap-code statusline s1 --agent agy"
        );
        // 使用者已明確指定 altScreenMode 時不覆寫。
        let mut custom_agy = vec![
            "--settings".into(),
            json!({"altScreenMode": "always"}).to_string(),
        ];
        Antigravity.configure_terminal(&mut custom_agy, &mut agy_env, true, Path::new("."), None);
        let pos = custom_agy.iter().position(|a| a == "--settings").unwrap();
        let custom_parsed: Value = serde_json::from_str(&custom_agy[pos + 1]).unwrap();
        assert_eq!(custom_parsed["altScreenMode"], "always");

        // Codex：在最前面注入 --no-alt-screen，已存在或非互動 exec 不重複加。
        let codex = crate::harness::codex::cli::Codex;
        let mut codex_args = vec!["resume".into(), "id-1".into()];
        let mut codex_env = Vec::new();
        codex.apply_no_tui(&mut codex_args, &mut codex_env);
        assert_eq!(codex_args, vec!["--no-alt-screen", "resume", "id-1"]);
        codex.apply_no_tui(&mut codex_args, &mut codex_env);
        assert_eq!(codex_args, vec!["--no-alt-screen", "resume", "id-1"]);
        let mut codex_exec = vec!["exec".into(), "hi".into()];
        codex.apply_no_tui(&mut codex_exec, &mut codex_env);
        assert_eq!(codex_exec, vec!["exec", "hi"]);

        // Claude Code：注入停用備用螢幕環境變數，且尊重使用者既有覆寫。
        let claude = crate::harness::claude::cli::Claude;
        let mut claude_args = vec!["--resume".into(), "id-1".into()];
        let mut claude_env = vec![("CLAUDE_CODE_NO_FLICKER".into(), "1".into())];
        claude.apply_no_tui(&mut claude_args, &mut claude_env);
        assert!(claude_env
            .iter()
            .any(|(k, v)| k == "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN" && v == "1"));
        assert_eq!(
            claude_env
                .iter()
                .filter(|(k, _)| k == "CLAUDE_CODE_NO_FLICKER")
                .count(),
            1
        );
    }

    #[test]
    fn observed_model_ignores_authenticating_rejects_raw_slugs_and_expands_cloud_families() {
        // 認證期間的全域預設模型忽略不記；statusline_ready 亦為 false。
        let auth_line = json!({
            "product": "antigravity",
            "agent_state": "authenticating",
            "model": {
                "id": "gemini-carbon-medium",
                "display_name": "Gemini Carbon (Medium)",
                "effort": "medium"
            }
        });
        assert!(!Antigravity.statusline_ready(&auth_line));
        assert!(Antigravity.observed_model(None, Some(&auth_line)).is_none());

        // 未知的純小寫連字號代號（無顯示名稱）不當作顯示標籤污染模型清單。
        let unknown_slug = Status {
            model: Some("gemini-internal-unknown-slug".into()),
            ..Status::default()
        };
        assert!(Antigravity
            .observed_model(Some(&unknown_slug), None)
            .is_none());

        // 僅有後端 slug（無 CLI 狀態列實際回報的 display_name）時，不再反查內建清單記成觀察到的模型。
        let known_slug = Status {
            model: Some("claude-opus-5-5-high".into()),
            ..Status::default()
        };
        assert!(Antigravity
            .observed_model(Some(&known_slug), None)
            .is_none());

        // 真實會話狀態列（非認證期）回報雲端家族標籤時，自動補齊家族強度、附帶 slug 並記住全部兄弟標籤。
        let live_line = json!({
            "product": "antigravity",
            "agent_state": "idle",
            "model": {
                "id": "gemini-neon-high",
                "display_name": "Gemini Neon (High)",
                "effort": "high"
            },
            "context_window": { "context_window_size": 1_048_576 }
        });
        assert!(Antigravity.statusline_ready(&live_line));
        let observed = Antigravity
            .observed_model(None, Some(&live_line))
            .expect("應採集真實顯示標籤");
        assert_eq!(observed.id, "Gemini Neon (High)");
        assert_eq!(observed.resolved.as_deref(), Some("gemini-neon-high"));
        assert!(observed
            .efforts
            .iter()
            .map(|e| e.id.as_str())
            .eq(["low", "medium", "high", "xhigh"]));
        assert_eq!(
            labelled(
                args(&["--model", "Gemini Neon (High)", "--effort", "low"]),
                &super::super::models::known()
            ),
            args(&["--model", "Gemini Neon (Low)"])
        );

        // 即使狀態列已正規化為自動壓縮上限 512000，記錄到模型清單的模型規格仍保持模型原始容量 1048576。
        let mut normalized_line = super::super::statusline::pick(&json!({
            "product": "antigravity",
            "agent_state": "idle",
            "model": {
                "id": "gemini-neon-high",
                "display_name": "Gemini Neon (High)",
                "effort": "high"
            },
            "context_window": {
                "total_input_tokens": 411_925,
                "used_percentage": 80.4541015625,
                "context_window_size": 1_048_576
            }
        }));
        Antigravity.normalize_statusline(&mut normalized_line);
        assert_eq!(
            normalized_line["context_window"]["context_window_size"],
            512_000
        );
        let narrowed_status = Status {
            model: Some("Gemini Neon (High)".into()),
            context_window: Some(512_000),
            ..Status::default()
        };
        let observed_from_normalized = Antigravity
            .observed_model(Some(&narrowed_status), Some(&normalized_line))
            .expect("應保留模型原始容量");
        assert_eq!(observed_from_normalized.context_window, Some(1_048_576));
    }
}
