//! Codex CLI 對話紀錄（rollout）的唯讀解析，以及找出紀錄檔、對上執行中程序的輔助函式。
//!
//! 紀錄位於 `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<時間>-<uuid>.jsonl`（封存的在
//! `archived_sessions/`），每行是 `{"timestamp","type","payload"}`。同一段對話有兩條平行的流：
//! 模型看到的 `response_item`，以及介面事件 `event_msg`（舊版為 `user_message`、`agent_message`、
//! `agent_reasoning`，新版改寫成 `item_completed`）。提示詞、回覆與思考只取介面事件——它們不含
//! CLI 注入的 AGENTS.md、環境資訊等上下文；工具呼叫兩條流都可能寫，依呼叫 ID 只呈現先出現的一個。
//! 產生的事件種類與 Claude Code 逐字稿相同，前端不需要分辨來源。

use crate::{
    harness::CliReconnecting,
    native::session_uuid,
    transcript::{
        created, first_line, first_short_string, join_output, keep_head, keep_tail, number,
        parse_timestamp, read_with, relative, strip_ansi, text_field, ContextUsage, Event, Hunk,
        Limit, Limits, LineParser, Page, Patch, ReplyPhase, Status, TaskItem, TurnCosts, TurnSpeed,
        Window, AGENT_DETAIL, ASSISTANT_TEXT, BASH_DETAIL, BASH_TAIL, DIFF_LINES, DIFF_LINE_CHARS,
        ERROR_TEXT, LINE_LIMIT, NOTICE_TEXT, PROMPT_TEXT, RESULT_TEXT, STEP_CHARS, SUMMARY_TEXT,
        THINKING_TEXT,
    },
};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};

/// 解析 `spawn_agent`／`send_input` 的結構化 `items` 輸入陣列文字（0.170.0 支援傳 `message` 或 `items`）。
pub(super) fn spawn_items_text(items: &Value) -> String {
    items
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| {
            item["text"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    item["name"]
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// 解析 Codex 原生回覆階段標記：`commentary` 為過程旁白，`final_answer` 為最終結果。
fn reply_phase(raw: Option<&str>) -> Option<ReplyPhase> {
    match raw {
        Some("commentary") => Some(ReplyPhase::Commentary),
        Some("final_answer") => Some(ReplyPhase::Final),
        _ => None,
    }
}

/// CLI 注入、不是使用者輸入的內容（AGENTS.md、環境資訊、技能展開、子代理通知等）。
const INJECTED: &[&str] = &[
    "<environment_context>",
    "<user_instructions>",
    "<codex_internal_context>",
    "<goal_context>",
    "<skill>",
    "<subagent_notification>",
    "<turn_aborted>",
    "<user_action>",
    "<user_shell_command>",
    "# AGENTS.md instructions",
];

/// 不呈現的呼叫：程式碼模式的 `exec`（它啟動的命令、修改另有 `item_completed` 紀錄）、
/// 等待儲存格或子代理、列出代理與計時。
const QUIET: &[&str] = &[
    "exec",
    "wait",
    "wait_agent",
    "list_agents",
    "close_agent",
    "interrupt_agent",
    "resume_agent",
    "sleep",
];

/// 帶值的 Codex 命令列選項；判斷子命令與位置參數時要一併跳過它們的值。
const VALUE_FLAGS: &[&str] = &[
    "-c",
    "--config",
    "-m",
    "--model",
    "-p",
    "--profile",
    "-s",
    "--sandbox",
    "-a",
    "--ask-for-approval",
    "-C",
    "--cd",
    "-i",
    "--image",
    "--add-dir",
    "--enable",
    "--disable",
    "--local-provider",
];

/// 依視窗讀取 Codex rollout；語意與 `transcript::read` 相同（初始視窗、`cursor=` 增量、
/// `before=` 往前分頁、落後太多時重置）。
pub fn read(path: &Path, window: Window, limits: &Limits, cwd: Option<&str>) -> io::Result<Page> {
    let mut page = read_with(path, window, limits, Parser::new(cwd.map(String::from)))?;
    // 跳轉點畫整段對話的長度：這一頁之前還有幾輪（掃描只掃新增的部分，結果存在資料目錄）。
    if crate::rewinds::scan(path, &crate::harness::codex::rounds_line).is_ok() {
        page.rounds_before = Some(crate::rewinds::rounds_before(path, page.start, &[]));
    }
    Ok(page)
}

/// 紀錄的這一行是不是對話裡看得到的你的訊息（不是注入的說明、環境資訊），照 `Parser::user`；
/// 跳轉點數輪次用（rewinds.rs）。
pub(crate) fn shown_user_message(raw: &[u8]) -> bool {
    if memchr::memmem::find(raw, br#""user_message""#).is_none()
        && memchr::memmem::find(raw, br#""UserMessage""#).is_none()
    {
        return false;
    }
    let Ok(line) = serde_json::from_slice::<Value>(raw) else {
        return false;
    };
    shown_user_message_value(&line)
}

fn shown_user_message_value(line: &Value) -> bool {
    if line["type"] != "event_msg" {
        return false;
    }
    let payload = &line["payload"];
    let (text, images) = match payload["type"].as_str() {
        Some("user_message") => {
            if payload["kind"].as_str().is_some_and(|kind| kind != "plain") {
                return false;
            }
            (
                payload["message"].as_str().unwrap_or_default().to_string(),
                count(&payload["images"]) + count(&payload["local_images"]),
            )
        }
        Some("item_completed") if payload["item"]["type"] == "UserMessage" => {
            let mut texts = Vec::new();
            let mut images = 0;
            for part in payload["item"]["content"].as_array().into_iter().flatten() {
                match part["type"].as_str() {
                    Some("text" | "input_text") => texts.extend(part["text"].as_str()),
                    Some("image" | "local_image" | "input_image") => images += 1,
                    _ => {}
                }
            }
            (texts.join("\n\n"), images)
        }
        _ => return false,
    };
    let stripped = crate::uploads::strip_images(&text);
    let text = stripped.trim();
    !(INJECTED.iter().any(|prefix| text.starts_with(prefix)) || (text.is_empty() && images == 0))
}

/// 等待輸出的呼叫，決定結果怎麼呈現。
enum Call {
    /// 殼層命令：輸出含結束碼與輸出內容。
    Shell,
    /// 檔案修補：每個檔案一個工具事件，結果附差異。
    Patch(Vec<FileEdit>),
    /// 附上輸出開頭（MCP、其他工具）。
    Text,
    /// 只標示完成（子代理的輸出是內部識別資料）。
    Plain,
    /// 查看圖片。
    Image,
    /// 不呈現結果（計畫、等待等）。
    Quiet,
    /// 呼叫在讀取範圍之前：依輸出的格式推斷（有結束碼的視為命令）。
    Unknown,
}

/// 一個檔案的變更：工具事件的 ID 與名稱、顯示路徑與差異。
struct FileEdit {
    id: String,
    name: &'static str,
    path: String,
    patch: Patch,
}

/// 逐行整理 Codex 紀錄；記住等待輸出的呼叫，讓之後的輸出能依工具呈現。
pub struct Parser {
    full_replies: bool,
    /// 縮短檔案路徑用的工作目錄；session_meta 與 turn_context 的 cwd 會更新它。
    cwd: Option<String>,
    /// 已呈現的呼叫 ID（兩條流可能寫同一個呼叫，只取先出現的一個）。
    seen: HashSet<String>,
    calls: HashMap<String, Call>,
    /// 自上一個非文字事件以來送出的文字；新舊兩種事件重複寫入同一段文字時只送一次。
    recent: Vec<(&'static str, String)>,
    /// 上一個事件是上下文壓縮（壓縮同時有 `compacted` 與 `ContextCompaction` 兩筆紀錄）。
    compacted: bool,
    /// 本輪開始的時間（毫秒），用來推算沒有寫入用時的回合。
    turn_started: Option<u64>,
    /// 這一輪已經有你的訊息：同一輪裡再出現的是工作中插入的話（steer）。
    prompted: bool,
    /// 沒有 ID 的網頁搜尋以序號區分。
    searches: u64,
    /// 這一輪各次請求的費用；`token_count` 會重複寫入相同的累計值，用 `total` 去重。
    costs: TurnCosts,
    /// 這一輪的輸出速度；`asked` 是模型最近一次拿到輸入（你的訊息、工具結果）的時間。
    speed: TurnSpeed,
    asked: Option<u64>,
    total: Option<String>,
    /// 權限設定的三個來源；`thread_settings_applied` 可能只寫其中幾項，沿用之前的值。
    approval: Option<String>,
    sandbox: Option<String>,
    reviewer: Option<String>,
    status: Status,
    sent: Status,
    /// 正在解析的那一行在檔案裡的位置；帶圖片的事件以 `@位置` 當 uuid，讀圖片時找回那一行。
    offset: u64,
    /// 這一行有幾張圖片（見 `line_images`）。
    images: u32,
    /// 子代理的紀錄：序號小於這個的是從父對話複製來的上下文，不顯示。
    start: u64,
    /// 這一輪最新的思考標題（「**Running tests**」）：命令沒有別的說明時寫它。
    title: Option<String>,
    /// 上一筆紀錄的時間：Codex 不記思考用了多久，照思考寫完的時間減去它估。
    last_at: Option<u64>,
    /// 帶著 Codex 自己寫的理由（要你批准時的 justification）的命令：之後不用分類蓋掉。
    justified: HashSet<String>,
    /// 最近一次已回報的觸發限額型別（避免連續 token_count 重複送出同一則限額錯誤）。
    rate_limit_reached: Option<String>,
}

impl Parser {
    /// `cwd` 是紀錄裡還沒有工作目錄時，用來縮短檔案路徑的預設目錄。
    pub fn new(cwd: Option<String>) -> Self {
        Self {
            full_replies: false,
            cwd,
            seen: HashSet::new(),
            calls: HashMap::new(),
            recent: Vec::new(),
            compacted: false,
            turn_started: None,
            prompted: false,
            searches: 0,
            costs: TurnCosts::default(),
            speed: TurnSpeed::default(),
            asked: None,
            total: None,
            approval: None,
            sandbox: None,
            reviewer: None,
            status: Default::default(),
            sent: Default::default(),
            offset: 0,
            images: 0,
            start: 0,
            title: None,
            last_at: None,
            justified: HashSet::new(),
            rate_limit_reached: None,
        }
    }

    /// 讀子代理自己的紀錄：序號（ordinal）小於 `start` 的是從父對話複製來的上下文，跳過。
    pub fn subagent(cwd: Option<String>, start: u64) -> Self {
        Self {
            start,
            ..Self::new(cwd)
        }
    }

    pub fn line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        if raw.len() > LINE_LIMIT {
            return;
        }
        if self.try_skip_unhandled_line(raw) {
            return;
        }
        if let Ok(value) = serde_json::from_slice::<Value>(raw) {
            self.value(&value, out);
        }
    }

    /// 保守略過 `Parser::value` 不讀取 `payload` 的紀錄行（如大型 `world_state`、`token_usage_record`），
    /// 不配置完整 `serde_json::Value` DOM，同時保留 `ordinal < self.start` 檢查與 `self.last_at` 時間更新。
    fn try_skip_unhandled_line(&mut self, raw: &[u8]) -> bool {
        #[derive(serde::Deserialize)]
        struct SkippedCodexLine<'a> {
            #[serde(borrow, rename = "type")]
            kind: Option<std::borrow::Cow<'a, str>>,
            #[serde(borrow)]
            timestamp: Option<std::borrow::Cow<'a, str>>,
            ordinal: Option<serde_json::Number>,
        }

        let head = &raw[..raw.len().min(160)];
        let known_skipped_head = [
            br#""type":"world_state""#.as_slice(),
            br#""type":"token_usage_record""#.as_slice(),
            br#""type":"inter_agent_communication_metadata""#.as_slice(),
        ]
        .iter()
        .any(|needle| memchr::memmem::find(head, needle).is_some());

        if !known_skipped_head {
            let has_handled_type = [
                br#""session_meta""#.as_slice(),
                br#""turn_context""#.as_slice(),
                br#""response_item""#.as_slice(),
                br#""event_msg""#.as_slice(),
                br#""compacted""#.as_slice(),
            ]
            .iter()
            .any(|needle| memchr::memmem::find(raw, needle).is_some());
            if has_handled_type {
                return false;
            }
            if memchr::memmem::find(raw, br#""timestamp""#).is_none() {
                return true;
            }
        }

        match serde_json::from_slice::<SkippedCodexLine>(raw) {
            Ok(meta) => {
                if matches!(
                    meta.kind.as_deref(),
                    Some(
                        "session_meta"
                            | "turn_context"
                            | "response_item"
                            | "event_msg"
                            | "compacted"
                    )
                ) {
                    return false;
                }
                if self.start > 0
                    && meta
                        .ordinal
                        .as_ref()
                        .and_then(serde_json::Number::as_u64)
                        .is_some_and(|ordinal| ordinal < self.start)
                {
                    return true;
                }
                self.images = 0;
                let at = meta.timestamp.as_deref().and_then(parse_timestamp);
                self.last_at = at.or(self.last_at);
                if self.status != self.sent {
                    return false;
                }
                true
            }
            Err(err) => !err.is_data(),
        }
    }

    pub fn value(&mut self, line: &Value, out: &mut Vec<Event>) {
        if self.start > 0
            && line["ordinal"]
                .as_u64()
                .is_some_and(|ordinal| ordinal < self.start)
            && !matches!(line["type"].as_str(), Some("session_meta" | "turn_context"))
        {
            return;
        }
        self.images = line_images(line).len() as u32;
        let at = line["timestamp"].as_str().and_then(parse_timestamp);
        let payload = &line["payload"];
        match line["type"].as_str() {
            Some("session_meta") => self.set_cwd(&payload["cwd"]),
            Some("turn_context") => self.settings(payload),
            Some("response_item") => {
                // 模型拿到新的輸入：下一次回報用量時，從這裡算到那裡是這個請求花的時間。
                let input = matches!(
                    payload["type"].as_str(),
                    Some("function_call_output" | "custom_tool_call_output" | "tool_search_output")
                ) || (payload["type"] == "message" && payload["role"] == "user");
                if input {
                    self.asked = at.or(self.asked);
                }
                self.response(payload, at, out)
            }
            Some("event_msg") => {
                if payload["type"] == "task_started" {
                    self.asked = at;
                    self.speed.clear();
                }
                self.event(payload, at, out)
            }
            Some("compacted") => self.push(out, Event::Compact { at }),
            _ => {}
        }
        self.last_at = at.or(self.last_at);
        if self.status != self.sent {
            self.sent = self.status.clone();
            out.push(Event::Status(self.status.clone()));
        }
    }

    fn set_cwd(&mut self, value: &Value) {
        if let Some(cwd) = value.as_str().filter(|cwd| !cwd.trim().is_empty()) {
            self.cwd = Some(cwd.into());
        }
    }

    /// 模型、思考強度與審批策略；turn_context 與 thread_settings_applied 的欄位相同。
    fn settings(&mut self, value: &Value) {
        self.set_cwd(&value["cwd"]);
        if let Some(model) = short(&value["model"]) {
            if self.status.model.as_deref() != Some(model.as_str()) {
                self.status.model_name = Some(model_name(&model));
                self.status.model = Some(model);
            }
        }
        let effort = short(&value["effort"])
            .or_else(|| short(&value["reasoning_effort"]))
            .or_else(|| short(&value["collaboration_mode"]["settings"]["reasoning_effort"]));
        if let Some(effort) = effort {
            self.status.effort = Some(effort);
        }
        if let Some(policy) = short(&value["approval_policy"]) {
            self.approval = Some(policy);
        }
        if let Some(sandbox) = short(&value["sandbox_policy"]["type"])
            .or_else(|| profile_sandbox(&value["permission_profile"]))
        {
            self.sandbox = Some(sandbox);
        }
        if let Some(reviewer) = short(&value["approvals_reviewer"]) {
            self.reviewer = Some(reviewer);
        }
        // 速度（/fast）：新版的設定事件寫 service_tier。
        if let Some(tier) = short(&value["service_tier"]) {
            self.status.speed = Some(speed_of(&tier));
        }
        if let Some(mode) = permission_mode(
            self.approval.as_deref(),
            self.sandbox.as_deref(),
            self.reviewer.as_deref(),
        ) {
            self.status.permission_mode = Some(mode);
        }
    }

    /// 送出事件並記錄最近的文字；相同的文字或連續的壓縮標記不重複送出。
    fn push(&mut self, out: &mut Vec<Event>, event: Event) {
        let text = match &event {
            Event::User { text, .. } | Event::Queued { text, .. } => Some(("user", text)),
            Event::Assistant { text, .. } => Some(("assistant", text)),
            Event::Thinking {
                text: Some(text), ..
            } => Some(("thinking", text)),
            Event::Compact { .. } => {
                if self.compacted {
                    return;
                }
                self.recent.clear();
                self.compacted = true;
                out.push(event);
                return;
            }
            _ => None,
        };
        match text {
            Some((kind, text)) => {
                if self
                    .recent
                    .iter()
                    .any(|(seen, previous)| *seen == kind && previous == text)
                {
                    // Codex 可能先寫無 phase 的 agent_message，緊接著寫帶 phase 的 item_completed；
                    // 去重時補寫 phase 到上一筆同文字回覆，避免丟失階段標記。
                    if let Event::Assistant {
                        text: dup_text,
                        phase: Some(new_phase),
                        ..
                    } = &event
                    {
                        if let Some(Event::Assistant { phase, .. }) = out
                            .iter_mut()
                            .rev()
                            .find(|prev| matches!(prev, Event::Assistant { text: t, .. } if t == dup_text))
                        {
                            if phase.is_none() {
                                *phase = Some(*new_phase);
                            }
                        }
                    }
                    return;
                }
                if self.recent.len() >= 16 {
                    self.recent.remove(0);
                }
                self.recent.push((kind, text.clone()));
            }
            None => self.recent.clear(),
        }
        self.compacted = false;
        out.push(event);
    }

    fn event(&mut self, payload: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        match payload["type"].as_str() {
            Some("item_completed") => self.item(&payload["item"], at, out),
            Some("user_message") => {
                // 舊版的注入訊息以 kind 標示（user_instructions、environment_context）。
                if payload["kind"].as_str().is_some_and(|kind| kind != "plain") {
                    return;
                }
                let images = count(&payload["images"]) + count(&payload["local_images"]);
                let text = payload["message"].as_str().unwrap_or_default();
                self.user(text, images, None, at, out);
            }
            Some("agent_message") => self.assistant(
                payload["message"].as_str().unwrap_or_default(),
                None,
                at,
                reply_phase(payload["phase"].as_str()),
                out,
            ),
            Some("agent_reasoning") => {
                let ms = self.thought_ms(at);
                self.thinking(payload["text"].as_str(), None, at, ms, out)
            }
            Some("token_count") => self.usage(payload, at, out),
            Some("task_started") => {
                self.turn_started = at;
                self.prompted = false;
                self.title = None;
                if let Some(window) = number(&payload["model_context_window"]).filter(|&w| w > 0) {
                    self.status.context_window = Some(window);
                }
            }
            Some("task_complete") => self.complete(payload, at, out),
            Some("turn_aborted") => {
                self.turn_started = None;
                self.prompted = false;
                let detail = message(&payload["message"]);
                let reason = payload["reason"].as_str();
                let is_limit_or_error = reason.is_some_and(|r| {
                    let low = r.to_ascii_lowercase();
                    low.contains("limit")
                        || low.contains("quota")
                        || low.contains("error")
                        || low.contains("rate")
                });
                if let Some(detail) = detail {
                    self.push(out, error(at, &detail));
                } else if is_limit_or_error {
                    let label = reason.unwrap_or("usage_limit");
                    self.push(out, error(at, &format!("已触发额度限制（{label}）")));
                } else {
                    let text = match reason {
                        Some("replaced") => "本轮被新的请求取代",
                        Some("interrupted") | None => "已中断本轮对话",
                        Some(_) => "本轮已中止",
                    };
                    self.push(
                        out,
                        Event::Notice {
                            at,
                            text: text.into(),
                            tool: None,
                        },
                    );
                }
            }
            Some("thread_settings_applied") => self.settings(&payload["thread_settings"]),
            Some("error" | "stream_error") => {
                if let Some(text) = message(&payload["message"]) {
                    self.push(out, error(at, &text));
                }
            }
            Some("warning") => {
                if let Some(text) = message(&payload["message"]) {
                    let text = keep_head(strip_ansi(&text).trim(), NOTICE_TEXT);
                    self.push(
                        out,
                        Event::Notice {
                            at,
                            text,
                            tool: None,
                        },
                    );
                }
            }
            Some("context_compacted") => self.push(out, Event::Compact { at }),
            Some("plan_update") => self.plan(payload, at, out),
            Some("exec_command_begin") => {
                let id = payload["call_id"].as_str().unwrap_or_default();
                if self.fresh(id) {
                    let command = command_text(&payload["command"]);
                    let description =
                        describe_actions(&payload["parsed_cmd"]).or_else(|| self.title.clone());
                    let reads = read_paths(&payload["parsed_cmd"], self.cwd.as_deref());
                    self.shell_tool(out, at, id, &command, description, reads);
                    self.remember(id, Call::Shell);
                }
            }
            Some("exec_command_end") => {
                let id = payload["call_id"].as_str().unwrap_or_default();
                if matches!(self.calls.get(id), Some(Call::Shell)) {
                    self.calls.remove(id);
                    let ok = payload["exit_code"].as_i64().is_none_or(|code| code == 0);
                    let output = payload["aggregated_output"]
                        .as_str()
                        .filter(|output| !output.is_empty())
                        .map(String::from)
                        .unwrap_or_else(|| {
                            join_output(
                                payload["stdout"].as_str().unwrap_or_default(),
                                payload["stderr"].as_str().unwrap_or_default(),
                            )
                        });
                    self.push(out, text_result(id, at, ok, &shell_tail(&output), false));
                }
            }
            Some("patch_apply_begin") => {
                let id = payload["call_id"].as_str().unwrap_or_default();
                let edits = self.changes(id, &payload["changes"]);
                let Some(edits) = self.refine(id, edits).filter(|_| self.fresh(id)) else {
                    return;
                };
                self.edit_tools(out, at, &edits);
                self.remember(id, Call::Patch(edits));
            }
            Some("patch_apply_end") => {
                let id = payload["call_id"].as_str().unwrap_or_default();
                if matches!(self.calls.get(id), Some(Call::Patch(_))) {
                    if let Some(Call::Patch(edits)) = self.calls.remove(id) {
                        let ok = payload["success"].as_bool() != Some(false);
                        let failure = join_output(
                            payload["stderr"].as_str().unwrap_or_default(),
                            payload["stdout"].as_str().unwrap_or_default(),
                        );
                        self.edit_results(out, at, &edits, ok, &failure);
                    }
                }
            }
            _ => {}
        }
    }

    fn user(
        &mut self,
        text: &str,
        images: u32,
        uuid: Option<String>,
        at: Option<u64>,
        out: &mut Vec<Event>,
    ) {
        // 圖片（你貼的、上傳到 .tap-code/uploads/ 的）在對話裡顯示成縮圖：上傳的路徑不再留在文字裡，
        // uuid 用這一行的位置，前端照它讀圖（和 Claude Code 會話一樣）。
        let images = images.max(self.images);
        let stripped = crate::uploads::strip_images(text);
        let text = stripped.trim();
        let uuid = if images > 0 {
            Some(format!("@{}", self.offset))
        } else {
            uuid
        };
        if INJECTED.iter().any(|prefix| text.starts_with(prefix))
            || (text.is_empty() && images == 0)
        {
            return;
        }
        // 這一輪已經有你的訊息：這是工作中插入的話（steer），不開新的一輪，花費繼續累計。
        if self.turn_started.is_some() && self.prompted {
            self.push(
                out,
                Event::Queued {
                    uuid,
                    at,
                    text: keep_head(text, PROMPT_TEXT),
                    images: (images > 0).then_some(images),
                    origin: None,
                },
            );
            return;
        }
        self.prompted = true;
        // 新的一輪從你的訊息開始：上一輪沒寫到用時的花費、最新的思考標題不帶過來。
        self.costs.clear();
        self.title = None;
        self.push(
            out,
            Event::User {
                uuid,
                at,
                text: keep_head(text, PROMPT_TEXT),
                images: (images > 0).then_some(images),
                origin: None,
            },
        );
    }

    fn assistant(
        &mut self,
        text: &str,
        uuid: Option<String>,
        at: Option<u64>,
        phase: Option<ReplyPhase>,
        out: &mut Vec<Event>,
    ) {
        let text = if self.full_replies { text } else { text.trim() };
        if text.trim().is_empty() {
            return;
        }
        // 回覆裡有 Markdown 圖片（`![說明](路徑)`）：uuid 用這一行的位置，前端照它讀引用的圖檔。
        let uuid = if text.contains("![") {
            Some(format!("@{}", self.offset))
        } else {
            uuid
        };
        let model = self.status.model.clone();
        self.push(
            out,
            Event::Assistant {
                uuid,
                at,
                cwd: self.cwd.clone(),
                text: if self.full_replies {
                    text.to_string()
                } else {
                    keep_head(text, ASSISTANT_TEXT)
                },
                model,
                fast: false,
                phase,
            },
        );
    }

    fn thinking(
        &mut self,
        text: Option<&str>,
        uuid: Option<String>,
        at: Option<u64>,
        ms: Option<u64>,
        out: &mut Vec<Event>,
    ) {
        let text = text
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(|text| keep_head(text, THINKING_TEXT));
        let title = text.as_deref().and_then(thinking_title);
        if title.is_some() {
            self.title = title.clone();
        }
        self.push(
            out,
            Event::Thinking {
                uuid,
                at,
                text,
                ms,
                title,
            },
        );
    }

    /// 這段思考大約多久：從上一筆紀錄（工具的輸出、你的訊息）到思考寫完。跨很久的（中間停過）不算。
    fn thought_ms(&self, at: Option<u64>) -> Option<u64> {
        let ms = at?.checked_sub(self.last_at?)?;
        (ms > 0 && ms < 60 * 60 * 1000).then_some(ms)
    }

    /// 上下文用量與方案額度。OpenAI 的輸入量已含快取命中；若提供者分開計算，補上快取的部分。
    fn usage(&mut self, payload: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let info = &payload["info"];
        if let Some(window) = number(&info["model_context_window"]).filter(|&w| w > 0) {
            self.status.context_window = Some(window);
        }
        let last = &info["last_token_usage"];
        if last.is_object() {
            let total = info["total_token_usage"]
                .is_object()
                .then(|| info["total_token_usage"].to_string());
            if total.is_none() || total != self.total {
                self.total = total;
                let model = self.status.model.clone().unwrap_or_default();
                self.costs.add(
                    &model,
                    crate::harness::codex::usage::tokens(last),
                    crate::pricing::codex_request(&model, last),
                );
                if let (Some(asked), Some(at)) = (self.asked.take(), at) {
                    let output = number(&last["output_tokens"]).unwrap_or(0);
                    self.speed.add(at.saturating_sub(asked), output);
                }
            }
        }
        let input = number(&last["input_tokens"]).unwrap_or(0);
        let cached = number(&last["cached_input_tokens"]).unwrap_or(0);
        let tokens = if cached > input {
            input + cached
        } else {
            input
        };
        if tokens > 0 {
            self.status.context_tokens = Some(tokens);
            // OpenAI 不回報快取寫入；輸出已含推理 token。
            self.status.context_usage = Some(ContextUsage {
                input: tokens - cached,
                cache_read: cached,
                cache_write: 0,
                output: number(&last["output_tokens"]).unwrap_or(0),
            });
        }
        // 沒有帶額度的紀錄（API 金鑰、其他額度）不覆蓋已知的數值。
        let limits = rate_limits(&payload["rate_limits"], at);
        if !limits.is_empty() {
            self.status.limits = Some(limits);
        }
        let reached = payload["rate_limits"]["rate_limit_reached_type"]
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(String::from);
        if reached != self.rate_limit_reached {
            if let Some(kind) = &reached {
                self.push(out, error(at, &format!("已触发额度限制（{kind}）")));
            }
            self.rate_limit_reached = reached;
        }
    }

    /// 一輪結束：錯誤與用時。新版寫入 `duration_ms`；舊版只能以開始與結束的時間推算。
    fn complete(&mut self, payload: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let failure = message(&payload["error"]["message"]).or_else(|| message(&payload["error"]));
        if let Some(text) = failure {
            self.push(out, error(at, &text));
        }
        let started = self.turn_started.take();
        self.prompted = false;
        let ms = number(&payload["duration_ms"])
            .or_else(|| {
                let start = epoch_ms(&payload["started_at"])?;
                epoch_ms(&payload["completed_at"])?.checked_sub(start)
            })
            .or_else(|| at?.checked_sub(started?));
        if let Some(ms) = ms {
            let (cost, tokens) = self.costs.take();
            let tps = self.speed.take();
            self.push(
                out,
                Event::Turn {
                    at,
                    ms,
                    messages: None,
                    cost,
                    tps,
                    tokens,
                },
            );
        }
    }

    /// update_plan 的步驟清單；狀態與 Claude Code 的待辦相同（pending、in_progress、completed）。
    fn plan(&mut self, input: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let Some(steps) = input["plan"]
            .as_array()
            .or_else(|| input["steps"].as_array())
        else {
            return;
        };
        let items = steps
            .iter()
            .enumerate()
            .filter_map(|(index, step)| {
                let subject = text_field(step, "step")
                    .or_else(|| text_field(step, "title"))
                    .or_else(|| text_field(step, "subject"))?;
                let status = text_field(step, "status").map(|s| match s.as_str() {
                    "done" => "completed".into(),
                    _ => s,
                });
                Some(TaskItem {
                    id: index.to_string(),
                    subject,
                    status,
                })
            })
            .collect();
        self.push(out, Event::Tasks { at, items });
    }

    /// 新版的介面紀錄：每個完成的項目一行。
    fn item(&mut self, item: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let id = item["id"].as_str().unwrap_or_default();
        match item["type"].as_str() {
            Some("UserMessage") => {
                let mut texts = Vec::new();
                let mut images = 0;
                for part in item["content"].as_array().into_iter().flatten() {
                    match part["type"].as_str() {
                        Some("text" | "input_text") => texts.extend(part["text"].as_str()),
                        Some("image" | "local_image" | "input_image") => images += 1,
                        _ => {}
                    }
                }
                self.user(&texts.join("\n\n"), images, uuid(id), at, out);
            }
            Some("AgentMessage") => {
                let text = item["content"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|part| part["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n\n");
                self.assistant(
                    &text,
                    uuid(id),
                    at,
                    reply_phase(item["phase"].as_str()),
                    out,
                );
            }
            Some("Reasoning") => {
                let ms = self.thought_ms(at);
                let parts = texts(&item["summary_text"]);
                if parts.is_empty() {
                    let raw = texts(&item["raw_content"]).join("\n\n");
                    self.thinking(Some(raw.as_str()), uuid(id), at, ms, out);
                }
                for (index, part) in parts.into_iter().enumerate() {
                    let ms = if index == 0 { ms } else { None };
                    self.thinking(Some(part), uuid(id), at, ms, out);
                }
            }
            // 計畫模式提出的計畫；除呈現回覆外，若內含清楚的步驟清單亦同步建立任務清單供自動目標追蹤。
            Some("Plan") => {
                let text = item["text"].as_str().unwrap_or_default();
                self.assistant(text, uuid(id), at, Some(ReplyPhase::Final), out);
                let items = crate::transcript::plan_steps_from_markdown(text);
                if items.len() >= 2 {
                    self.push(out, Event::Tasks { at, items });
                }
            }
            Some("ContextCompaction") => self.push(out, Event::Compact { at }),
            Some("CommandExecution") => {
                let parsed = describe_actions(&item["parsed_cmd"]);
                let reads = read_paths(&item["parsed_cmd"], self.cwd.as_deref());
                if !self.fresh(id) {
                    // 命令先送出去了（模型的工具呼叫比這筆早）：補上 Codex 對它的分類，蓋掉暫時寫的標題；
                    // 帶著 Codex 自己寫的理由的照舊。
                    if let Some(text) = parsed.filter(|_| !self.justified.contains(id)) {
                        self.push(
                            out,
                            Event::Describe {
                                id: id.into(),
                                text,
                                reads,
                            },
                        );
                    }
                    return;
                }
                let description = parsed.or_else(|| self.title.clone());
                self.shell_tool(
                    out,
                    at,
                    id,
                    &command_text(&item["command"]),
                    description,
                    reads,
                );
                let ok = item["status"]
                    .as_str()
                    .is_none_or(|status| status == "completed")
                    && item["exit_code"].as_i64().is_none_or(|code| code == 0);
                let output = item["aggregated_output"]
                    .as_str()
                    .filter(|output| !output.is_empty())
                    .map(String::from)
                    .unwrap_or_else(|| {
                        join_output(
                            item["stdout"].as_str().unwrap_or_default(),
                            item["stderr"].as_str().unwrap_or_default(),
                        )
                    });
                self.push(out, text_result(id, at, ok, &shell_tail(&output), false));
            }
            Some("FileChange") => {
                let edits = self.changes(id, &item["changes"]);
                let Some(edits) = self.refine(id, edits).filter(|_| self.fresh(id)) else {
                    return;
                };
                let ok = item["status"]
                    .as_str()
                    .is_none_or(|status| status == "completed");
                let failure = join_output(
                    item["stderr"].as_str().unwrap_or_default(),
                    item["stdout"].as_str().unwrap_or_default(),
                );
                self.edit_tools(out, at, &edits);
                self.edit_results(out, at, &edits, ok, &failure);
            }
            Some("McpToolCall") => {
                if !self.fresh(id) {
                    return;
                }
                let server = item["server"].as_str().unwrap_or_default();
                let tool = item["tool"].as_str().unwrap_or_default();
                self.tool(
                    out,
                    at,
                    id,
                    &format!("mcp__{server}__{tool}"),
                    &format!("{server} · {tool}"),
                    None,
                );
                let failure = message(&item["error"]["message"]);
                let ok = item["status"]
                    .as_str()
                    .is_none_or(|status| status == "completed")
                    && failure.is_none()
                    && item["result"]["isError"].as_bool() != Some(true);
                let text = failure.unwrap_or_else(|| output_text(&item["result"]["content"]).0);
                let text = keep_head(text.trim(), RESULT_TEXT);
                self.push(out, text_result(id, at, ok, &text, false));
            }
            Some("WebSearch") => {
                if !self.fresh(id) {
                    return;
                }
                let (name, summary) = search(&item["action"], item["query"].as_str());
                self.tool(out, at, id, name, &summary, None);
                self.push(out, text_result(id, at, true, "", false));
            }
            // Codex 0.171+ 擴充項目：網頁搜尋（action.type == "search"）呈現為 WebSearch（標題含查詢與結果數），
            // 打開網頁（action.type == "openPage"）呈現為 WebFetch（摘要為網址），展開後列出結果標題、連結與網域；
            // 其他未知 action.type 不處理（由 census 標為未識別）。
            Some("Extension")
                if matches!(item["action"]["type"].as_str(), Some("search" | "openPage")) =>
            {
                let id = if !id.is_empty() {
                    id.to_string()
                } else {
                    self.searches += 1;
                    format!("search-{}-{}", at.unwrap_or(0), self.searches)
                };
                if !self.fresh(&id) {
                    return;
                }
                let (name, query) = search(&item["action"], item["query"].as_str());
                let (count, text) = format_extension_search_results(&item["results"]);
                let summary = if name == "WebFetch" {
                    query
                } else {
                    match (query.is_empty(), count) {
                        (false, n) if n > 0 => {
                            let suffix = format!(" · {n} 条结果");
                            let budget = SUMMARY_TEXT.saturating_sub(suffix.chars().count());
                            // keep_head 截斷時會多補一個「…」，超長時預留 1 字元，避免 Parser::tool 再次截斷切掉後綴。
                            let head = if query.chars().count() > budget {
                                keep_head(&query, budget.saturating_sub(1))
                            } else {
                                query
                            };
                            format!("{head}{suffix}")
                        }
                        (true, n) if n > 0 => format!("{n} 条结果"),
                        _ => query,
                    }
                };
                self.tool(out, at, &id, name, &summary, None);
                self.push(out, text_result(&id, at, true, &text, false));
            }
            Some("ImageView") => {
                if !self.fresh(id) {
                    return;
                }
                let path = relative(
                    item["path"].as_str().unwrap_or_default(),
                    self.cwd.as_deref(),
                );
                self.tool(out, at, id, "Read", &path, None);
                let event = self.with_images(text_result(id, at, true, "", true));
                self.push(out, event);
            }
            Some("CollabAgentToolCall") if item["tool"].as_str() == Some("spawn_agent") => {
                if !self.fresh(id) {
                    return;
                }
                let agent = &item["receiver_agents"][0];
                let summary = text_field(agent, "agent_nickname")
                    .or_else(|| text_field(agent, "agent_role"))
                    .unwrap_or_default();
                let prompt = detail(item["prompt"].as_str().unwrap_or_default(), AGENT_DETAIL);
                self.tool(out, at, id, "Agent", &summary, prompt);
                let ok = item["status"]
                    .as_str()
                    .is_none_or(|status| status == "completed");
                self.push(out, text_result(id, at, ok, "", false));
            }
            _ => {}
        }
    }

    /// 模型看到的紀錄：只取工具呼叫與輸出；訊息與思考由介面事件提供。
    fn response(&mut self, payload: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let id = payload["call_id"]
            .as_str()
            .or_else(|| payload["id"].as_str())
            .unwrap_or_default();
        match payload["type"].as_str() {
            Some("tool_search_call") => {
                let input = match &payload["arguments"] {
                    Value::String(raw) => serde_json::from_str(raw).unwrap_or_default(),
                    other => other.clone(),
                };
                self.call(id, "ToolSearch", None, &input, at, out);
            }
            Some("tool_search_output") => {
                // 只顯示找到的名稱；工具定義可能包含大量說明與參數，不把模型上下文整份搬到對話。
                let mut names = Vec::new();
                for tool in payload["tools"].as_array().into_iter().flatten().take(128) {
                    if tool["type"] == "namespace" {
                        let namespace = tool["name"].as_str().unwrap_or_default();
                        for member in tool["tools"].as_array().into_iter().flatten().take(128) {
                            if let Some(name) = member["name"].as_str() {
                                names.push(format!(
                                    "{} · {}",
                                    keep_head(namespace, STEP_CHARS),
                                    keep_head(name, STEP_CHARS)
                                ));
                            }
                            if names.len() >= 128 {
                                break;
                            }
                        }
                    } else if let Some(name) = tool["name"].as_str() {
                        names.push(keep_head(name, STEP_CHARS));
                    }
                    if names.len() >= 128 {
                        break;
                    }
                }
                let failed = matches!(payload["status"].as_str(), Some("failed" | "cancelled"));
                let text = if names.is_empty() {
                    if failed {
                        "工具搜索未完成".into()
                    } else {
                        "未找到可用工具".into()
                    }
                } else {
                    names.join("\n")
                };
                self.output(
                    id,
                    &serde_json::json!({"output":text,"success":!failed}),
                    at,
                    out,
                );
            }
            Some("function_call") => {
                let input = match &payload["arguments"] {
                    Value::String(raw) => {
                        serde_json::from_str(raw).unwrap_or_else(|_| Value::String(raw.clone()))
                    }
                    other => other.clone(),
                };
                let name = payload["name"].as_str().unwrap_or_default();
                self.call(id, name, payload["namespace"].as_str(), &input, at, out);
            }
            Some("custom_tool_call") => {
                let name = payload["name"].as_str().unwrap_or_default();
                self.call(
                    id,
                    name,
                    payload["namespace"].as_str(),
                    &payload["input"],
                    at,
                    out,
                );
            }
            Some("local_shell_call") => {
                if self.fresh(id) {
                    let argv = &payload["action"]["command"];
                    let description = self.title.clone();
                    let call = self.shell_call(out, at, id, argv, &command_text(argv), description);
                    self.remember(id, call);
                }
            }
            Some(
                "function_call_output" | "custom_tool_call_output" | "local_shell_call_output",
            ) => self.output(id, payload, at, out),
            Some("web_search_call") => {
                let id = match payload["id"].as_str().filter(|id| !id.is_empty()) {
                    Some(id) => id.to_string(),
                    None => {
                        self.searches += 1;
                        format!("search-{}-{}", at.unwrap_or(0), self.searches)
                    }
                };
                if !self.fresh(&id) {
                    return;
                }
                let (name, summary) = search(&payload["action"], None);
                self.tool(out, at, &id, name, &summary, None);
                let ok = payload["status"].as_str() != Some("failed");
                self.push(out, text_result(&id, at, ok, "", false));
            }
            _ => {}
        }
    }

    /// 模型的工具呼叫；`input` 是 function_call 解析後的參數，或 custom_tool_call 的原始文字。
    fn call(
        &mut self,
        id: &str,
        name: &str,
        namespace: Option<&str>,
        input: &Value,
        at: Option<u64>,
        out: &mut Vec<Event>,
    ) {
        if !self.fresh(id) {
            return;
        }
        let field = |key: &str| input[key].as_str().unwrap_or_default();
        let call = if let Some(server) = namespace.and_then(|space| space.strip_prefix("mcp__")) {
            self.tool(
                out,
                at,
                id,
                &format!("mcp__{server}__{name}"),
                &format!("{server} · {name}"),
                None,
            );
            Call::Text
        } else {
            match name {
                "shell" | "container.exec" | "local_shell" | "shell_command" | "exec_command" => {
                    let command = match name {
                        "exec_command" => field("cmd").to_string(),
                        _ => command_text(&input["command"]),
                    };
                    // 要你批准時 Codex 自己寫的理由最像 Claude Code 的說明；沒有時先寫這一輪最新的思考
                    // 標題，跑完再換成 Codex 對命令的分類（見 CommandExecution）。
                    let justification = Some(field("justification").trim())
                        .filter(|text| !text.is_empty())
                        .map(|text| keep_head(first_line(text).as_str(), STEP_CHARS));
                    if justification.is_some() && !id.is_empty() {
                        self.justified.insert(id.into());
                    }
                    let description = justification.or_else(|| self.title.clone());
                    self.shell_call(out, at, id, &input["command"], &command, description)
                }
                // 寫入執行中命令的輸入（空字串時只是讀取新的輸出）。
                "write_stdin" => {
                    self.tool(out, at, id, "BashOutput", &first_line(field("chars")), None);
                    Call::Shell
                }
                "apply_patch" => {
                    let text = input.as_str().unwrap_or_else(|| field("input"));
                    let edits = self.patch_edits(id, text);
                    self.edit_tools(out, at, &edits);
                    Call::Patch(edits)
                }
                "update_plan" => {
                    self.plan(input, at, out);
                    Call::Quiet
                }
                "ToolSearch" => {
                    self.tool(out, at, id, name, field("query"), None);
                    Call::Text
                }
                "view_image" => {
                    let path = relative(field("path"), self.cwd.as_deref());
                    self.tool(out, at, id, "Read", &path, None);
                    Call::Image
                }
                "spawn_agent" => {
                    let summary = Some(field("task_name"))
                        .filter(|name| !name.trim().is_empty())
                        .unwrap_or_else(|| field("agent_type"));
                    let msg = field("message");
                    let fallback = if msg.trim().is_empty() {
                        spawn_items_text(&input["items"])
                    } else {
                        String::new()
                    };
                    let prompt = detail(
                        if msg.trim().is_empty() {
                            &fallback
                        } else {
                            msg
                        },
                        AGENT_DETAIL,
                    );
                    self.tool(out, at, id, "Agent", summary, prompt);
                    Call::Plain
                }
                "send_message" | "followup_task" | "send_input" => {
                    let msg = field("message");
                    let fallback = if msg.trim().is_empty() {
                        spawn_items_text(&input["items"])
                    } else {
                        String::new()
                    };
                    let prompt = detail(
                        if msg.trim().is_empty() {
                            &fallback
                        } else {
                            msg
                        },
                        AGENT_DETAIL,
                    );
                    self.tool(out, at, id, "Agent", field("target"), prompt);
                    Call::Plain
                }
                "request_user_input" | "request_user_input_async" => {
                    let question = &input["questions"][0];
                    let summary = text_field(question, "question")
                        .or_else(|| text_field(question, "header"))
                        .or_else(|| text_field(question, "title"))
                        .unwrap_or_default();
                    self.tool(out, at, id, "AskUserQuestion", &summary, None);
                    Call::Text
                }
                _ if QUIET.contains(&name) => Call::Quiet,
                _ => {
                    let summary = match name.strip_prefix("mcp__") {
                        Some(rest) => rest.replacen("__", " · ", 1),
                        None => match input {
                            Value::String(text) => first_line(text),
                            other => first_short_string(other),
                        },
                    };
                    self.tool(out, at, id, name, &summary, None);
                    Call::Text
                }
            }
        };
        self.remember(id, call);
    }

    /// 工具輸出：依呼叫種類整理。已由介面事件呈現的呼叫略過；呼叫在讀取範圍之前時仍送出結果，
    /// 讓前端與更早一頁的工具事件對上。
    fn output(&mut self, id: &str, payload: &Value, at: Option<u64>, out: &mut Vec<Event>) {
        let call = match self.calls.remove(id) {
            Some(call) => call,
            None if id.is_empty() || self.seen.contains(id) => return,
            None => Call::Unknown,
        };
        let (text, image) = output_text(&payload["output"]);
        let failed = payload["success"].as_bool() == Some(false);
        match call {
            Call::Shell => {
                let (code, body) = exec_output(&text);
                let ok = code.unwrap_or(true) && !failed;
                // 命令也可能帶回圖片（例如看了一張截圖）：和其他工具一樣顯示縮圖。
                let event = self.with_images(text_result(id, at, ok, &shell_tail(&body), false));
                self.push(out, event);
            }
            Call::Patch(edits) => {
                let (mut code, mut body) = exec_output(&text);
                // exec_command 執行的 apply_patch（見於 0.166.0 的紀錄）：外層表頭沒有結束碼，apply_patch
                // 自己的表頭（`Exit code:`…`Output:`）在外層的 Output: 之後。
                if code.is_none() {
                    if let (Some(inner), rest) = exec_output(&body) {
                        (code, body) = (Some(inner), rest);
                    }
                }
                let ok =
                    code.unwrap_or_else(|| body.trim_start().starts_with("Success")) && !failed;
                self.edit_results(out, at, &edits, ok, &body);
            }
            Call::Image => {
                let event = self.with_images(text_result(id, at, !failed, "", true));
                self.push(out, event);
            }
            Call::Plain => {
                let event = self.with_images(text_result(id, at, !failed, "", false));
                self.push(out, event);
            }
            Call::Text => {
                let text = keep_head(strip_ansi(&text).trim(), RESULT_TEXT);
                let event = self.with_images(text_result(id, at, !failed, &text, image));
                self.push(out, event);
            }
            Call::Quiet => {}
            Call::Unknown => {
                let event = match exec_output(&text) {
                    (Some(ok), body) => self.with_images(text_result(
                        id,
                        at,
                        ok && !failed,
                        &shell_tail(&body),
                        false,
                    )),
                    (None, _) => {
                        let text = keep_head(strip_ansi(&text).trim(), RESULT_TEXT);
                        self.with_images(text_result(id, at, !failed, &text, image))
                    }
                };
                self.push(out, event);
            }
        }
    }

    /// 這個呼叫還沒呈現過；同時記下它，另一條流的同一個呼叫就會略過。
    fn fresh(&mut self, id: &str) -> bool {
        id.is_empty() || self.seen.insert(id.to_string())
    }

    fn remember(&mut self, id: &str, call: Call) {
        if !id.is_empty() {
            self.calls.insert(id.into(), call);
        }
    }

    fn tool(
        &mut self,
        out: &mut Vec<Event>,
        at: Option<u64>,
        id: &str,
        name: &str,
        summary: &str,
        detail: Option<String>,
    ) {
        self.push(
            out,
            Event::Tool {
                uuid: None,
                at,
                cwd: self.cwd.clone(),
                id: id.into(),
                name: name.into(),
                summary: keep_head(summary.trim(), SUMMARY_TEXT),
                detail,
                description: None,
                reads: None,
            },
        );
    }

    /// 殼層命令；透過殼層執行的 apply_patch 改以檔案修改呈現。
    fn shell_call(
        &mut self,
        out: &mut Vec<Event>,
        at: Option<u64>,
        id: &str,
        argv: &Value,
        command: &str,
        description: Option<String>,
    ) -> Call {
        match shell_patch(argv, command) {
            Some(patch) => {
                let edits = self.patch_edits(id, patch);
                self.edit_tools(out, at, &edits);
                Call::Patch(edits)
            }
            None => {
                self.shell_tool(out, at, id, command, description, None);
                Call::Shell
            }
        }
    }

    /// 殼層命令；`description` 是這條命令在做什麼（Codex 沒有像 Claude Code 那樣每條都寫，見呼叫的地方）。
    fn shell_tool(
        &mut self,
        out: &mut Vec<Event>,
        at: Option<u64>,
        id: &str,
        command: &str,
        description: Option<String>,
        reads: Option<Vec<String>>,
    ) {
        let summary = first_line(command);
        self.push(
            out,
            Event::Tool {
                uuid: None,
                at,
                cwd: self.cwd.clone(),
                id: id.into(),
                name: "Bash".into(),
                summary: keep_head(summary.trim(), SUMMARY_TEXT),
                detail: detail(command, BASH_DETAIL),
                description,
                reads,
            },
        );
    }

    fn edit_tools(&mut self, out: &mut Vec<Event>, at: Option<u64>, edits: &[FileEdit]) {
        for edit in edits {
            self.tool(out, at, &edit.id, edit.name, &edit.path, None);
        }
    }

    /// 修補的結果：成功時每個檔案附上差異；失敗時把錯誤放在第一個檔案。
    fn edit_results(
        &mut self,
        out: &mut Vec<Event>,
        at: Option<u64>,
        edits: &[FileEdit],
        ok: bool,
        failure: &str,
    ) {
        for (index, edit) in edits.iter().enumerate() {
            let event = if ok {
                Event::Result {
                    uuid: None,
                    at,
                    id: edit.id.clone(),
                    ok: true,
                    text: None,
                    diff: (!edit.patch.hunks.is_empty()).then(|| edit.patch.hunks.clone()),
                    added: Some(edit.patch.added),
                    removed: Some(edit.patch.removed),
                    truncated: edit.patch.truncated.then_some(true),
                    image: None,
                    images: None,
                }
            } else {
                let text = if index == 0 {
                    keep_head(strip_ansi(failure).trim(), RESULT_TEXT)
                } else {
                    String::new()
                };
                text_result(&edit.id, at, false, &text, false)
            };
            self.push(out, event);
        }
    }

    /// 已由 apply_patch 呼叫呈現、還在等輸出的修補：改用介面紀錄裡的精確差異（含行號），
    /// 傳回 `None`；不是這種情況時原樣交回。
    fn refine(&mut self, id: &str, edits: Vec<FileEdit>) -> Option<Vec<FileEdit>> {
        let Some(Call::Patch(pending)) = self.calls.get_mut(id) else {
            return Some(edits);
        };
        for edit in edits {
            if let Some(target) = pending.iter_mut().find(|target| target.path == edit.path) {
                target.patch = edit.patch;
            }
        }
        None
    }

    /// apply_patch 文字裡的檔案；解析不出檔案時仍保留一個工具事件，讓結果有地方顯示。
    fn patch_edits(&self, id: &str, text: &str) -> Vec<FileEdit> {
        let changes = parse_patch(text);
        if changes.is_empty() {
            return vec![FileEdit {
                id: id.into(),
                name: "Edit",
                path: String::new(),
                patch: cap(Vec::new()),
            }];
        }
        let total = changes.len();
        changes
            .into_iter()
            .enumerate()
            .map(|(index, change)| FileEdit {
                id: part_id(id, index, total),
                name: if change.added { "Write" } else { "Edit" },
                path: self.shown(&change.path, change.moved.as_deref()),
                patch: cap(change.hunks),
            })
            .collect()
    }

    /// FileChange 與 patch_apply_begin 的 `changes`：新版為 `{"type":"update","unified_diff":…}`，
    /// 舊版為 `{"update":{"unified_diff":…}}`；新增與刪除附整份內容。
    fn changes(&self, id: &str, value: &Value) -> Vec<FileEdit> {
        let Some(map) = value.as_object() else {
            return Vec::new();
        };
        let total = map.len();
        map.iter()
            .enumerate()
            .map(|(index, (path, change))| {
                let (kind, body) = match change["type"].as_str() {
                    Some(kind) => (kind, change),
                    None => change
                        .as_object()
                        .and_then(|object| object.iter().next())
                        .map_or(("update", change), |(kind, body)| (kind.as_str(), body)),
                };
                let content = body["content"].as_str().unwrap_or_default();
                let patch = match kind {
                    "add" => created(content),
                    "delete" => cap(deleted(content)),
                    _ => cap(unified_hunks(
                        body["unified_diff"].as_str().unwrap_or_default(),
                    )),
                };
                FileEdit {
                    id: part_id(id, index, total),
                    name: if kind == "add" { "Write" } else { "Edit" },
                    path: self.shown(path, body["move_path"].as_str()),
                    patch,
                }
            })
            .collect()
    }

    fn shown(&self, path: &str, moved: Option<&str>) -> String {
        let cwd = self.cwd.as_deref();
        match moved.filter(|moved| !moved.trim().is_empty()) {
            Some(moved) => format!("{} → {}", relative(path, cwd), relative(moved, cwd)),
            None => relative(path, cwd),
        }
    }
}

impl Parser {
    /// 這一行有圖片（工具輸出的截圖、查看的圖片）：結果帶上這一行的位置與張數，前端顯示縮圖、點開看原圖。
    fn with_images(&self, mut event: Event) -> Event {
        if self.images > 0 {
            if let Event::Result {
                uuid,
                image,
                images,
                ..
            } = &mut event
            {
                *uuid = Some(format!("@{}", self.offset));
                *image = Some(true);
                *images = Some(self.images);
            }
        }
        event
    }
}

impl LineParser for Parser {
    fn retain_full_replies(&mut self) {
        self.full_replies = true;
    }

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        self.line(raw, out);
    }

    fn parse_line_at(&mut self, offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        self.offset = offset;
        self.line(raw, out);
    }

    /// 呼叫與它的輸出、介面紀錄常落在相鄰兩次讀取；預讀前面 256 KiB，跨頁也對得上、不重複。
    fn prime_bytes(&self) -> u64 {
        256 * 1024
    }

    /// 前端沒有更早的狀態時，先送出預讀得到的模型、思考強度與用量。
    fn primed(&mut self, fresh: bool, out: &mut Vec<Event>) {
        if fresh && self.status != Status::default() {
            self.sent = self.status.clone();
            out.push(Event::Status(self.status.clone()));
        }
    }
}

fn short(value: &Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty() && text.len() <= 80)
        .map(String::from)
}

/// 紀錄裡的一張圖片從哪裡讀。
#[derive(Debug, PartialEq, Eq)]
pub enum ImageSource {
    /// `data:image/...;base64,...`（貼上的圖、工具輸出的截圖）。
    Data(String),
    /// CLI 記下的檔案路徑（附加的本機圖片、查看的圖片）。
    File(String),
    /// 從 Tap-Code 上傳到專案 `.tap-code/uploads/` 的圖片（訊息裡放的是相對專案目錄的路徑）。
    Upload(String),
}

/// 一行紀錄裡的圖片，依固定的順序：解析事件時算張數、讀圖片時取第幾張，兩邊一致。
/// 你的訊息：貼上的圖、附加的檔案、上傳的圖；工具輸出：輸出裡的圖；查看圖片：那個檔案。
pub fn line_images(line: &Value) -> Vec<ImageSource> {
    let payload = &line["payload"];
    let mut found = Vec::new();
    let strings = |value: &Value| {
        value
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(String::from)
            .collect::<Vec<_>>()
    };
    match (line["type"].as_str(), payload["type"].as_str()) {
        (Some("event_msg"), Some("user_message")) => {
            found.extend(
                strings(&payload["images"])
                    .into_iter()
                    .filter(|url| url.starts_with("data:"))
                    .map(ImageSource::Data),
            );
            found.extend(
                strings(&payload["local_images"])
                    .into_iter()
                    .map(ImageSource::File),
            );
            uploads(payload["message"].as_str().unwrap_or_default(), &mut found);
        }
        (Some("event_msg"), Some("item_completed")) => {
            let item = &payload["item"];
            match item["type"].as_str() {
                Some("UserMessage") => message_images(&item["content"], &mut found),
                Some("ImageView") => found.extend(
                    item["path"]
                        .as_str()
                        .map(|path| ImageSource::File(path.into())),
                ),
                _ => {}
            }
        }
        (Some("response_item"), Some("message")) if payload["role"] == "user" => {
            message_images(&payload["content"], &mut found)
        }
        (Some("response_item"), Some(kind)) if kind.ends_with("_output") => {
            let output = &payload["output"];
            let parts = output.as_array().or_else(|| output["content"].as_array());
            for part in parts.into_iter().flatten() {
                if part["type"]
                    .as_str()
                    .is_some_and(|kind| kind.contains("image"))
                {
                    found.extend(part_image(part));
                }
            }
        }
        _ => {}
    }
    found
}

/// 訊息內容裡的圖片：圖片片段，以及文字裡上傳的圖。
fn message_images(content: &Value, found: &mut Vec<ImageSource>) {
    for part in content.as_array().into_iter().flatten() {
        match part["type"].as_str() {
            Some("text" | "input_text") => {
                uploads(part["text"].as_str().unwrap_or_default(), found)
            }
            Some(kind) if kind.contains("image") => found.extend(part_image(part)),
            _ => {}
        }
    }
}

/// 一個圖片片段：資料網址（`image_url`、`url`）或檔案路徑（`path`）；網路上的圖不讀。
fn part_image(part: &Value) -> Option<ImageSource> {
    let url = part["image_url"]
        .as_str()
        .or_else(|| part["image_url"]["url"].as_str())
        .or_else(|| part["url"].as_str());
    match (url, part["path"].as_str()) {
        (Some(url), _) if url.starts_with("data:") => Some(ImageSource::Data(url.into())),
        (_, Some(path)) => Some(ImageSource::File(path.into())),
        _ => None,
    }
}

/// 文字裡上傳的圖片路徑（`.tap-code/uploads/…png`，可能帶 `@` 或 `./`）。
fn uploads(text: &str, found: &mut Vec<ImageSource>) {
    for word in text.split_whitespace() {
        if let Some(path) = crate::uploads::image_path(word) {
            found.push(ImageSource::Upload(path.into()));
        }
    }
}

fn uuid(id: &str) -> Option<String> {
    (!id.is_empty()).then(|| id.to_string())
}

fn count(value: &Value) -> u32 {
    value.as_array().map_or(0, |items| items.len() as u32)
}

fn message(value: &Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(String::from)
}

fn detail(text: &str, max: usize) -> Option<String> {
    let text = text.trim();
    (!text.is_empty()).then(|| keep_head(text, max))
}

fn error(at: Option<u64>, text: &str) -> Event {
    Event::Error {
        at,
        text: keep_head(strip_ansi(text).trim(), ERROR_TEXT),
        retry_in_ms: None,
        attempt: None,
        max: None,
    }
}

fn text_result(id: &str, at: Option<u64>, ok: bool, text: &str, image: bool) -> Event {
    Event::Result {
        uuid: None,
        at,
        id: id.into(),
        ok,
        text: (!text.is_empty()).then(|| text.to_string()),
        diff: None,
        added: None,
        removed: None,
        truncated: None,
        image: image.then_some(true),
        images: None,
    }
}

fn shell_tail(output: &str) -> String {
    keep_tail(strip_ansi(output).trim(), BASH_TAIL)
}

/// 一個呼叫修改多個檔案時，每個檔案的工具事件 ID。
fn part_id(id: &str, index: usize, total: usize) -> String {
    if total <= 1 {
        id.into()
    } else {
        format!("{id}#{index}")
    }
}

/// 陣列中的文字（字串或 `{text}`），去除空白項。
/// 思考摘要開頭的粗體標題：「**Running tests**\n\n…」的 Running tests（舊版寫成「**检查** 先看测试」）。
fn thinking_title(text: &str) -> Option<String> {
    let rest = text.trim_start().strip_prefix("**")?;
    let title = rest[..rest.find("**")?].trim();
    (!title.is_empty() && !title.contains('\n')).then(|| keep_head(title, STEP_CHARS))
}

/// Codex 對一條命令的分類（`parsed_cmd`：讀了哪個檔、搜尋什麼、列出哪個資料夾，它終端裡寫的 Read、
/// Search、List）寫成一句「读取 a.ts、b.ts」「搜索 foo · src」。有認不得的（cargo test 這類）就沒有，
/// 跟 Codex 終端一樣只寫命令本身。
fn describe_actions(parsed: &Value) -> Option<String> {
    let actions = parsed.as_array().filter(|actions| !actions.is_empty())?;
    // 相鄰同一種的併成一句：sed -n 讀兩個檔是「读取 a.ts、b.ts」。
    let mut parts: Vec<(&str, Vec<String>)> = Vec::new();
    for action in actions {
        let field = |key: &str| {
            action[key]
                .as_str()
                .map(str::trim)
                .filter(|text| !text.is_empty())
        };
        let (verb, what) = match action["type"].as_str()? {
            "read" => (
                "读取",
                field("name").or_else(|| field("path")).map(String::from),
            ),
            "list_files" => ("列出", field("path").map(String::from)),
            "search" => (
                "搜索",
                match (field("query"), field("path")) {
                    (Some(query), Some(path)) => Some(format!("{query} · {path}")),
                    (query, path) => query.or(path).map(String::from),
                },
            ),
            _ => return None,
        };
        match parts.last_mut() {
            Some((last, items)) if *last == verb => {
                if let Some(what) = what.filter(|what| !items.contains(what)) {
                    items.push(what);
                }
            }
            _ => parts.push((verb, what.into_iter().collect())),
        }
    }
    let text = parts
        .into_iter()
        .map(|(verb, items)| {
            let unit = match verb {
                "读取" => "个文件",
                "列出" => "个目录",
                _ => "处",
            };
            match items.len() {
                // 沒寫是哪個（例如列出目前的資料夾）。
                0 => format!("{verb}文件"),
                1..=3 => format!("{verb} {}", items.join("、")),
                count => format!("{verb} {} 等 {count} {unit}", items[..2].join("、")),
            }
        })
        .collect::<Vec<_>>()
        .join("，");
    Some(keep_head(&text, STEP_CHARS))
}

/// Codex 分類成讀檔的那幾個檔（`parsed_cmd` 裡 `read` 的路徑，在工作目錄內的寫成相對路徑），照命令裡
/// 的先後、同一個只算一次：「详情」的「这一轮读过」用它。沒有讀檔時沒有。
fn read_paths(parsed: &Value, cwd: Option<&str>) -> Option<Vec<String>> {
    let mut paths: Vec<String> = Vec::new();
    for action in parsed.as_array()? {
        if action["type"].as_str() != Some("read") {
            continue;
        }
        let Some(path) = action["path"]
            .as_str()
            .or_else(|| action["name"].as_str())
            .map(str::trim)
            .filter(|path| !path.is_empty())
        else {
            continue;
        };
        let path = relative(path, cwd);
        if !paths.contains(&path) {
            paths.push(path);
        }
    }
    (!paths.is_empty()).then_some(paths)
}

fn texts(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|part| part.as_str().or_else(|| part["text"].as_str()))
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .collect()
}

/// 工具輸出：字串，或 `[{type:input_text,text}|{type:input_image}]` 陣列（第二個值表示含圖片）。
fn output_text(value: &Value) -> (String, bool) {
    match value {
        Value::String(text) => (text.clone(), false),
        Value::Array(parts) => {
            let image = parts.iter().any(|part| {
                part["type"]
                    .as_str()
                    .is_some_and(|kind| kind.contains("image"))
            });
            let text = parts
                .iter()
                .filter_map(|part| part.as_str().or_else(|| part["text"].as_str()))
                .collect::<Vec<_>>()
                .join("\n");
            (text, image)
        }
        Value::Object(_) if !value["content"].is_null() => output_text(&value["content"]),
        Value::Null => (String::new(), false),
        other => (other.to_string(), false),
    }
}

/// 命令輸出的結束碼與內容。舊版為 `{"output":…,"metadata":{"exit_code":…}}`；新版是表頭
/// （`Exit code:`、`Process exited with code`、`Wall time:`…）加上 `Output:` 之後的內容。
/// 結束碼不明（仍在執行或不是這種格式）時第一個值為 `None`。
fn exec_output(text: &str) -> (Option<bool>, String) {
    if text.trim_start().starts_with('{') {
        if let Ok(value) = serde_json::from_str::<Value>(text) {
            if let Some(output) = value["output"].as_str() {
                let code = value["metadata"]["exit_code"]
                    .as_i64()
                    .map(|code| code == 0);
                return (code, output.to_string());
            }
        }
    }
    let mut code = None;
    let mut offset = 0;
    for line in text.split_inclusive('\n').take(12) {
        offset += line.len();
        let line = line.trim_end();
        if line == "Output:" {
            return (code, text[offset..].to_string());
        }
        if let Some(value) = line
            .strip_prefix("Exit code: ")
            .or_else(|| line.strip_prefix("Process exited with code "))
        {
            code = value.trim().parse::<i64>().ok().map(|value| value == 0);
        }
    }
    (code, text.to_string())
}

/// 命令文字：`bash -lc '<命令>'` 只顯示命令本身，其餘參數以殼層引號接起來。
fn command_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(parts) => {
            let argv = parts.iter().filter_map(Value::as_str).collect::<Vec<_>>();
            if let [program, flag, script, ..] = argv.as_slice() {
                let shell = crate::winpath::executable_name(program);
                if matches!(shell, "bash" | "sh" | "zsh" | "dash" | "ksh")
                    && flag.starts_with('-')
                    && flag.ends_with('c')
                {
                    return script.to_string();
                }
            }
            argv.iter()
                .map(|arg| quote(arg))
                .collect::<Vec<_>>()
                .join(" ")
        }
        _ => String::new(),
    }
}

/// 透過殼層呼叫的 apply_patch（`["apply_patch", 修補]` 或 `apply_patch <<'EOF'`）的修補文字。
fn shell_patch<'a>(argv: &'a Value, command: &'a str) -> Option<&'a str> {
    if let Some([program, patch, ..]) = argv.as_array().map(Vec::as_slice) {
        if matches!(program.as_str(), Some("apply_patch" | "applypatch")) {
            return patch.as_str();
        }
    }
    let script = command.trim_start();
    if script.starts_with("apply_patch") || script.starts_with("applypatch") {
        return script.find("*** Begin Patch").map(|start| &script[start..]);
    }
    None
}

fn quote(arg: &str) -> String {
    let plain = !arg.is_empty()
        && arg
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || "-_./=:,+@%".contains(character));
    if plain {
        arg.into()
    } else {
        format!("'{}'", arg.replace('\'', r"'\''"))
    }
}

fn search(action: &Value, query: Option<&str>) -> (&'static str, String) {
    let field = |key: &str| {
        action[key]
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty())
    };
    match action["type"].as_str() {
        Some("open_page" | "openPage" | "find_in_page") => {
            ("WebFetch", field("url").unwrap_or_default().into())
        }
        _ => (
            "WebSearch",
            query
                .map(str::trim)
                .filter(|query| !query.is_empty())
                .or_else(|| field("query"))
                .or_else(|| action["queries"][0].as_str())
                .unwrap_or_default()
                .into(),
        ),
    }
}

/// 擷取 URL 的主機名稱作為缺少 `domain` 欄位時的後備顯示。
fn url_host(url: &str) -> Option<&str> {
    let rest = url
        .trim()
        .strip_prefix("https://")
        .or_else(|| url.trim().strip_prefix("http://"))?;
    let host = rest.split(['/', '?', '#']).next()?.trim();
    (!host.is_empty()).then_some(host)
}

/// 跳脫 Markdown 行內格式與連結標籤字元，避免網頁標題破壞渲染。
fn escape_markdown_inline(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        if matches!(ch, '\\' | '[' | ']' | '*' | '_' | '`' | '#') {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

/// 僅允許 http/https 連結，並對可能破壞 Markdown 連結括號的字元做百分比編碼。
fn safe_markdown_url(url: &str) -> Option<String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("https://") || trimmed.starts_with("http://")) {
        return None;
    }
    let mut out = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        match ch {
            '(' => out.push_str("%28"),
            ')' => out.push_str("%29"),
            ' ' => out.push_str("%20"),
            '\\' => out.push_str("%5C"),
            '[' => out.push_str("%5B"),
            ']' => out.push_str("%5D"),
            '<' => out.push_str("%3C"),
            '>' => out.push_str("%3E"),
            '"' => out.push_str("%22"),
            ch if ch.is_control() => {}
            other => out.push(other),
        }
    }
    (!out.is_empty()).then_some(out)
}

/// 整理 `Extension` 網頁搜尋或開啟網頁的結果清單：回傳原始結果數與展開後顯示的標題、連結與網域清單。
fn format_extension_search_results(results: &Value) -> (usize, String) {
    let Some(list) = results.as_array() else {
        return (0, String::new());
    };
    let count = list.len();
    let mut lines = Vec::new();
    for entry in list {
        let title = entry["title"]
            .as_str()
            .map(|text| text.split_whitespace().collect::<Vec<_>>().join(" "))
            .filter(|text| !text.is_empty())
            .map(|text| escape_markdown_inline(&text));
        let raw_url = entry["url"]
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty());
        let link = raw_url.and_then(safe_markdown_url);
        let domain = entry["domain"]
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .or_else(|| raw_url.and_then(url_host));
        match (title.as_deref(), link.as_deref(), domain) {
            (Some(title), Some(url), Some(domain)) => {
                lines.push(format!("- [{title}]({url}) · {domain}"));
            }
            (Some(title), Some(url), None) => lines.push(format!("- [{title}]({url})")),
            (Some(title), None, Some(domain)) => lines.push(format!("- {title} · {domain}")),
            (Some(title), None, None) => lines.push(format!("- {title}")),
            (None, Some(url), Some(domain)) => lines.push(format!("- [{domain}]({url})")),
            (None, Some(url), None) => lines.push(format!("- {url}")),
            (None, None, Some(domain)) => lines.push(format!("- {domain}")),
            (None, None, None) => {
                if let Some(url) = raw_url {
                    lines.push(format!("- {}", escape_markdown_inline(url)));
                }
            }
        }
    }
    (count, keep_head(&lines.join("\n"), RESULT_TEXT))
}

/// apply_patch 修補中的一個檔案。
struct Change {
    path: String,
    moved: Option<String>,
    added: bool,
    hunks: Vec<Hunk>,
}

/// 解析 apply_patch 的修補文字（`*** Add File:`、`*** Update File:`、`*** Delete File:`、
/// `*** Move to:` 與 `@@` 段落）。修補沒有行號，段落的起始行記為 0；新增檔案從第 1 行起。
fn parse_patch(text: &str) -> Vec<Change> {
    let mut changes: Vec<Change> = Vec::new();
    for line in text.lines() {
        let file = |path: &str, added: bool| Change {
            path: path.trim().into(),
            moved: None,
            added,
            hunks: Vec::new(),
        };
        if let Some(path) = line.strip_prefix("*** Add File: ") {
            changes.push(file(path, true));
        } else if let Some(path) = line
            .strip_prefix("*** Update File: ")
            .or_else(|| line.strip_prefix("*** Delete File: "))
        {
            changes.push(file(path, false));
        } else if let Some(path) = line.strip_prefix("*** Move to: ") {
            if let Some(change) = changes.last_mut() {
                change.moved = Some(path.trim().into());
            }
        } else if line.starts_with("*** End Patch") {
            break;
        } else if line.starts_with("*** ") {
            continue;
        } else if let Some(change) = changes.last_mut() {
            if change.added {
                if let Some(content) = line.strip_prefix('+') {
                    if change.hunks.is_empty() {
                        change.hunks.push(hunk(0, 1));
                    }
                    let hunk = &mut change.hunks[0];
                    hunk.new_lines += 1;
                    hunk.lines.push(format!("+{content}"));
                }
                continue;
            }
            if line.starts_with("@@") {
                change.hunks.push(hunk(0, 0));
                continue;
            }
            let entry = match line.chars().next() {
                Some(' ' | '-' | '+') => line.to_string(),
                None => " ".to_string(),
                _ => continue,
            };
            if change.hunks.is_empty() {
                change.hunks.push(hunk(0, 0));
            }
            let Some(hunk) = change.hunks.last_mut() else {
                continue;
            };
            match entry.as_bytes()[0] {
                b'-' => hunk.old_lines += 1,
                b'+' => hunk.new_lines += 1,
                _ => {
                    hunk.old_lines += 1;
                    hunk.new_lines += 1;
                }
            }
            hunk.lines.push(entry);
        }
    }
    changes
}

fn hunk(old_start: u64, new_start: u64) -> Hunk {
    Hunk {
        old_start,
        old_lines: 0,
        new_start,
        new_lines: 0,
        lines: Vec::new(),
    }
}

/// 統一差異格式（`@@ -a,b +c,d @@` 段落）；依段落宣告的行數收行，檔頭與其他行略過。
fn unified_hunks(text: &str) -> Vec<Hunk> {
    let mut hunks: Vec<Hunk> = Vec::new();
    let (mut old, mut new) = (0u64, 0u64);
    for line in text.lines() {
        if let Some(header) = line.strip_prefix("@@") {
            let ranges = hunk_header(header);
            let (old_start, old_lines, new_start, new_lines) = ranges.unwrap_or((0, 0, 0, 0));
            (old, new) = match ranges {
                Some(_) => (old_lines, new_lines),
                None => (u64::MAX, u64::MAX),
            };
            hunks.push(Hunk {
                old_start,
                old_lines,
                new_start,
                new_lines,
                lines: Vec::new(),
            });
            continue;
        }
        let Some(hunk) = hunks.last_mut().filter(|_| old > 0 || new > 0) else {
            continue;
        };
        match line.as_bytes().first() {
            Some(b'-') => old = old.saturating_sub(1),
            Some(b'+') => new = new.saturating_sub(1),
            Some(b' ') | None => {
                old = old.saturating_sub(1);
                new = new.saturating_sub(1);
            }
            _ => continue,
        }
        hunk.lines.push(if line.is_empty() {
            " ".into()
        } else {
            line.into()
        });
    }
    hunks
}

/// ` -12,3 +12,4 @@ …` 的起始行與行數；省略行數時為 1。
fn hunk_header(header: &str) -> Option<(u64, u64, u64, u64)> {
    let mut parts = header.split_whitespace();
    let range = |text: &str| -> Option<(u64, u64)> {
        match text.split_once(',') {
            Some((start, lines)) => Some((start.parse().ok()?, lines.parse().ok()?)),
            None => Some((text.parse().ok()?, 1)),
        }
    };
    let (old_start, old_lines) = range(parts.next()?.strip_prefix('-')?)?;
    let (new_start, new_lines) = range(parts.next()?.strip_prefix('+')?)?;
    Some((old_start, old_lines, new_start, new_lines))
}

/// 刪除的檔案：整份內容成為一段刪除。
fn deleted(content: &str) -> Vec<Hunk> {
    let mut lines = content.split('\n').collect::<Vec<_>>();
    if content.is_empty() || content.ends_with('\n') {
        lines.pop();
    }
    if lines.is_empty() {
        return Vec::new();
    }
    vec![Hunk {
        old_start: 1,
        old_lines: lines.len() as u64,
        new_start: 0,
        new_lines: 0,
        lines: lines
            .iter()
            .map(|line| format!("-{}", line.strip_suffix('\r').unwrap_or(line)))
            .collect(),
    }]
}

/// 差異最多保留 300 行（每行 2000 字元），增刪行數以完整差異計算；與 Claude Code 的規則相同。
fn cap(hunks: Vec<Hunk>) -> Patch {
    let mut patch = Patch {
        hunks: Vec::new(),
        added: 0,
        removed: 0,
        truncated: false,
    };
    let mut budget = DIFF_LINES;
    for mut hunk in hunks {
        patch.added += hunk
            .lines
            .iter()
            .filter(|line| line.starts_with('+'))
            .count() as u64;
        patch.removed += hunk
            .lines
            .iter()
            .filter(|line| line.starts_with('-'))
            .count() as u64;
        if hunk.lines.len() > budget {
            patch.truncated = true;
        }
        let kept = hunk.lines.len().min(budget);
        budget -= kept;
        if kept == 0 && !hunk.lines.is_empty() {
            continue;
        }
        hunk.lines.truncate(kept);
        for line in &mut hunk.lines {
            if line.chars().nth(DIFF_LINE_CHARS).is_some() {
                *line = keep_head(line, DIFF_LINE_CHARS);
            }
        }
        patch.hunks.push(hunk);
    }
    patch
}

/// 方案額度：`rate_limits.primary`／`secondary`（`used_percent`、`window_minutes`、`resets_at`）。
/// 較早的版本以 `resets_in_seconds` 表示距離重設的秒數（依該行時間換算），更早的版本把欄位攤平成
/// `primary_used_percent` 等。只採用 Codex 主要額度（`limit_id` 為 `codex` 或未提供）。
fn rate_limits(value: &Value, observed_ms: Option<u64>) -> Vec<Limit> {
    if !value.is_object() || value["limit_id"].as_str().is_some_and(|id| id != "codex") {
        return Vec::new();
    }
    let mut limits = Vec::new();
    for slot in ["primary", "secondary"] {
        let window = &value[slot];
        let (used, minutes, resets_at, resets_in) = if window.is_object() {
            (
                &window["used_percent"],
                &window["window_minutes"],
                &window["resets_at"],
                &window["resets_in_seconds"],
            )
        } else {
            (
                &value[format!("{slot}_used_percent").as_str()],
                &value[format!("{slot}_window_minutes").as_str()],
                &Value::Null,
                &value[format!("{slot}_resets_in_seconds").as_str()],
            )
        };
        let Some(used) = used.as_f64().filter(|used| used.is_finite()) else {
            continue;
        };
        let window_minutes = number(minutes);
        let resets_at = epoch_seconds(resets_at).or_else(|| {
            let seconds = resets_in
                .as_f64()
                .filter(|seconds| seconds.is_finite() && *seconds >= 0.0)?;
            Some(observed_ms? / 1000 + seconds.round() as u64)
        });
        limits.push(Limit {
            kind: match window_minutes {
                Some(295..=305) => "five_hour".into(),
                Some(10_050..=10_110) => "seven_day".into(),
                _ => slot.into(),
            },
            used_percent: used.clamp(0.0, 100.0),
            resets_at,
            window_minutes,
        });
    }
    limits.sort_by_key(|limit| limit.window_minutes.unwrap_or(u64::MAX));
    limits
}

/// Unix 秒；毫秒值換算成秒。
fn epoch_seconds(value: &Value) -> Option<u64> {
    let raw = value.as_f64().filter(|raw| raw.is_finite() && *raw > 0.0)?;
    Some(if raw > 1e12 { raw / 1000.0 } else { raw }.round() as u64)
}

/// Unix 毫秒；秒值換算成毫秒。
fn epoch_ms(value: &Value) -> Option<u64> {
    let raw = number(value)?;
    Some(if raw < 100_000_000_000 {
        raw * 1000
    } else {
        raw
    })
}

/// Codex 的 service_tier 對應的速度：priority（/fast 開著，設定檔寫 fast）是快速，其他（default、flex）是標準。
fn speed_of(tier: &str) -> String {
    let tier = tier.to_ascii_lowercase();
    if tier == "priority" || tier.contains("fast") {
        "fast".into()
    } else {
        "standard".into()
    }
}

/// 模型的顯示名稱：gpt-5.1-codex-max → GPT-5.1-Codex-Max；其他命名原樣保留。
/// 對應 Codex 權限選單的名稱：完全訪問、自動審查、唯讀；其餘照審批策略（on-request 等）。
fn permission_mode(
    approval: Option<&str>,
    sandbox: Option<&str>,
    reviewer: Option<&str>,
) -> Option<String> {
    let mode = match (sandbox, reviewer) {
        (Some("danger-full-access"), _) => "full-access",
        (_, Some("auto_review")) => "auto-review",
        (Some("read-only"), _) => "read-only",
        _ => approval?,
    };
    Some(mode.to_string())
}

/// 新版的設定事件只寫 permission_profile：disabled 是完全訪問；managed 看有沒有可寫的路徑。
fn profile_sandbox(profile: &Value) -> Option<String> {
    let sandbox = match profile["type"].as_str()? {
        "disabled" => "danger-full-access",
        "managed" => {
            let entries = profile["file_system"]["entries"].as_array()?;
            if entries.iter().any(|entry| entry["access"] == "write") {
                "workspace-write"
            } else {
                "read-only"
            }
        }
        _ => return None,
    };
    Some(sandbox.to_string())
}

/// 模型的顯示名稱（跟 Codex 自己的寫法一樣）：gpt-5.1-codex-max → GPT-5.1-Codex-Max。經自訂供應者
/// 轉送的（`sub2/gpt-6.1-sol`）去掉前面的路由。
fn model_name(model: &str) -> String {
    let model = crate::pricing::bare_model(model);
    let Some(rest) = model.strip_prefix("gpt-") else {
        return model.into();
    };
    let parts = rest.split('-').map(|part| {
        let mut characters = part.chars();
        match characters.next() {
            Some(first) if first.is_ascii_alphabetic() => {
                first.to_ascii_uppercase().to_string() + characters.as_str()
            }
            _ => part.to_string(),
        }
    });
    std::iter::once("GPT".to_string())
        .chain(parts)
        .collect::<Vec<_>>()
        .join("-")
}

/// `rollout-<時間>-<uuid>.jsonl` 檔名裡的對話 ID。
pub fn rollout_id(name: &str) -> Option<String> {
    let stem = name.strip_prefix("rollout-")?.strip_suffix(".jsonl")?;
    let split = stem.len().checked_sub(36)?;
    if !stem.get(..split)?.ends_with('-') {
        return None;
    }
    session_uuid(stem.get(split..)?)
}

/// 依名稱由新到舊走訪 rollout（`YYYY/MM/DD` 最多 `depth` 層子目錄）；回呼傳回 false 時停止。
fn walk(directory: &Path, depth: usize, each: &mut dyn FnMut(PathBuf, String) -> bool) -> bool {
    let Ok(entries) = fs::read_dir(directory) else {
        return true;
    };
    let mut entries = entries.flatten().collect::<Vec<_>>();
    entries.sort_by_key(|entry| std::cmp::Reverse(entry.file_name()));
    for entry in entries {
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            if depth > 0 && !walk(&path, depth - 1, each) {
                return false;
            }
        } else if let Some(id) = entry.file_name().to_str().and_then(rollout_id) {
            if !each(path, id) {
                return false;
            }
        }
    }
    true
}

/// `sessions/` 底下的所有 rollout（檔案路徑與對話 ID），由新到舊。
pub(crate) fn rollouts(codex_home: &Path) -> Vec<(PathBuf, String)> {
    let mut found = Vec::new();
    walk(&codex_home.join("sessions"), 4, &mut |path, id| {
        found.push((path, id));
        true
    });
    found
}

/// 最後一輪的執行活動狀態：是否仍在進行，以及是否正處於串流重連中。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TurnActivity {
    pub running: Option<bool>,
    pub reconnecting: Option<CliReconnecting>,
    /// 最近一筆 rollout `stream_error` 重連紀錄的時間戳（毫秒），供備援逾時清除判斷。
    pub reconnecting_at: Option<u64>,
}

/// 解析 Codex 重連提示訊息（例如 `Reconnecting... 2/5`、`Reconnecting... waiting for network`、
/// `Server is busy, reconnecting 2/5`、`Reconnecting to server…`）。
/// 嚴格比對訊息開頭（忽略前後空白與大小寫），避免一般錯誤詳情中夾帶 `reconnecting` 字樣誤判。
pub fn parse_reconnecting(text: &str) -> Option<CliReconnecting> {
    let lower = text.trim().to_ascii_lowercase();
    let after = lower
        .strip_prefix("reconnecting")
        .or_else(|| lower.strip_prefix("server is busy, reconnecting"))?;
    // 略過省略號、空白、冒號或左括號，只取緊接其後的 `<正整數>/<正整數>`，避免誤抓括號內錯誤詳情的數字或日期。
    let trimmed = after.trim_start_matches(|ch: char| {
        ch.is_ascii_whitespace() || matches!(ch, '.' | ':' | '(' | '…')
    });
    let (attempt, max_attempts) = parse_retry_ratio(trimmed)
        .map(|(a, m)| (Some(a), Some(m)))
        .unwrap_or((None, None));
    Some(CliReconnecting {
        attempt,
        max_attempts,
    })
}

/// 解析字串開頭的 `<正整數>/<正整數>`（後接結尾或分隔符）。
fn parse_retry_ratio(text: &str) -> Option<(u32, u32)> {
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i == 0 || i >= bytes.len() || bytes[i] != b'/' {
        return None;
    }
    let attempt: u32 = text[..i].parse().ok()?;
    let start_max = i + 1;
    let mut j = start_max;
    while j < bytes.len() && bytes[j].is_ascii_digit() {
        j += 1;
    }
    if j == start_max {
        return None;
    }
    if let Some(next) = text[j..].chars().next() {
        if next.is_alphanumeric() || next == '/' {
            return None;
        }
    }
    let max_attempts: u32 = text[start_max..j].parse().ok()?;
    if attempt == 0 || max_attempts == 0 {
        return None;
    }
    Some((attempt, max_attempts))
}

/// 依對話 ID 找出 rollout：先找 `sessions/**/rollout-*-<id>.jsonl`，再找 `archived_sessions/`；
/// 找到後記在記憶體，檔案被移走時重新尋找。ID 必須是 UUID。
/// 最後一輪是否仍在進行，以及是否正處於串流重連中（備援路徑；Codex 0.177.3 已不持久化 `stream_error`
/// 至 rollout，即時重連改以終端畫面判讀為主，此處保留相容舊版或未來寫入的紀錄）。
/// 只看檔尾；長回合的開始標記可能已在視窗之外，工具呼叫與輸出也是回合仍在執行的證據。
/// 結構裡的 `"type":"…"` 不會出現在字串值裡（值裡的引號都經過跳脫），可以直接比對位元組。
pub fn turn_activity(path: &Path) -> TurnActivity {
    // 每秒都會問：檔案沒變長就沿用上次的判斷。
    static SEEN: OnceLock<Mutex<HashMap<PathBuf, (u64, TurnActivity)>>> = OnceLock::new();
    const TAIL: u64 = 512 * 1024;
    let Ok(mut file) = File::open(path) else {
        return TurnActivity::default();
    };
    let Ok(len) = file.metadata().map(|meta| meta.len()) else {
        return TurnActivity::default();
    };
    let seen = SEEN.get_or_init(Default::default);
    if let Some((size, activity)) = seen.lock().unwrap().get(path) {
        if *size == len {
            return activity.clone();
        }
    }
    let Some(activity) = (|| -> Option<TurnActivity> {
        file.seek(SeekFrom::Start(len.saturating_sub(TAIL))).ok()?;
        let mut tail = Vec::new();
        Read::by_ref(&mut file)
            .take(TAIL)
            .read_to_end(&mut tail)
            .ok()?;
        // 決定回合是否進行中的標記；確認重連狀態後只比對這五種，避免整行解析大型工具輸出。
        const RUNNING_MARKS: &[&[u8]] = &[
            br#""type":"task_started""#,
            br#""type":"task_complete""#,
            br#""type":"turn_aborted""#,
            br#""type":"function_call""#,
            br#""type":"function_call_output""#,
        ];
        // 僅在尚未確認重連狀態前檢查的進度與重連標記。
        const PROGRESS_MARKS: &[&[u8]] = &[
            br#""type":"stream_error""#,
            br#""type":"error""#,
            br#""type":"agent_message""#,
            br#""type":"agent_reasoning""#,
            br#""type":"exec_command_begin""#,
            br#""type":"exec_command_end""#,
            br#""type":"patch_apply_begin""#,
            br#""type":"patch_apply_end""#,
            br#""type":"item_started""#,
            br#""type":"item_completed""#,
            br#""type":"raw_response_completed""#,
            br#""type":"token_count""#,
            br#""type":"plan_update""#,
            br#""type":"custom_tool_call""#,
            br#""type":"custom_tool_call_output""#,
            br#""type":"local_shell_call""#,
            br#""type":"local_shell_call_output""#,
            br#""type":"tool_search_call""#,
            br#""type":"tool_search_output""#,
            br#""type":"web_search_call""#,
            br#""type":"reasoning""#,
            br#""type":"message""#,
        ];
        let mut reconnecting: Option<CliReconnecting> = None;
        let mut reconnecting_at: Option<u64> = None;
        let mut reconnecting_decided = false;
        let mut running: Option<bool> = None;
        for line in tail.rsplit(|byte| *byte == b'\n') {
            let matches_running = RUNNING_MARKS
                .iter()
                .any(|mark| memchr::memmem::find(line, mark).is_some());
            if !matches_running
                && (reconnecting_decided
                    || !PROGRESS_MARKS
                        .iter()
                        .any(|mark| memchr::memmem::find(line, mark).is_some()))
            {
                continue;
            }
            let Ok(record) = serde_json::from_slice::<Value>(line) else {
                continue;
            };
            let Some(outer) = record["type"].as_str() else {
                continue;
            };
            let Some(inner) = record["payload"]["type"].as_str() else {
                continue;
            };
            match (outer, inner) {
                ("event_msg", "task_complete" | "turn_aborted") => {
                    return Some(TurnActivity {
                        running: Some(false),
                        reconnecting: None,
                        reconnecting_at: None,
                    });
                }
                ("event_msg", "stream_error") => {
                    if !reconnecting_decided {
                        reconnecting = record["payload"]["message"]
                            .as_str()
                            .and_then(parse_reconnecting);
                        if reconnecting.is_some() {
                            reconnecting_at =
                                record["timestamp"].as_str().and_then(parse_timestamp);
                        }
                        reconnecting_decided = true;
                    }
                }
                ("event_msg", "task_started")
                | ("response_item", "function_call" | "function_call_output") => {
                    running = Some(true);
                    break;
                }
                (
                    "event_msg",
                    "agent_message"
                    | "agent_reasoning"
                    | "exec_command_begin"
                    | "exec_command_end"
                    | "patch_apply_begin"
                    | "patch_apply_end"
                    | "item_started"
                    | "item_completed"
                    | "raw_response_completed"
                    | "token_count"
                    | "plan_update"
                    | "error",
                )
                | (
                    "response_item",
                    "custom_tool_call"
                    | "custom_tool_call_output"
                    | "local_shell_call"
                    | "local_shell_call_output"
                    | "tool_search_call"
                    | "tool_search_output"
                    | "web_search_call"
                    | "reasoning",
                ) => {
                    reconnecting_decided = true;
                }
                ("response_item", "message")
                    if record["payload"]["role"].as_str() == Some("assistant") =>
                {
                    reconnecting_decided = true;
                }
                _ => {}
            }
        }
        // 長回合把開始標記擠出檔尾時，若最新進度是正在重連，仍視為回合進行中。
        if running.is_none() && reconnecting.is_some() {
            running = Some(true);
        }
        Some(TurnActivity {
            running,
            reconnecting,
            reconnecting_at,
        })
    })() else {
        return TurnActivity::default();
    };
    let mut seen = seen.lock().unwrap();
    if seen.len() > 64 {
        seen.clear();
    }
    seen.insert(path.to_path_buf(), (len, activity.clone()));
    activity
}

/// 最後一輪是否仍在進行。
pub fn turn_running(path: &Path) -> Option<bool> {
    turn_activity(path).running
}

/// 這份紀錄最後一次記下的方案額度（背景的額度提醒用，見 quota.rs）：從檔尾往前找最後一個帶
/// `rate_limits` 的 token_count，傳回那一行的時間（毫秒）與額度。只讀檔尾的一段。
pub fn latest_limits(path: &Path) -> Option<(u64, Vec<Limit>)> {
    const TAIL: u64 = 512 * 1024;
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(size.saturating_sub(TAIL))).ok()?;
    let mut bytes = Vec::new();
    file.take(TAIL).read_to_end(&mut bytes).ok()?;
    for line in bytes.rsplit(|&byte| byte == b'\n') {
        if memchr::memmem::find(line, b"\"rate_limits\"").is_none() {
            continue;
        }
        let Ok(value) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        let payload = &value["payload"];
        if payload["type"].as_str() != Some("token_count") {
            continue;
        }
        let at = value["timestamp"].as_str().and_then(parse_timestamp);
        let limits = rate_limits(&payload["rate_limits"], at);
        if !limits.is_empty() {
            return Some((at.unwrap_or_else(crate::storage::now), limits));
        }
    }
    None
}

pub fn locate(codex_home: &Path, id: &str) -> Option<PathBuf> {
    static FOUND: OnceLock<Mutex<HashMap<(PathBuf, String), PathBuf>>> = OnceLock::new();
    let id = session_uuid(id)?;
    let cache = FOUND.get_or_init(Default::default);
    let key = (codex_home.to_path_buf(), id.clone());
    if let Some(path) = cache
        .lock()
        .unwrap()
        .get(&key)
        .filter(|path| path.is_file())
    {
        return Some(path.clone());
    }
    let mut found = None;
    for (root, depth) in [("sessions", 4), ("archived_sessions", 1)] {
        walk(&codex_home.join(root), depth, &mut |path, candidate| {
            if candidate == id {
                found = Some(path);
                return false;
            }
            true
        });
        if found.is_some() {
            break;
        }
    }
    let found = found?;
    let mut paths = cache.lock().unwrap();
    if paths.len() >= 1024 {
        paths.clear();
    }
    paths.insert(key, found.clone());
    Some(found)
}

const FIRST_LINE_LIMIT: u64 = 1024 * 1024;

/// rollout 第一行的 session_meta（payload）；首行尚未寫完、不是 session_meta 或超過 1 MiB 時為 `None`。
pub(crate) fn session_meta(path: &Path) -> Option<Value> {
    let file = File::open(path).ok()?;
    let mut line = Vec::new();
    BufReader::new(file.take(FIRST_LINE_LIMIT + 1))
        .read_until(b'\n', &mut line)
        .ok()?;
    if !line.ends_with(b"\n") {
        return None;
    }
    let value = serde_json::from_slice::<Value>(&line).ok()?;
    (value["type"].as_str() == Some("session_meta")).then(|| value["payload"].clone())
}

/// 子代理、審查等不是使用者自己開啟的執行緒。
pub(crate) fn side_thread(meta: &Value) -> bool {
    meta["source"].get("subagent").is_some()
        || matches!(
            meta["thread_source"].as_str(),
            Some("subagent" | "guardian_review")
        )
}

/// 子命令 `resume <uuid>` 指定的對話 ID；`resume --last`、互動選單或其他子命令為 `None`。
pub fn resume_id(args: &[String]) -> Option<String> {
    let mut positionals = positionals(args);
    if positionals.next()? != "resume" {
        return None;
    }
    // `--last` 會改為恢復最近一次對話，之後的位置參數是提示詞。
    if args.iter().any(|arg| arg == "--last") {
        return None;
    }
    session_uuid(positionals.next()?)
}

/// config.toml 裡的簡單字串設定：最上層的 `key = "value"` 記成 `key`，表格底下的記成
/// `表格.key`（例如 `profiles.fast.model`）。只為了在第一輪之前顯示 Codex 會用的模型與權限，
/// 不是完整的 TOML 解析：陣列、行內表格、多行字串都略過。
fn config_values(text: &str) -> HashMap<String, String> {
    let mut values = HashMap::new();
    let mut section = String::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            section = line
                .trim_matches(|c| c == '[' || c == ']')
                .trim()
                .to_string();
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim().trim_matches('"');
        let value = value.trim();
        let quoted = |quote: char| {
            value
                .strip_prefix(quote)
                .and_then(|rest| rest.split_once(quote))
                .map(|(inner, _)| inner)
        };
        let Some(value) = quoted('"').or_else(|| quoted('\'')).or_else(|| {
            let bare = value.split('#').next().unwrap_or_default().trim();
            (!bare.is_empty()
                && bare
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)))
            .then_some(bare)
        }) else {
            continue;
        };
        let name = if section.is_empty() {
            key.to_string()
        } else {
            format!("{section}.{key}")
        };
        values.insert(name, value.to_string());
    }
    values
}

/// Codex 用的模型供應者：啟動參數的 `-c model_provider=…`，否則 config.toml（含選定的 profile）的；
/// 沒設定（照預設的 OpenAI）時是 `None`。設定 → Agent 的狀態照它寫「用哪個供應者」：自訂的供應者
/// 自己帶金鑰，`codex login status` 說沒登入也照樣能用。
pub fn provider(codex_home: &Path, args: &[String]) -> Option<String> {
    let config =
        config_values(&std::fs::read_to_string(codex_home.join("config.toml")).unwrap_or_default());
    let mut chosen = None;
    let mut profile = None;
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        let (flag, inline) = match arg.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_string())),
            _ => (arg, None),
        };
        let mut value = || {
            inline.clone().or_else(|| {
                index += 1;
                args.get(index).cloned()
            })
        };
        match flag {
            "-p" | "--profile" => profile = value(),
            "-c" | "--config" => {
                if let Some((key, setting)) =
                    value().as_deref().and_then(|pair| pair.split_once('='))
                {
                    if key.trim() == "model_provider" {
                        chosen = Some(
                            setting
                                .trim()
                                .trim_matches(|c| c == '"' || c == '\'')
                                .to_string(),
                        );
                    }
                }
            }
            _ => {}
        }
        index += 1;
    }
    let profile = profile.or_else(|| config.get("profile").cloned());
    chosen
        .or_else(|| {
            profile.as_ref().and_then(|name| {
                config
                    .get(&format!("profiles.{name}.model_provider"))
                    .cloned()
            })
        })
        .or_else(|| config.get("model_provider").cloned())
        .filter(|provider| !provider.is_empty() && provider != "openai")
}

/// 還沒開始第一輪（Codex 還沒寫紀錄）的新會話會用的設定：`config.toml` 的預設值（含選定的
/// profile），再套上啟動參數（`-m`、`-p`、`-c key=value`、`-s`、`-a`、`--full-auto`、
/// `--dangerously-bypass-approvals-and-sandbox`）。只讀；什麼都讀不到時傳回 `None`。
pub fn defaults(codex_home: &Path, args: &[String]) -> Option<Status> {
    let config =
        config_values(&std::fs::read_to_string(codex_home.join("config.toml")).unwrap_or_default());
    let (mut model, mut profile, mut sandbox, mut approval) = (None, None, None, None);
    let mut reviewer = None;
    let mut overrides = HashMap::new();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        // `--flag=value` 與 `--flag value` 兩種寫法。
        let (flag, inline) = match arg.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_string())),
            _ => (arg, None),
        };
        let mut value = || {
            inline.clone().or_else(|| {
                index += 1;
                args.get(index).cloned()
            })
        };
        match flag {
            "-m" | "--model" => model = value(),
            "-p" | "--profile" => profile = value(),
            "-s" | "--sandbox" => sandbox = value(),
            "-a" | "--ask-for-approval" => approval = value(),
            "-c" | "--config" => {
                if let Some((key, setting)) =
                    value().as_deref().and_then(|pair| pair.split_once('='))
                {
                    let setting = setting.trim().trim_matches(|c| c == '"' || c == '\'');
                    overrides.insert(key.trim().to_string(), setting.to_string());
                }
            }
            "--full-auto" => {
                sandbox = Some("workspace-write".to_string());
                approval = Some("on-request".to_string());
            }
            // Approve for me：自動審查加 workspace-write。
            "--approve-for-me" => {
                sandbox = Some("workspace-write".to_string());
                approval = Some("on-request".to_string());
                reviewer = Some("auto_review".to_string());
            }
            "--dangerously-bypass-approvals-and-sandbox" | "--yolo" => {
                sandbox = Some("danger-full-access".to_string());
                approval = Some("never".to_string());
            }
            _ => {}
        }
        index += 1;
    }
    let profile = profile
        .or_else(|| overrides.get("profile").cloned())
        .or_else(|| config.get("profile").cloned());
    let setting = |key: &str| {
        overrides
            .get(key)
            .or_else(|| {
                profile
                    .as_ref()
                    .and_then(|name| config.get(&format!("profiles.{name}.{key}")))
            })
            .or_else(|| config.get(key))
            .cloned()
    };
    let model = model.or_else(|| setting("model"));
    let effort = setting("model_reasoning_effort");
    let sandbox = sandbox.or_else(|| setting("sandbox_mode"));
    let approval = approval.or_else(|| setting("approval_policy"));
    let reviewer = reviewer.or_else(|| setting("approvals_reviewer"));
    let speed = setting("service_tier").map(|tier| speed_of(&tier));
    if model.is_none()
        && effort.is_none()
        && sandbox.is_none()
        && approval.is_none()
        && speed.is_none()
    {
        return None;
    }
    Some(Status {
        model_name: model.as_deref().map(model_name),
        model,
        effort,
        permission_mode: permission_mode(
            approval.as_deref(),
            sandbox.as_deref(),
            reviewer.as_deref(),
        ),
        speed,
        ..Status::default()
    })
}

/// `codex resume --last`（可帶 `--all`）時，依 Codex 自己的索引找出它會恢復的對話：
/// Codex 在 `$CODEX_HOME/state_*.sqlite` 的 `threads` 表記錄每段對話；`--last` 恢復目前目錄裡
/// 最近一段互動對話（`--all` 不限目錄；子代理與非互動執行不算）。只讀，查不到就回傳 `None`。
/// Codex 開始寫紀錄後，`open_rollout` 會從它實際開著的檔案再確認一次。
pub fn last_thread(codex_home: &Path, args: &[String], cwd: &str) -> Option<String> {
    let mut positionals = positionals(args);
    if positionals.next()? != "resume" || !args.iter().any(|arg| arg == "--last") {
        return None;
    }
    let all = args.iter().any(|arg| arg == "--all");
    let database = std::fs::read_dir(codex_home)
        .ok()?
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("state_") && name.ends_with(".sqlite"))
        })
        .max_by_key(|path| {
            path.file_stem()
                .and_then(|stem| stem.to_str())
                .and_then(|stem| stem.trim_start_matches("state_").parse::<u32>().ok())
                .unwrap_or(0)
        })?;
    let connection = rusqlite::Connection::open_with_flags(
        &database,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = connection.busy_timeout(std::time::Duration::from_millis(500));
    let filter = if all { "" } else { "AND cwd = ?1" };
    // 新版有 recency_at_ms／updated_at_ms；舊版只有 updated_at，依序嘗試。
    for order in [
        "COALESCE(recency_at_ms, updated_at_ms, updated_at * 1000)",
        "updated_at",
    ] {
        let sql = format!(
            "SELECT id FROM threads WHERE archived = 0 AND source IN ('cli', 'vscode') {filter}              ORDER BY {order} DESC LIMIT 1"
        );
        let Ok(mut statement) = connection.prepare(&sql) else {
            continue;
        };
        let found = if all {
            statement.query_row([], |row| row.get::<_, String>(0))
        } else {
            statement.query_row([cwd], |row| row.get::<_, String>(0))
        };
        return found.ok().and_then(|id| session_uuid(&id));
    }
    None
}

/// 位置參數（跳過選項與選項的值），遇到 `--` 為止。
fn positionals(args: &[String]) -> impl Iterator<Item = &str> {
    let mut index = 0;
    std::iter::from_fn(move || {
        while index < args.len() {
            let arg = args[index].as_str();
            index += 1;
            if arg == "--" {
                index = args.len();
                return None;
            }
            if arg.len() > 1 && arg.starts_with('-') {
                if VALUE_FLAGS.contains(&arg) {
                    index += 1;
                }
                continue;
            }
            return Some(arg);
        }
        None
    })
}

const OPEN_ROLLOUT_CACHE_LIMIT: usize = 512;
const KNOWN_ROLLOUT_META_LIMIT: usize = 64;
const UNREADABLE_HEAD_CACHE_LIMIT: usize = 256;

#[derive(Clone)]
struct CachedRollout {
    raw_home: PathBuf,
    roots: Vec<PathBuf>,
    child_pid: u32,
    path: PathBuf,
    id: String,
    /// 已讀到完整首行並確認是否為使用者自身執行緒（非子代理或審查），避免同程序並存多份 rollout 時重複開檔。
    known_own: HashMap<PathBuf, bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum FirstLineOutcome {
    /// 已讀到完整首行（含 `\n`）：`true` 為主對話，`false` 為子代理或自動審查。
    Complete { own: bool },
    /// 首行尚未寫完、空檔或已損壞：本次不寫入確定快取，亦不據此切換對話。
    Unreadable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum UnreadableHead {
    /// 首行尚未出現 `\n` 且未達 1 MiB：檔案長度與檔案識別碼未變時不重讀位元組，長大後再重新判斷。
    Incomplete {
        observed_len: u64,
        file_id: Option<(u64, u128)>,
    },
    /// 首行已確定損壞（已出現 `\n` 但非有效紀錄，或前 1 MiB 內無 `\n`）：
    /// 後續往檔尾附加內容不會改變首行，僅在檔案被截短至 `< checked_len` 或換成新檔案時才重讀。
    Corrupt {
        checked_len: u64,
        file_id: Option<(u64, u128)>,
    },
}

fn open_rollout_cache() -> &'static Mutex<HashMap<u32, CachedRollout>> {
    static CACHE: OnceLock<Mutex<HashMap<u32, CachedRollout>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn unreadable_rollout_heads() -> &'static Mutex<HashMap<PathBuf, UnreadableHead>> {
    static HEADS: OnceLock<Mutex<HashMap<PathBuf, UnreadableHead>>> = OnceLock::new();
    HEADS.get_or_init(Default::default)
}

fn rollout_file_id(path: &Path, meta: &fs::Metadata) -> Option<(u64, u128)> {
    #[cfg(unix)]
    {
        let _ = path;
        use std::os::unix::fs::MetadataExt;
        Some((meta.dev(), u128::from(meta.ino())))
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        File::open(path)
            .ok()
            .and_then(|file| crate::system::access::file_handle_id(&file))
    }
}

fn remember_unreadable_head(path: &Path, head: UnreadableHead) {
    let mut guard = unreadable_rollout_heads().lock().unwrap();
    if guard.len() >= UNREADABLE_HEAD_CACHE_LIMIT && !guard.contains_key(path) {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), head);
}

#[cfg(test)]
fn first_line_bytes_read_map() -> &'static Mutex<HashMap<PathBuf, u64>> {
    static BYTES: OnceLock<Mutex<HashMap<PathBuf, u64>>> = OnceLock::new();
    BYTES.get_or_init(Default::default)
}

#[cfg(test)]
fn first_line_bytes_read(path: &Path) -> u64 {
    first_line_bytes_read_map()
        .lock()
        .unwrap()
        .get(path)
        .copied()
        .unwrap_or(0)
}

fn inspect_first_line(path: &Path) -> FirstLineOutcome {
    let Ok(meta) = fs::metadata(path) else {
        return FirstLineOutcome::Unreadable;
    };
    let len = meta.len();
    let file_id = rollout_file_id(path, &meta);
    if let Some(prev) = unreadable_rollout_heads()
        .lock()
        .unwrap()
        .get(path)
        .copied()
    {
        match prev {
            UnreadableHead::Incomplete {
                observed_len,
                file_id: prev_id,
            } if len == observed_len && file_id == prev_id => {
                return FirstLineOutcome::Unreadable;
            }
            UnreadableHead::Corrupt {
                checked_len,
                file_id: prev_id,
            } if len >= checked_len && file_id == prev_id => {
                return FirstLineOutcome::Unreadable;
            }
            _ => {}
        }
    }
    if len == 0 {
        remember_unreadable_head(
            path,
            UnreadableHead::Incomplete {
                observed_len: 0,
                file_id,
            },
        );
        return FirstLineOutcome::Unreadable;
    }
    let Ok(file) = File::open(path) else {
        return FirstLineOutcome::Unreadable;
    };
    let mut line = Vec::new();
    if BufReader::with_capacity(8 * 1024, file.take(FIRST_LINE_LIMIT + 1))
        .read_until(b'\n', &mut line)
        .is_err()
    {
        return FirstLineOutcome::Unreadable;
    }
    #[cfg(test)]
    {
        *first_line_bytes_read_map()
            .lock()
            .unwrap()
            .entry(path.to_path_buf())
            .or_insert(0) += line.len() as u64;
    }
    if !line.ends_with(b"\n") {
        let head = if (line.len() as u64) > FIRST_LINE_LIMIT {
            UnreadableHead::Corrupt {
                checked_len: FIRST_LINE_LIMIT,
                file_id,
            }
        } else {
            UnreadableHead::Incomplete {
                observed_len: line.len() as u64,
                file_id,
            }
        };
        remember_unreadable_head(path, head);
        return FirstLineOutcome::Unreadable;
    }
    let Ok(value) = serde_json::from_slice::<Value>(&line) else {
        remember_unreadable_head(
            path,
            UnreadableHead::Corrupt {
                checked_len: line.len() as u64,
                file_id,
            },
        );
        return FirstLineOutcome::Unreadable;
    };
    let own = match value["type"].as_str() {
        Some("session_meta") => !side_thread(&value["payload"]),
        // 相容無 session_meta 檔首但首行已是完整有效紀錄的合成測試檔案。
        Some(_) => true,
        None => {
            remember_unreadable_head(
                path,
                UnreadableHead::Corrupt {
                    checked_len: line.len() as u64,
                    file_id,
                },
            );
            return FirstLineOutcome::Unreadable;
        }
    };
    unreadable_rollout_heads().lock().unwrap().remove(path);
    FirstLineOutcome::Complete { own }
}

fn resolve_known_own(path: &Path, known_own: &mut HashMap<PathBuf, bool>) -> (Option<bool>, bool) {
    if let Some(&own) = known_own.get(path) {
        return (Some(own), false);
    }
    match inspect_first_line(path) {
        FirstLineOutcome::Complete { own } => {
            if known_own.len() >= KNOWN_ROLLOUT_META_LIMIT {
                known_own.clear();
            }
            known_own.insert(path.to_path_buf(), own);
            (Some(own), true)
        }
        FirstLineOutcome::Unreadable => (None, false),
    }
}

fn store_open_rollout_cache(pid: u32, cached: CachedRollout) {
    let mut guard = open_rollout_cache().lock().unwrap();
    if guard.len() >= OPEN_ROLLOUT_CACHE_LIMIT && !guard.contains_key(&pid) {
        guard.clear();
    }
    guard.insert(pid, cached);
}

#[cfg(test)]
fn rollout_tree_scans(pid: u32) -> u64 {
    open_rollout_tree_scans_map()
        .lock()
        .unwrap()
        .get(&pid)
        .copied()
        .unwrap_or(0)
}

#[cfg(test)]
fn open_rollout_tree_scans_map() -> &'static Mutex<HashMap<u32, u64>> {
    static MAP: OnceLock<Mutex<HashMap<u32, u64>>> = OnceLock::new();
    MAP.get_or_init(Default::default)
}

fn is_rollout_under(path: &Path, roots: &[PathBuf]) -> bool {
    roots.iter().any(|root| path.starts_with(root))
        && path
            .file_name()
            .and_then(|name| name.to_str())
            .and_then(rollout_id)
            .is_some()
}

fn writable_rollouts_of(process: u32, roots: &[PathBuf]) -> Vec<(String, PathBuf)> {
    let mut found: Vec<(String, PathBuf)> = Vec::new();
    for (target, writing) in
        crate::system::open_files(process, |path| is_rollout_under(path, roots))
    {
        if !writing {
            continue;
        }
        let Some(id) = target
            .file_name()
            .and_then(|name| name.to_str())
            .and_then(rollout_id)
        else {
            continue;
        };
        if !found.iter().any(|(_, path)| *path == target) {
            found.push((id, target));
        }
    }
    found
}

/// 找出執行中程序樹（npm 的 `codex` 啟動器是 node 腳本，真正的 CLI 是它的子程序）以寫入模式
/// 開著的 rollout，傳回對話 ID 與路徑。同時開著多個時（子代理各有一份），優先使用者自己的
/// 執行緒，其次是最近寫入的檔案。CLI 自己的紀錄以附加模式寫入，瀏覽舊對話時的唯讀開啟不算。
/// 開著哪些檔案照 system.rs 問（讀不到的系統找不到，對話照紀錄的其他線索對應）。
///
/// 命中快取時只檢查先前持有紀錄檔的子程序是否存活並讀取該單一 PID 的開啟檔案，省去每秒全機程序樹掃描、
/// 目錄 `canonicalize` 與重複讀取 rollout 首行；子程序切換新紀錄（如 `/new`）時自動更新，子程序結束或無開啟紀錄時退回完整程序樹探索。
pub fn open_rollout(pid: u32, codex_home: &Path) -> Option<(String, PathBuf)> {
    let cached = open_rollout_cache()
        .lock()
        .unwrap()
        .get(&pid)
        .filter(|entry| entry.raw_home == codex_home)
        .cloned();
    if let Some(mut cached) = cached {
        let alive = (cached.child_pid == pid || crate::system::name(pid).is_some())
            && crate::system::name(cached.child_pid).is_some();
        if alive {
            let candidates = writable_rollouts_of(cached.child_pid, &cached.roots);
            if !candidates.is_empty() {
                if candidates.len() == 1 && candidates[0].1 == cached.path {
                    return Some((cached.id, cached.path));
                }
                let mut learned = false;
                let mut own_candidates: Vec<(String, PathBuf)> = Vec::new();
                for (id, path) in candidates {
                    let (own, newly_learned) = resolve_known_own(&path, &mut cached.known_own);
                    if newly_learned {
                        learned = true;
                    }
                    if own == Some(true) {
                        own_candidates.push((id, path));
                    }
                }
                if own_candidates.len() == 1 {
                    let (id, path) = own_candidates.pop().unwrap();
                    let changed = path != cached.path || id != cached.id;
                    if changed || learned {
                        cached.id = id.clone();
                        cached.path = path.clone();
                        store_open_rollout_cache(pid, cached);
                    }
                    return Some((id, path));
                }
                let prev_path = cached.path.clone();
                if let Some((best_id, best_path)) =
                    own_candidates.into_iter().max_by_key(|(_, path)| {
                        (
                            fs::metadata(path)
                                .and_then(|metadata| metadata.modified())
                                .ok(),
                            *path == prev_path,
                        )
                    })
                {
                    let changed = best_path != cached.path || best_id != cached.id;
                    if changed || learned {
                        cached.id = best_id.clone();
                        cached.path = best_path.clone();
                        store_open_rollout_cache(pid, cached);
                    }
                    return Some((best_id, best_path));
                }
                // 目前開啟的檔案皆為子代理或首行尚未可讀：保留既有快取資訊，本次保守不切換，待下一輪重判。
                if learned {
                    store_open_rollout_cache(pid, cached);
                }
                return None;
            }
        }
    }

    #[cfg(test)]
    {
        *open_rollout_tree_scans_map()
            .lock()
            .unwrap()
            .entry(pid)
            .or_insert(0) += 1;
    }
    let mut roots = vec![codex_home.to_path_buf()];
    if let Ok(real) = fs::canonicalize(codex_home) {
        if real != codex_home {
            roots.push(real);
        }
    }
    let mut found: Vec<(u32, String, PathBuf)> = Vec::new();
    for process in crate::system::process_tree(pid) {
        for (id, target) in writable_rollouts_of(process, &roots) {
            if !found.iter().any(|(_, _, path)| *path == target) {
                found.push((process, id, target));
            }
        }
    }
    let mut known_own = HashMap::new();
    let mut own_found: Vec<(u32, String, PathBuf)> = Vec::new();
    for (process, id, path) in found {
        let (own, _) = resolve_known_own(&path, &mut known_own);
        if own == Some(true) {
            own_found.push((process, id, path));
        }
    }
    let winner = if own_found.len() == 1 {
        own_found.pop()
    } else {
        own_found.into_iter().max_by_key(|(_, _, path)| {
            fs::metadata(path)
                .and_then(|metadata| metadata.modified())
                .ok()
        })
    };
    match winner {
        Some((child_pid, id, path)) => {
            store_open_rollout_cache(
                pid,
                CachedRollout {
                    raw_home: codex_home.to_path_buf(),
                    roots,
                    child_pid,
                    path: path.clone(),
                    id: id.clone(),
                    known_own,
                },
            );
            Some((id, path))
        }
        None => {
            open_rollout_cache().lock().unwrap().remove(&pid);
            None
        }
    }
}

/// Windows 的會話綁定：讀不到別的程序開著哪些檔案（不列舉別的程序的 handle），改由 Codex 的 SessionStart hook 交來
/// 紀錄的路徑（見 `bind`）。照 CLI 的程序代碼記著，記下的時間（毫秒）早於會話開始的不算（PID 被重用）。
struct Bound {
    id: String,
    path: PathBuf,
    at: u64,
}

fn bound_rollouts() -> &'static Mutex<HashMap<u32, Bound>> {
    static BOUND: OnceLock<Mutex<HashMap<u32, Bound>>> = OnceLock::new();
    BOUND.get_or_init(Default::default)
}

/// 路徑在不在 Codex 的資料目錄底下（Windows 不分大小寫、兩種分隔符都認、去掉 `\\?\`；Unix 照元件比）。
fn under(path: &Path, codex_home: &Path) -> bool {
    let mut roots = vec![codex_home.to_path_buf()];
    if let Ok(real) = fs::canonicalize(codex_home) {
        roots.push(real);
    }
    roots.iter().any(|root| {
        if cfg!(windows) {
            match (path.to_str(), root.to_str()) {
                (Some(path), Some(root)) => crate::winpath::starts_with(path, root),
                _ => false,
            }
        } else {
            path.starts_with(root)
        }
    })
}

/// SessionStart hook 交來的紀錄（`transcript_path`）：在 Codex 的資料目錄底下、檔名是 rollout 的才記，記成這個 CLI
/// 程序現在寫的那一份（`at` 是收到的時間）。路徑裡有 `..` 的不收。傳回記下了沒有。
pub fn bind(pid: u32, codex_home: &Path, transcript: &str, at: u64) -> bool {
    let path = PathBuf::from(transcript);
    if !path.is_absolute()
        || path
            .components()
            .any(|part| matches!(part, std::path::Component::ParentDir))
        || !under(&path, codex_home)
    {
        return false;
    }
    let Some(id) = path
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(rollout_id)
    else {
        return false;
    };
    bound_rollouts()
        .lock()
        .unwrap()
        .insert(pid, Bound { id, path, at });
    true
}

/// 這個 CLI 程序綁定的 rollout（Windows，見 `bind`）：還沒寫出來的不算（跟 Unix 一樣，第一輪開始才有）。後端
/// 重啟後 hook 還沒再交來時，照會話記著的對話 ID（`conversation`）找一次，之後照它。
pub fn bound(
    pid: u32,
    created_at: u64,
    conversation: Option<&str>,
    codex_home: &Path,
) -> Option<(String, PathBuf)> {
    let mut bound = bound_rollouts().lock().unwrap();
    if let Some(found) = bound.get(&pid).filter(|found| found.at >= created_at) {
        return found
            .path
            .is_file()
            .then(|| (found.id.clone(), found.path.clone()));
    }
    let id = conversation?;
    let path = locate(codex_home, id)?;
    let id = path
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(rollout_id)?;
    bound.insert(
        pid,
        Bound {
            id: id.clone(),
            path: path.clone(),
            at: created_at,
        },
    );
    Some((id, path))
}

/// 執行中的 CLI 寫的是哪一份 rollout：Unix 看程序樹開著的檔案（`open_rollout`）；Windows 照 hook 交來的（`bound`）。
pub fn live_rollout(
    pid: u32,
    created_at: u64,
    conversation: Option<&str>,
    codex_home: &Path,
) -> Option<(String, PathBuf)> {
    if cfg!(windows) {
        bound(pid, created_at, conversation, codex_home)
    } else {
        open_rollout(pid, codex_home)
    }
}

/// Rollout 裡 CLI 最近待過的工作目錄（不重複，最近的在前，最多 16 個；只看最後 16 MB）。
pub fn cwds(path: &Path) -> Vec<PathBuf> {
    let Some(reader) = crate::transcript::tail_reader(path) else {
        return Vec::new();
    };
    let mut found: Vec<PathBuf> = Vec::new();
    for line in reader.split(b'\n').map_while(Result::ok) {
        let text = String::from_utf8_lossy(&line);
        if !text.contains("\"session_meta\"") && !text.contains("\"turn_context\"") {
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        if let Some(cwd) = value["payload"]["cwd"]
            .as_str()
            .filter(|cwd| !cwd.is_empty())
        {
            let cwd = PathBuf::from(cwd);
            found.retain(|seen| *seen != cwd);
            found.push(cwd);
        }
    }
    found.into_iter().rev().take(16).collect()
}

/// Rollout 裡 `turn` 那一輪開始時的審查者（turn_context 的 approvals_reviewer：user、auto_review）；找不到
/// 是 None。審批是那一輪進行中問的，那一輪的 turn_context 在檔尾，只讀最後 16 MB。
pub fn reviewer_of(path: &Path, turn: &str) -> Option<String> {
    let reader = crate::transcript::tail_reader(path)?;
    let mut found = None;
    for line in reader.split(b'\n').map_while(Result::ok) {
        let text = String::from_utf8_lossy(&line);
        if !text.contains("\"turn_context\"") || !text.contains(turn) {
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        if value["type"] == "turn_context" && value["payload"]["turn_id"] == turn {
            found = value["payload"]["approvals_reviewer"]
                .as_str()
                .map(str::to_string);
        }
    }
    found
}

/// Rollout 裡位置 `offset` 那一行寫下時 CLI 的工作目錄：在它之前最後一個 `session_meta`
/// 或 `turn_context` 的 `cwd`。只在使用者點了連結時找一次。
pub fn cwd_at(path: &Path, offset: u64) -> Option<PathBuf> {
    // 舊事件的退路：只往前看 16 MB（每一輪開頭都有 turn_context，足夠了）。
    const BACK: u64 = 16 * 1024 * 1024;
    let mut file = File::open(path).ok()?;
    let from = offset.saturating_sub(BACK);
    file.seek(SeekFrom::Start(from)).ok()?;
    let reader = BufReader::with_capacity(64 * 1024, file.take(offset - from + 1));
    let mut cwd = None;
    for line in reader.split(b'\n').map_while(Result::ok) {
        let text = String::from_utf8_lossy(&line);
        if !text.contains("\"session_meta\"") && !text.contains("\"turn_context\"") {
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        if matches!(
            value["type"].as_str(),
            Some("session_meta" | "turn_context")
        ) {
            if let Some(found) = value["payload"]["cwd"]
                .as_str()
                .filter(|cwd| !cwd.is_empty())
            {
                cwd = Some(PathBuf::from(found));
            }
        }
    }
    cwd
}

const CODEX_SUMMARY_PREFIX: &str = "Another language model started to solve this problem and produced a summary of its thinking process. You also have access to the state of the tools that were used by that language model. Use this to build on the work that has already been done and avoid duplicating work. Here is the summary produced by the other language model, use the information in this summary to assist with your own analysis:";

/// 完全比對並剝除 Codex `compacted` 事件 `payload.message` 開頭的固定英文樣板前綴。
/// 不以英文開頭作為是否為摘要的判據；格式不符時保留原文（後續由 `available_summary` 遮蔽紀錄路徑與 UUID）。
fn strip_codex_boilerplate(raw: &str) -> String {
    let trimmed = raw.trim();
    trimmed
        .strip_prefix(CODEX_SUMMARY_PREFIX)
        .map_or(trimmed, str::trim)
        .to_string()
}

fn looks_like_codex_compacted(bytes: &[u8]) -> bool {
    (memchr::memmem::find(bytes, br#""type":"compacted""#).is_some()
        || memchr::memmem::find(bytes, br#""type": "compacted""#).is_some())
        && memchr::memmem::find(bytes, br#""context_compacted""#).is_none()
}

#[derive(serde::Deserialize)]
struct StreamCompactedRecord {
    #[serde(default)]
    timestamp: Option<StreamCompactTimestamp>,
    #[serde(rename = "type", default)]
    kind: crate::harness::compact::BoundedString<64>,
    #[serde(default)]
    payload: Option<StreamCompactedPayload>,
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum StreamCompactTimestamp {
    Str(crate::harness::compact::BoundedString<128>),
    Invalid(serde::de::IgnoredAny),
}

#[derive(serde::Deserialize)]
struct StreamCompactedPayload {
    /// 限制 `message` 自身大小不超過單行上限，其餘如數 MB 的 `replacement_history` 以串流略過。
    #[serde(default)]
    message:
        Option<crate::harness::compact::BoundedString<{ crate::harness::compact::MAX_LINE_BYTES }>>,
}

/// 離線讀取 Codex rollout 中最新一筆 `type == "compacted"` 的 `payload.message` 與後續未涵蓋輪數。
pub fn latest_compact_summary(
    path: &Path,
    cache: &crate::harness::compact::CompactCache,
    limits: crate::harness::compact::ScanLimits,
) -> crate::harness::CompactSummary {
    use crate::harness::{
        compact::{
            available_summary, deserialize_oversize_line, scan_backward_lines, scan_forward_range,
            ForwardLine, ScanControl, ScannedLine,
        },
        CompactSummary,
    };

    const TURN: u8 = 1;
    const PROMPTED: u8 = 2;

    struct FoundCompacted {
        end: u64,
        text: String,
        at: Option<u64>,
    }

    let validate_record =
        |rec: StreamCompactedRecord| -> Result<Option<(String, Option<u64>)>, ()> {
            if rec.kind.0 != "compacted" {
                return Ok(None);
            }
            let raw_msg = rec
                .payload
                .and_then(|p| p.message)
                .map(|b| b.0)
                .unwrap_or_default();
            let cleaned = strip_codex_boilerplate(&raw_msg);
            if cleaned.is_empty() {
                return Err(());
            }
            let at = match rec.timestamp {
                None => None,
                Some(StreamCompactTimestamp::Str(ts)) => match parse_timestamp(&ts.0) {
                    Some(ms) => Some(ms),
                    None => return Err(()),
                },
                Some(StreamCompactTimestamp::Invalid(_)) => return Err(()),
            };
            Ok(Some((cleaned, at)))
        };

    cache.read_or_compute(path, limits, looks_like_codex_compacted, |ctx| {
        if ctx.rewritten {
            crate::rewinds::forget(&[path.to_path_buf()]);
        }

        let mut found: Option<FoundCompacted> = None;

        // 第一階段：反向以位元組標記快速定位最新一筆 compacted；超長行使用串流反序列化略過 replacement_history。
        let early = scan_backward_lines(
            ctx.file,
            ctx.min_offset,
            ctx.end_cursor,
            limits,
            looks_like_codex_compacted,
            |file, scanned| match scanned {
                ScannedLine::Oversize {
                    offset,
                    end,
                    has_marker,
                } => {
                    if !has_marker {
                        return Ok(ScanControl::Continue);
                    }
                    let Some(rec) = deserialize_oversize_line::<StreamCompactedRecord>(
                        file,
                        offset,
                        end,
                        limits.max_stream_line,
                    )?
                    else {
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    };
                    match validate_record(rec) {
                        Ok(Some((text, at))) => {
                            found = Some(FoundCompacted { end, text, at });
                            Ok(ScanControl::Stop(CompactSummary::not_found()))
                        }
                        Ok(None) => Ok(ScanControl::Continue),
                        Err(()) => Ok(ScanControl::Stop(CompactSummary::unreadable())),
                    }
                }
                ScannedLine::Complete { end, raw, .. } => {
                    if !looks_like_codex_compacted(raw) {
                        return Ok(ScanControl::Continue);
                    }
                    let Ok(rec) = serde_json::from_slice::<StreamCompactedRecord>(raw) else {
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    };
                    match validate_record(rec) {
                        Ok(Some((text, at))) => {
                            found = Some(FoundCompacted { end, text, at });
                            Ok(ScanControl::Stop(CompactSummary::not_found()))
                        }
                        Ok(None) => Ok(ScanControl::Continue),
                        Err(()) => Ok(ScanControl::Stop(CompactSummary::unreadable())),
                    }
                }
            },
        )?;

        let Some(cand) = found else {
            return Ok(early.unwrap_or_else(CompactSummary::not_found));
        };

        // 第二階段：計算 cand.end .. ctx.end_cursor 的未涵蓋輪數。
        // 真實壓縮多發生於回合中途，與 codex::rounds_line 對齊將後綴初始狀態設為 TURN | PROMPTED。
        let mut suffix_flags: u8 = TURN | PROMPTED;
        let mut suffix_turns: u64 = 0;
        let mut seen_boundary = false;
        let mut first_boundary_confirms_mid_turn = false;
        let mut user_before_boundary = false;
        let mut inexact_after = false;

        scan_forward_range(
            ctx.file,
            cand.end,
            ctx.end_cursor,
            limits.chunk,
            limits.max_line,
            |fline| {
                match fline {
                    ForwardLine::Oversize {
                        head,
                        tail,
                        ends_with_brace,
                        ..
                    } => {
                        if !ends_with_brace
                            || memchr::memmem::find(head, br#""event_msg""#).is_some()
                            || memchr::memmem::find(tail, br#""event_msg""#).is_some()
                        {
                            inexact_after = true;
                        }
                    }
                    ForwardLine::Complete { raw, .. } => {
                        if serde_json::from_slice::<serde::de::IgnoredAny>(raw).is_err() {
                            inexact_after = true;
                            return true;
                        }
                        let has = |a: &[u8], b: &[u8]| {
                            memchr::memmem::find(raw, a).is_some()
                                || memchr::memmem::find(raw, b).is_some()
                        };
                        if has(br#""type":"task_started""#, br#""type": "task_started""#) {
                            seen_boundary = true;
                            suffix_flags = TURN;
                        } else if has(br#""type":"task_complete""#, br#""type": "task_complete""#) {
                            if !seen_boundary {
                                seen_boundary = true;
                                first_boundary_confirms_mid_turn = true;
                            }
                            suffix_flags &= !TURN;
                        } else if has(br#""type":"turn_aborted""#, br#""type": "turn_aborted""#) {
                            seen_boundary = true;
                            suffix_flags = 0;
                        } else if shown_user_message(raw) {
                            if !seen_boundary {
                                user_before_boundary = true;
                            }
                            if suffix_flags & (TURN | PROMPTED) != TURN | PROMPTED {
                                suffix_turns += 1;
                            }
                            suffix_flags |= PROMPTED;
                        }
                    }
                }
                true
            },
        )?;

        // 檔案在預算範圍內且無損壞行時，優先接軌既有的 rewinds::round_starts 增量索引。
        let mut turns = suffix_turns;
        let mut exact = !inexact_after;

        if ctx.file_len <= limits.budget && !inexact_after {
            if let Ok(abandoned) = crate::rewinds::scan(path, &super::rounds_line) {
                let starts = crate::rewinds::round_starts(path, ctx.end_cursor, &abandoned);
                let after_idx = starts.partition_point(|&pos| pos < cand.end);
                let rewind_turns = (starts.len() - after_idx) as u64;
                if !user_before_boundary || after_idx > 0 {
                    // 壓縮前已有歷史回合狀態（after_idx > 0），或後綴首個訊息前已有明確邊界：rewinds 計數精確。
                    turns = first_boundary_confirms_mid_turn
                        .then_some(suffix_turns)
                        .unwrap_or(rewind_turns);
                } else if !first_boundary_confirms_mid_turn {
                    // 既無壓縮前歷史回合邊界、後綴又在任何邊界前直接出現裸使用者訊息：無法斷定是否為插話，標為不精確。
                    exact = false;
                }
            } else if user_before_boundary && !first_boundary_confirms_mid_turn {
                exact = false;
            }
        } else if user_before_boundary && !first_boundary_confirms_mid_turn {
            exact = false;
        }

        Ok(available_summary(
            &cand.text,
            cand.at,
            turns,
            exact,
            false,
            limits.max_chars,
        ))
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn windows_bash_launcher_is_unwrapped() {
        assert_eq!(
            command_text(&serde_json::json!([
                r"C:\Program Files/Git\bin\bash.EXE",
                "-lc",
                "echo test"
            ])),
            "echo test"
        );
        assert_eq!(
            command_text(&serde_json::json!(["/bin/bash", "-lc", "echo unix"])),
            "echo unix"
        );
    }

    #[test]
    fn team_projection_retains_full_replies_without_changing_default_limits() {
        let text = format!("  开始\n{}\n保留末尾  ", "界".repeat(200_001));
        let raw = serde_json::json!({"type":"event_msg","payload":{"type":"agent_message","message":text}}).to_string();
        for full in [false, true] {
            let mut parser = Parser::new(None);
            if full {
                parser.retain_full_replies();
            }
            let mut events = Vec::new();
            parser.parse_line(raw.as_bytes(), &mut events);
            let reply = events
                .iter()
                .find_map(|event| match event {
                    Event::Assistant { text, .. } => Some(text),
                    _ => None,
                })
                .unwrap();
            if full {
                assert_eq!(reply, &text);
            } else {
                assert_eq!(reply.chars().count(), ASSISTANT_TEXT + 1);
                assert!(reply.ends_with('…'));
            }
        }
    }

    #[test]
    fn defaults_follow_config_profile_and_arguments() {
        let home = tempfile::tempdir().unwrap();
        fs::write(
            home.path().join("config.toml"),
            "# comment\nmodel = \"gpt-5.6-luna\"\nmodel_reasoning_effort = \"xhigh\"\napproval_policy = \"on-request\"\nsandbox_mode = 'workspace-write'\n\n[profiles.quick]\nmodel = \"gpt-5.5-mini\"\nmodel_reasoning_effort = \"low\"\n\n[model_providers.myapi]\nname = \"x\"\n",
        )
        .unwrap();
        let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
        let status = defaults(home.path(), &[]).unwrap();
        assert_eq!(status.model.as_deref(), Some("gpt-5.6-luna"));
        assert_eq!(status.model_name.as_deref(), Some("GPT-5.6-Luna"));
        assert_eq!(status.effort.as_deref(), Some("xhigh"));
        assert_eq!(status.permission_mode.as_deref(), Some("on-request"));
        // profile 與 -c 蓋過預設值；--full-auto、--yolo 改權限。
        let status = defaults(
            home.path(),
            &args(&["-p", "quick", "-c", "model_reasoning_effort=\"high\""]),
        )
        .unwrap();
        assert_eq!(
            (status.model.as_deref(), status.effort.as_deref()),
            (Some("gpt-5.5-mini"), Some("high"))
        );
        let status = defaults(home.path(), &args(&["--model=gpt-x", "--yolo"])).unwrap();
        assert_eq!(
            (status.model.as_deref(), status.permission_mode.as_deref()),
            (Some("gpt-x"), Some("full-access"))
        );
        let status = defaults(home.path(), &args(&["-s", "read-only"])).unwrap();
        assert_eq!(status.permission_mode.as_deref(), Some("read-only"));
        let status = defaults(home.path(), &args(&["--approve-for-me"])).unwrap();
        assert_eq!(status.permission_mode.as_deref(), Some("auto-review"));
        // 速度：config.toml 沒寫是不知道（照模型自己的預設），-c service_tier 寫了照它。
        assert_eq!(defaults(home.path(), &[]).unwrap().speed, None);
        let status = defaults(home.path(), &args(&["-c", "service_tier=\"fast\""])).unwrap();
        assert_eq!(status.speed.as_deref(), Some("fast"));
        let status = defaults(home.path(), &args(&["-c", "service_tier=\"default\""])).unwrap();
        assert_eq!(status.speed.as_deref(), Some("standard"));
        // 沒有設定檔也沒有參數：不猜。
        let empty = tempfile::tempdir().unwrap();
        assert!(defaults(empty.path(), &[]).is_none());
    }

    #[test]
    fn last_thread_follows_codex_resume_last_rules() {
        let home = tempfile::tempdir().unwrap();
        let connection = rusqlite::Connection::open(home.path().join("state_5.sqlite")).unwrap();
        connection
            .execute_batch(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, source TEXT, archived INTEGER,
                 updated_at INTEGER, updated_at_ms INTEGER, recency_at_ms INTEGER);
                 INSERT INTO threads VALUES
                 ('01a00000-0000-7000-8000-000000000001','/work/app','cli',0,10,10000,NULL),
                 ('01a00000-0000-7000-8000-000000000002','/work/app','vscode',0,20,20000,NULL),
                 ('01a00000-0000-7000-8000-000000000003','/work/app','{\"subagent\":{}}',0,30,30000,NULL),
                 ('01a00000-0000-7000-8000-000000000004','/work/app','cli',1,40,40000,NULL),
                 ('01a00000-0000-7000-8000-000000000005','/work/other','cli',0,50,50000,NULL),
                 ('01a00000-0000-7000-8000-000000000006','/work/app','exec',0,60,60000,NULL);",
            )
            .unwrap();
        drop(connection);
        let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
        // 目前目錄裡最近的互動對話；子代理、封存與非互動執行都不算。
        assert_eq!(
            last_thread(home.path(), &args(&["resume", "--last"]), "/work/app").as_deref(),
            Some("01a00000-0000-7000-8000-000000000002")
        );
        // --all 不限目錄。
        assert_eq!(
            last_thread(
                home.path(),
                &args(&["resume", "--last", "--all"]),
                "/work/app"
            )
            .as_deref(),
            Some("01a00000-0000-7000-8000-000000000005")
        );
        assert_eq!(
            last_thread(home.path(), &args(&["resume"]), "/work/app"),
            None
        );
        assert_eq!(last_thread(home.path(), &args(&[]), "/work/app"), None);
    }

    use super::*;
    use serde_json::json;
    use std::io::Write;

    // 以下全為合成的測試資料。
    const T: &str = "2026-10-15T07:15:26.280Z";
    const AT: u64 = 1_792_048_526_280;
    const ID: &str = "0199e3a1-5d55-7c1d-9a39-2f1f0e3b7a11";
    const OTHER: &str = "0199e3a2-8b7a-7c69-9e58-1d2c3b4a5f60";

    fn line(kind: &str, payload: Value) -> Value {
        json!({"timestamp":T,"type":kind,"payload":payload})
    }

    fn event(payload: Value) -> Value {
        line("event_msg", payload)
    }

    fn response(payload: Value) -> Value {
        line("response_item", payload)
    }

    fn item(item: Value) -> Value {
        event(json!({"type":"item_completed","thread_id":"t1","turn_id":"turn-1","item":item}))
    }

    fn all_events(lines: &[Value]) -> Vec<Value> {
        let mut parser = Parser::new(Some("/work/app".into()));
        let mut out = Vec::new();
        for line in lines {
            parser.line(line.to_string().as_bytes(), &mut out);
        }
        out.iter()
            .map(|event| serde_json::to_value(event).unwrap())
            .collect()
    }

    /// 多數測試不關心狀態事件，先濾掉。
    /// 事件（不含狀態）；工作目錄另外測，這裡拿掉。
    fn events(lines: &[Value]) -> Value {
        Value::Array(
            all_events(lines)
                .into_iter()
                .filter(|event| event["kind"] != "status")
                .map(|mut event| {
                    if let Some(object) = event.as_object_mut() {
                        object.remove("cwd");
                    }
                    event
                })
                .collect(),
        )
    }

    fn statuses(lines: &[Value]) -> Vec<Value> {
        all_events(lines)
            .into_iter()
            .filter(|event| event["kind"] == "status")
            .collect()
    }

    fn tool(id: &str, name: &str, summary: &str) -> Value {
        json!({"kind":"tool","at":AT,"id":id,"name":name,"summary":summary})
    }

    fn command(id: &str, summary: &str, detail: &str) -> Value {
        json!({"kind":"tool","at":AT,"id":id,"name":"Bash","summary":summary,"detail":detail})
    }

    fn described(mut event: Value, text: &str) -> Value {
        event["description"] = json!(text);
        event
    }

    fn result(id: &str, ok: bool, text: Option<&str>) -> Value {
        let mut event = json!({"kind":"result","at":AT,"id":id,"ok":ok});
        if let Some(text) = text {
            event["text"] = json!(text);
        }
        event
    }

    #[test]
    fn legacy_events_give_prompts_replies_and_thinking_without_injected_context() {
        assert_eq!(
            events(&[
                line(
                    "session_meta",
                    json!({"id":ID,"cwd":"/work/app","cli_version":"0.40.0","source":"cli"})
                ),
                response(
                    json!({"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\n<cwd>/work/app</cwd>\n</environment_context>"}]})
                ),
                response(
                    json!({"type":"message","role":"user","content":[{"type":"input_text","text":"修复登录"}]})
                ),
                event(
                    json!({"type":"user_message","message":"<user_instructions>\n规则\n</user_instructions>","kind":"user_instructions"})
                ),
                event(
                    json!({"type":"user_message","message":"# AGENTS.md instructions for /work/app\n\n规则"})
                ),
                event(
                    json!({"type":"user_message","message":"  修复登录\n","images":["data:image/png;base64,AAAA"],"local_images":[]})
                ),
                response(
                    json!({"type":"reasoning","summary":[{"type":"summary_text","text":"**检查**"}],"encrypted_content":"x"})
                ),
                event(json!({"type":"agent_reasoning","text":"**检查** 先看测试"})),
                response(
                    json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":"已修复"}]})
                ),
                event(json!({"type":"agent_message","message":"已修复"})),
                // 同一段文字再由新版項目寫一次時不重複。
                item(
                    json!({"type":"AgentMessage","id":"m1","content":[{"type":"Text","text":"已修复"}],"phase":"final_answer"})
                ),
                event(json!({"type":"turn_aborted","reason":"interrupted"})),
                event(json!({"type":"turn_aborted","reason":"replaced"})),
                event(json!({"type":"stream_error","message":"Reconnecting... 1/5"})),
                event(json!({"type":"warning","message":"\u{1b}[33m磁盘快满了\u{1b}[0m"})),
            ]),
            json!([
                {"kind":"user","uuid":"@0","at":AT,"text":"修复登录","images":1},
                {"kind":"thinking","at":AT,"text":"**检查** 先看测试","title":"检查"},
                {"kind":"assistant","at":AT,"text":"已修复","phase":"final"},
                {"kind":"notice","at":AT,"text":"已中断本轮对话"},
                {"kind":"notice","at":AT,"text":"本轮被新的请求取代"},
                {"kind":"error","at":AT,"text":"Reconnecting... 1/5"},
                {"kind":"notice","at":AT,"text":"磁盘快满了"},
            ])
        );
    }

    #[test]
    fn preserves_commentary_and_final_answer_phases_even_across_dedup() {
        let all = all_events(&[
            event(json!({"type":"agent_message","message":"先检查一下","phase":"commentary"})),
            item(
                json!({"type":"AgentMessage","id":"m1","content":[{"type":"Text","text":"先检查一下"}],"phase":"commentary"}),
            ),
            // 舊事件未帶 phase、緊接新版 item_completed 帶 final_answer：去重後仍補齊 final。
            event(json!({"type":"agent_message","message":"已经修复完成"})),
            item(
                json!({"type":"AgentMessage","id":"m2","content":[{"type":"Text","text":"已经修复完成"}],"phase":"final_answer"}),
            ),
            // 無 phase 的舊版紀錄保持省略。
            event(json!({"type":"agent_message","message":"旧版回复"})),
        ]);
        let replies: Vec<_> = all
            .iter()
            .filter(|e| e["kind"] == "assistant")
            .map(|e| (e["text"].as_str(), e.get("phase").and_then(|v| v.as_str())))
            .collect();
        assert_eq!(
            replies,
            [
                (Some("先检查一下"), Some("commentary")),
                (Some("已经修复完成"), Some("final")),
                (Some("旧版回复"), None),
            ]
        );
    }

    #[test]
    fn images_in_a_steer_show_as_thumbnails() {
        let all = all_events(&[
            event(json!({"type":"task_started","turn_id":"turn-1"})),
            event(json!({"type":"user_message","message":"修复登录"})),
            // 工作中插入的話附了上傳的圖：跟你的訊息一樣帶這一行的位置與幾張，路徑不留在文字裡。
            event(
                json!({"type":"user_message","message":"@.tap-code/uploads/shot-ab12cd.png 不需要这样"}),
            ),
        ]);
        let steer = all.iter().find(|event| event["kind"] == "queued").unwrap();
        assert_eq!(steer["text"], "不需要这样");
        assert_eq!(steer["images"], 1);
        assert!(steer["uuid"]
            .as_str()
            .is_some_and(|uuid| uuid.starts_with('@')));
    }

    #[test]
    fn a_message_sent_mid_turn_is_a_steer_and_keeps_the_turn_cost() {
        let last = json!({"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":100});
        let usage = |total: u64| {
            event(
                json!({"type":"token_count","info":{"total_token_usage":{"input_tokens":total},"last_token_usage":last}}),
            )
        };
        let all = all_events(&[
            line(
                "turn_context",
                json!({"cwd":"/work/app","model":"gpt-5.1-codex-max"}),
            ),
            event(json!({"type":"task_started","turn_id":"turn-1"})),
            event(json!({"type":"user_message","message":"修复登录"})),
            usage(5000),
            event(json!({"type":"user_message","message":"先别改样式"})),
            // 新版項目再寫一次同一句：不重複。
            item(
                json!({"type":"UserMessage","id":"u2","content":[{"type":"text","text":"先别改样式"}]}),
            ),
            usage(10_000),
            event(json!({"type":"task_complete","turn_id":"turn-1","duration_ms":30_000})),
            event(json!({"type":"task_started","turn_id":"turn-2"})),
            event(json!({"type":"user_message","message":"再跑一次测试"})),
        ]);
        let shown = all
            .iter()
            .filter(|event| event["kind"] != "status")
            .map(|event| {
                format!(
                    "{}:{}",
                    event["kind"].as_str().unwrap(),
                    event["text"].as_str().unwrap_or_default()
                )
            })
            .collect::<Vec<_>>();
        assert_eq!(
            shown,
            [
                "user:修复登录",
                "queued:先别改样式",
                "turn:",
                "user:再跑一次测试"
            ]
        );
        // 插入的話沒有把前半輪的花費清掉。
        let one = crate::pricing::codex_request("gpt-5.1-codex-max", &last).unwrap();
        let turn = all.iter().find(|event| event["kind"] == "turn").unwrap();
        assert!((turn["cost"].as_f64().unwrap() - 2.0 * one).abs() < 1e-6);
        // token 也是兩次請求的合計：輸入扣掉快取讀取。
        let tokens = &turn["tokens"];
        assert_eq!(
            [
                &tokens["input"],
                &tokens["cacheRead"],
                &tokens["cacheWrite"],
                &tokens["output"],
                &tokens["replies"]
            ],
            [
                &json!(2000),
                &json!(8000),
                &json!(0),
                &json!(200),
                &json!(2)
            ]
        );
        assert!(tokens["costs"].is_object());
    }

    #[test]
    fn turn_running_reads_the_last_turn_event() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rollout.jsonl");
        let write = |lines: &[Value]| {
            let text = lines
                .iter()
                .map(|line| format!("{line}\n"))
                .collect::<String>();
            std::fs::write(&path, text).unwrap();
        };
        write(&[line("session_meta", json!({"id":ID}))]);
        assert_eq!(turn_running(&path), None);
        write(&[
            event(json!({"type":"task_started","turn_id":"turn-1"})),
            // 訊息內容裡的同一段文字是跳脫過的，不算。
            event(json!({"type":"user_message","message":"\"type\":\"task_complete\""})),
        ]);
        assert_eq!(turn_running(&path), Some(true));
        write(&[
            event(json!({"type":"task_started","turn_id":"turn-1"})),
            event(json!({"type":"task_complete","turn_id":"turn-1"})),
            event(json!({"type":"token_count","info":null})),
        ]);
        assert_eq!(turn_running(&path), Some(false));
        write(&[
            event(json!({"type":"task_started","turn_id":"turn-2"})),
            event(json!({"type":"turn_aborted","reason":"interrupted"})),
        ]);
        assert_eq!(turn_running(&path), Some(false));
    }

    #[test]
    fn commands_say_what_they_do_and_thinking_has_a_title_and_a_rough_time() {
        let at = |seconds: u64| {
            jiff::Timestamp::from_millisecond((AT + seconds * 1000) as i64)
                .unwrap()
                .to_string()
        };
        let timed = |seconds: u64, kind: &str, payload: Value| json!({"timestamp":at(seconds),"type":kind,"payload":payload});
        let call = |seconds: u64, id: &str, arguments: Value| {
            timed(
                seconds,
                "response_item",
                json!({"type":"function_call","name":"exec_command","call_id":id,"arguments":arguments.to_string()}),
            )
        };
        let done = |seconds: u64, id: &str, parsed: Value| {
            timed(
                seconds,
                "event_msg",
                json!({"type":"item_completed","item":{"type":"CommandExecution","id":id,"command":"x","aggregated_output":"","exit_code":0,"status":"completed","parsed_cmd":parsed}}),
            )
        };
        let read = |name: &str| json!({"type":"read","cmd":format!("cat {name}"),"name":name,"path":format!("web/{name}")});
        let lines = [
            timed(
                0,
                "event_msg",
                json!({"type":"task_started","turn_id":"t1"}),
            ),
            timed(
                0,
                "event_msg",
                json!({"type":"user_message","message":"修复登录"}),
            ),
            // 想了 4 秒：Codex 沒有記，照上一筆紀錄估。
            timed(
                4,
                "event_msg",
                json!({"type":"item_completed","item":{"type":"Reasoning","id":"r1","summary_text":["**Reading the login code**\n\nI'll look at app.js","**Second part**"],"raw_content":[]}}),
            ),
            // 先寫思考的標題；跑完 Codex 分類出是讀檔，換成「读取 app.js」，並記下讀了哪個檔（「详情」用）。
            call(5, "e1", json!({"cmd":"sed -n '1,80p' web/app.js"})),
            done(5, "e1", json!([read("app.js")])),
            // 要你批准時 Codex 自己寫的理由：照寫，分類不蓋掉它。
            call(
                6,
                "e2",
                json!({"cmd":"npm install","justification":"需要联网安装依赖\n第二行"}),
            ),
            done(6, "e2", json!([read("package.json")])),
            // Codex 認不得的命令：留著思考的標題。
            call(7, "e3", json!({"cmd":"cargo test"})),
            done(7, "e3", json!([{"type":"unknown","cmd":"cargo test"}])),
            // 只有完成的紀錄（沒有模型的工具呼叫）：直接寫分類。
            done(
                8,
                "e4",
                json!([read("a.ts"), read("b.ts"), {"type":"search","cmd":"rg login src","query":"login","path":"src"}]),
            ),
            // 新的一輪：上一輪的標題不帶過來。
            timed(
                9,
                "event_msg",
                json!({"type":"task_started","turn_id":"t2"}),
            ),
            call(9, "e5", json!({"cmd":"ls"})),
        ];
        let picked = events(&lines)
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| {
                matches!(
                    event["kind"].as_str(),
                    Some("thinking" | "tool" | "describe")
                )
            })
            .map(|event| {
                let mut event = event.clone();
                let object = event.as_object_mut().unwrap();
                for key in ["at", "uuid", "detail", "summary"] {
                    object.remove(key);
                }
                event
            })
            .collect::<Vec<_>>();
        assert_eq!(
            Value::Array(picked),
            json!([
                {"kind":"thinking","text":"**Reading the login code**\n\nI'll look at app.js","title":"Reading the login code","ms":4000},
                {"kind":"thinking","text":"**Second part**","title":"Second part"},
                {"kind":"tool","id":"e1","name":"Bash","description":"Second part"},
                {"kind":"describe","id":"e1","text":"读取 app.js","reads":["web/app.js"]},
                {"kind":"tool","id":"e2","name":"Bash","description":"需要联网安装依赖"},
                {"kind":"tool","id":"e3","name":"Bash","description":"Second part"},
                {"kind":"tool","id":"e4","name":"Bash","description":"读取 a.ts、b.ts，搜索 login · src","reads":["web/a.ts","web/b.ts"]},
                {"kind":"tool","id":"e5","name":"Bash"},
            ])
        );
    }

    #[test]
    fn read_commands_keep_the_files_they_read() {
        let parsed = json!([
            {"type":"read","cmd":"cat /work/app/src/a.ts","name":"a.ts","path":"/work/app/src/a.ts"},
            {"type":"search","cmd":"rg x src","query":"x","path":"src"},
            {"type":"read","cmd":"sed -n 1,9p src/a.ts","name":"a.ts","path":"src/a.ts"},
            {"type":"read","cmd":"cat b.md","name":"b.md"},
        ]);
        // 工作目錄裡的寫成相對路徑，同一個只算一次；沒寫路徑的用檔名。
        assert_eq!(
            read_paths(&parsed, Some("/work/app")),
            Some(vec!["src/a.ts".to_string(), "b.md".to_string()])
        );
        // 沒有讀檔（列出目錄、搜尋）時沒有。
        assert_eq!(
            read_paths(
                &json!([{"type":"list_files","path":"src"}]),
                Some("/work/app")
            ),
            None
        );
        assert_eq!(read_paths(&json!("x"), None), None);
    }

    #[test]
    fn command_actions_read_like_the_codex_terminal() {
        let read = |name: &str| json!({"type":"read","cmd":"cat","name":name,"path":name});
        let describe = |actions: Value| describe_actions(&actions);
        assert_eq!(
            describe(json!([read("a.ts")])).as_deref(),
            Some("读取 a.ts")
        );
        // 同一個檔讀兩段只寫一次；超過三個寫「等 N 个文件」。
        assert_eq!(
            describe(json!([read("a.ts"), read("a.ts"), read("b.ts")])).as_deref(),
            Some("读取 a.ts、b.ts")
        );
        assert_eq!(
            describe(json!([
                read("a"),
                read("b"),
                read("c"),
                read("d"),
                read("e")
            ]))
            .as_deref(),
            Some("读取 a、b 等 5 个文件")
        );
        assert_eq!(
            describe(json!([{"type":"list_files","cmd":"ls"}])).as_deref(),
            Some("列出文件")
        );
        assert_eq!(
            describe(json!([{"type":"list_files","cmd":"ls src","path":"src"}])).as_deref(),
            Some("列出 src")
        );
        assert_eq!(
            describe(json!([{"type":"search","cmd":"rg foo","query":"foo"}])).as_deref(),
            Some("搜索 foo")
        );
        // 有一個認不得就不寫（跟 Codex 終端一樣只寫命令），也沒有分類時不寫。
        assert_eq!(
            describe(json!([read("a.ts"), {"type":"unknown","cmd":"make"}])),
            None
        );
        assert_eq!(describe(json!([])), None);
        assert_eq!(describe(Value::Null), None);
        assert_eq!(thinking_title("**检查** 先看测试").as_deref(), Some("检查"));
        assert_eq!(
            thinking_title("**Running tests**\n\nbody").as_deref(),
            Some("Running tests")
        );
        assert_eq!(thinking_title("plain text"), None);
        assert_eq!(thinking_title("**not closed"), None);
        assert_eq!(thinking_title("**two\nlines**"), None);
    }

    #[test]
    fn completed_items_become_timeline_events() {
        assert_eq!(
            events(&[
                line(
                    "turn_context",
                    json!({"cwd":"/work/app","model":"gpt-5.1-codex","effort":"high","approval_policy":"on-request"})
                ),
                event(
                    json!({"type":"task_started","turn_id":"turn-1","started_at":1_792_048_520,"model_context_window":258_400})
                ),
                item(
                    json!({"type":"UserMessage","id":"u0","content":[{"type":"text","text":"<environment_context>\n</environment_context>","text_elements":[]}]})
                ),
                item(
                    json!({"type":"UserMessage","id":"u1","content":[{"type":"text","text":"看这张图","text_elements":[]},{"type":"local_image","path":"/tmp/a.png"}]})
                ),
                item(
                    json!({"type":"Reasoning","id":"r1","summary_text":["**读代码**\n\n先看入口","**写测试**"],"raw_content":[]})
                ),
                item(json!({"type":"Reasoning","id":"r2","summary_text":[],"raw_content":[]})),
                item(
                    json!({"type":"AgentMessage","id":"m1","content":[{"type":"Text","text":"我先运行测试。"}],"phase":"commentary"})
                ),
                item(
                    json!({"type":"CommandExecution","id":"c1","command":["/bin/bash","-lc","cargo test\n--all"],"cwd":"/work/app","aggregated_output":"\u{1b}[31merror\u{1b}[0m: 1 failed\n","exit_code":101,"status":"failed","duration":{"secs":1,"nanos":0}})
                ),
                item(
                    json!({"type":"McpToolCall","id":"p1","server":"stitch","tool":"get_screen","arguments":{"screenId":"s"},"result":{"content":[{"type":"text","text":"屏幕已生成"}],"isError":false},"status":"completed"})
                ),
                item(
                    json!({"type":"McpToolCall","id":"p2","server":"stitch","tool":"list_projects","arguments":{},"error":{"message":"timeout"},"status":"failed"})
                ),
                item(
                    json!({"type":"WebSearch","id":"ws1","query":"rust axum","action":{"type":"search","query":"rust axum"}})
                ),
                // 同一次搜尋也寫成 response_item 時略過。
                response(
                    json!({"type":"web_search_call","id":"ws1","status":"completed","action":{"type":"search","query":"rust axum"}})
                ),
                response(
                    json!({"type":"web_search_call","status":"completed","action":{"type":"open_page","url":"https://example.com"}})
                ),
                item(json!({"type":"ImageView","id":"v1","path":"/work/app/logo.png"})),
                item(json!({"type":"Plan","id":"plan1","text":"1. 写测试\n2. 修复"})),
                item(
                    json!({"type":"SubAgentActivity","id":"s1","kind":"started","agent_path":"x","agent_thread_id":"y"})
                ),
                // 壓縮同時寫成 compacted 與 ContextCompaction，只顯示一次。
                line("compacted", json!({"message":"","replacement_history":[]})),
                line(
                    "turn_context",
                    json!({"cwd":"/work/app","model":"gpt-5.1-codex"})
                ),
                item(json!({"type":"ContextCompaction","id":"cc1"})),
                event(
                    json!({"type":"task_complete","turn_id":"turn-1","duration_ms":64_000,"last_agent_message":"完成"})
                ),
                event(
                    json!({"type":"task_complete","turn_id":"turn-2","error":{"message":"stream disconnected","codex_error_info":"other"},"started_at":1_792_048_520,"completed_at":1_792_048_530})
                ),
            ]),
            json!([
                {"kind":"user","uuid":"@0","at":AT,"text":"看这张图","images":1},
                {"kind":"thinking","uuid":"r1","at":AT,"text":"**读代码**\n\n先看入口","title":"读代码"},
                {"kind":"thinking","uuid":"r1","at":AT,"text":"**写测试**","title":"写测试"},
                {"kind":"thinking","uuid":"r2","at":AT},
                {"kind":"assistant","uuid":"m1","at":AT,"text":"我先运行测试。","model":"gpt-5.1-codex","phase":"commentary"},
                // Codex 認不得的命令（沒有分類）寫這一輪最新的思考標題。
                described(command("c1", "cargo test", "cargo test\n--all"), "写测试"),
                result("c1", false, Some("error: 1 failed")),
                tool("p1", "mcp__stitch__get_screen", "stitch · get_screen"),
                result("p1", true, Some("屏幕已生成")),
                tool("p2", "mcp__stitch__list_projects", "stitch · list_projects"),
                result("p2", false, Some("timeout")),
                tool("ws1", "WebSearch", "rust axum"),
                result("ws1", true, None),
                tool(&format!("search-{AT}-1"), "WebFetch", "https://example.com"),
                result(&format!("search-{AT}-1"), true, None),
                tool("v1", "Read", "logo.png"),
                {"kind":"result","uuid":"@0","at":AT,"id":"v1","ok":true,"image":true,"images":1},
                {"kind":"assistant","uuid":"plan1","at":AT,"text":"1. 写测试\n2. 修复","model":"gpt-5.1-codex","phase":"final"},
                {"kind":"tasks","at":AT,"items":[{"id":"0","subject":"写测试","status":"pending"},{"id":"1","subject":"修复","status":"pending"}]},
                {"kind":"compact","at":AT},
                {"kind":"turn","at":AT,"ms":64_000},
                {"kind":"error","at":AT,"text":"stream disconnected"},
                {"kind":"turn","at":AT,"ms":10_000},
            ])
        );
    }

    #[test]
    fn native_tool_search_pairs_results_across_pages_and_deduplicates() {
        let call = response(
            json!({"type":"tool_search_call","id":"native-search","call_id":"search-1","status":"completed","execution":"client","arguments":{"query":"example tools","limit":2}}),
        );
        let output = response(
            json!({"type":"tool_search_output","call_id":"search-1","status":"completed","tools":[
                {"type":"namespace","name":"example","description":"PRIVATE DEFINITION","tools":[{"type":"function","name":"lookup","description":"PRIVATE DEFINITION","parameters":{"type":"object"}}]},
                {"type":"function","name":"standalone"}
            ]}),
        );
        let shown = events(&[call.clone(), call, output.clone(), output.clone()]);
        let shown = shown.as_array().unwrap();
        assert_eq!(shown.len(), 2);
        assert_eq!(shown[0]["name"], "ToolSearch");
        assert_eq!(shown[0]["summary"], "example tools");
        assert_eq!(shown[1]["id"], "search-1");
        assert_eq!(shown[1]["ok"], true);
        assert!(!serde_json::to_string(shown)
            .unwrap()
            .contains("PRIVATE DEFINITION"));
        let later_page = events(&[output]);
        assert_eq!(later_page[0], shown[1]);
        assert!(serde_json::to_string(shown)
            .unwrap()
            .contains("example · lookup\\nstandalone"));
        let failed = events(&[response(
            json!({"type":"tool_search_output","call_id":"failed","status":"failed","tools":[]}),
        )]);
        assert_eq!(failed[0]["ok"], false);
    }

    #[test]
    fn records_written_by_0_170_0_keep_conversation_context_and_tool_search() {
        let lines: Vec<Value> = include_str!("testdata/0.170.0.jsonl")
            .lines()
            .map(|raw| serde_json::from_str(raw).unwrap())
            .collect();
        let shown = all_events(&lines);
        for kind in ["user", "assistant", "tool", "result", "status"] {
            assert!(shown.iter().any(|event| event["kind"] == kind), "{kind}");
        }
        assert!(shown
            .iter()
            .any(|event| event["kind"] == "status" && event["model"] == "auto/gpt-6.1-sol"));
        assert!(shown.iter().any(|event| event["kind"] == "status"
            && event["contextTokens"] == 26792
            && event["contextUsage"]["cacheRead"] == 3968));
        assert!(shown.iter().any(|event| event["name"] == "ToolSearch"));
        // 代理間訊息不是給使用者的回覆，也不能改變會話的忙閒或輪次。
        let internal: Vec<Value> = include_str!("testdata/agent-communication.jsonl")
            .lines()
            .map(|raw| serde_json::from_str(raw).unwrap())
            .collect();
        assert!(all_events(&internal).is_empty());
    }

    #[test]
    fn response_tool_calls_pair_with_their_outputs() {
        assert_eq!(
            events(&[
                line("session_meta", json!({"id":ID,"cwd":"/work/app"})),
                response(
                    json!({"type":"function_call","name":"shell","call_id":"s1","arguments":"{\"command\":[\"bash\",\"-lc\",\"ls -la\"],\"workdir\":\"/work/app\"}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"s1","output":"{\"output\":\"a.rs\\nb.rs\\n\",\"metadata\":{\"exit_code\":0,\"duration_seconds\":0.1}}"})
                ),
                response(
                    json!({"type":"function_call","name":"shell","call_id":"s2","arguments":"{\"command\":[\"git\",\"commit\",\"-m\",\"fix it\"]}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"s2","output":"Exit code: 1\nWall time: 0.2 seconds\nOutput:\nnothing to commit\n"})
                ),
                response(
                    json!({"type":"function_call","name":"exec_command","call_id":"e1","arguments":"{\"cmd\":\"npm test\",\"workdir\":\"/work/app\",\"yield_time_ms\":1000}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"e1","output":"Chunk ID: 1a2b\nWall time: 1.0 seconds\nProcess running with session ID 7\nOriginal token count: 3\nOutput:\nrunning\n"})
                ),
                response(
                    json!({"type":"function_call","name":"write_stdin","call_id":"w1","arguments":"{\"session_id\":7,\"chars\":\"\",\"yield_time_ms\":5000}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"w1","output":[{"type":"input_text","text":"Chunk ID: 3c4d\nWall time: 5.0 seconds\nProcess exited with code 2\nOriginal token count: 4\nOutput:\n2 failed\n"}]})
                ),
                response(
                    json!({"type":"local_shell_call","call_id":"l1","status":"completed","action":{"type":"exec","command":["sh","-c","pwd"],"working_directory":"/work/app"}})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"l1","output":"/work/app"})
                ),
                response(
                    json!({"type":"function_call","name":"update_plan","call_id":"u1","arguments":"{\"explanation\":\"\",\"plan\":[{\"step\":\"读代码\",\"status\":\"completed\"},{\"step\":\"改代码\",\"status\":\"in_progress\"},{\"step\":\" \",\"status\":\"pending\"}]}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"u1","output":"Plan updated"})
                ),
                // 程式碼模式的儲存格與等待不呈現。
                response(
                    json!({"type":"custom_tool_call","name":"exec","call_id":"x1","status":"completed","input":"const r = await tools.exec_command({cmd: 'ls'});"})
                ),
                response(
                    json!({"type":"custom_tool_call_output","call_id":"x1","output":[{"type":"input_text","text":"done"}]})
                ),
                response(
                    json!({"type":"function_call","name":"wait","call_id":"x2","arguments":"{\"cell_id\":\"1\"}"})
                ),
                response(json!({"type":"function_call_output","call_id":"x2","output":"done"})),
                response(
                    json!({"type":"function_call","name":"generate_screen","namespace":"mcp__stitch","call_id":"m1","arguments":"{\"prompt\":\"登录页\"}"})
                ),
                // 介面紀錄也寫了同一個 MCP 呼叫時略過。
                item(
                    json!({"type":"McpToolCall","id":"m1","server":"stitch","tool":"generate_screen","status":"completed","result":{"content":[]}})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"m1","output":[{"type":"input_text","text":"已生成"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]})
                ),
                response(
                    json!({"type":"function_call","name":"spawn_agent","namespace":"collaboration","call_id":"a1","arguments":"{\"agent_type\":\"explorer\",\"task_name\":\"找入口\",\"message\":\"找到 main 函数\"}"})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"a1","output":"{\"agent_id\":\"x\"}"})
                ),
                response(
                    json!({"type":"function_call","name":"view_image","call_id":"v1","arguments":"{\"path\":\"/work/app/shot.png\"}"})
                ),
                response(json!({"type":"function_call_output","call_id":"v1","output":"attached"})),
                response(
                    json!({"type":"function_call","name":"lookup","call_id":"g1","arguments":"{\"count\":2,\"query\":\"abc\"}"})
                ),
                response(json!({"type":"function_call_output","call_id":"g1","output":"ok"})),
                // 呼叫在讀取範圍之前：仍送出結果，有結束碼的視為命令。
                response(json!({"type":"function_call_output","call_id":"older","output":"see"})),
                response(
                    json!({"type":"function_call_output","call_id":"older2","output":"Exit code: 1\nWall time: 1 seconds\nOutput:\nfailed\n"})
                ),
            ]),
            json!([
                command("s1", "ls -la", "ls -la"),
                result("s1", true, Some("a.rs\nb.rs")),
                command("s2", "git commit -m 'fix it'", "git commit -m 'fix it'"),
                result("s2", false, Some("nothing to commit")),
                command("e1", "npm test", "npm test"),
                result("e1", true, Some("running")),
                tool("w1", "BashOutput", ""),
                result("w1", false, Some("2 failed")),
                command("l1", "pwd", "pwd"),
                result("l1", true, Some("/work/app")),
                {"kind":"tasks","at":AT,"items":[
                    {"id":"0","subject":"读代码","status":"completed"},
                    {"id":"1","subject":"改代码","status":"in_progress"}
                ]},
                tool("m1", "mcp__stitch__generate_screen", "stitch · generate_screen"),
                {"kind":"result","uuid":"@0","at":AT,"id":"m1","ok":true,"text":"已生成","image":true,"images":1},
                {"kind":"tool","at":AT,"id":"a1","name":"Agent","summary":"找入口","detail":"找到 main 函数"},
                result("a1", true, None),
                tool("v1", "Read", "shot.png"),
                {"kind":"result","at":AT,"id":"v1","ok":true,"image":true},
                tool("g1", "lookup", "abc"),
                result("g1", true, Some("ok")),
                result("older", true, Some("see")),
                result("older2", false, Some("failed")),
            ])
        );
    }

    #[test]
    fn patches_show_one_edit_per_file_with_diffs() {
        let patch = "*** Begin Patch\n*** Update File: src/lib.rs\n@@ fn main\n fn main() {\n-    old();\n+    new();\n }\n*** Add File: docs/new.md\n+# 标题\n+内容\n*** Delete File: old.txt\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n-x\n+y\n*** End Patch\n";
        let diff = |hunk: Value, added: u64, removed: u64| json!({"kind":"result","at":AT,"ok":true,"diff":[hunk],"added":added,"removed":removed});
        let with_id = |mut event: Value, id: &str| {
            event["id"] = json!(id);
            event
        };
        let produced = events(&[
            line("turn_context", json!({"cwd":"/work/app"})),
            response(
                json!({"type":"custom_tool_call","name":"apply_patch","call_id":"p1","status":"completed","input":patch}),
            ),
            // 介面紀錄有含行號的差異，取代從修補文字推算的版本。
            item(
                json!({"type":"FileChange","id":"p1","status":"completed","changes":{"/work/app/src/lib.rs":{"type":"update","unified_diff":"@@ -3,3 +3,3 @@ fn main\n fn main() {\n-    old();\n+    new();\n }\n","move_path":null}}}),
            ),
            response(
                json!({"type":"custom_tool_call_output","call_id":"p1","output":"Exit code: 0\nWall time: 0 seconds\nOutput:\nSuccess. Updated the following files:\nM src/lib.rs\nA docs/new.md\nD old.txt\nM b.txt\n"}),
            ),
            response(
                json!({"type":"custom_tool_call","name":"apply_patch","call_id":"p2","input":"*** Begin Patch\n*** Update File: missing.rs\n@@\n-a\n+b\n*** End Patch"}),
            ),
            response(
                json!({"type":"custom_tool_call_output","call_id":"p2","output":"apply_patch verification failed: Failed to find expected lines in missing.rs"}),
            ),
            // 程式碼模式的修改只有介面紀錄。
            item(
                json!({"type":"FileChange","id":"f1","status":"completed","changes":{
                    "/work/app/gone.rs":{"type":"delete","content":"x\ny\n"},
                    "/work/app/new.rs":{"type":"add","content":"fn a() {}\n"}
                }}),
            ),
            // 舊版的修補事件（以 call_id 對應）。
            event(
                json!({"type":"patch_apply_begin","call_id":"q1","auto_approved":true,"changes":{"/work/app/c.rs":{"update":{"unified_diff":"@@ -1 +1 @@\n-a\n+b\n","move_path":null}}}}),
            ),
            event(
                json!({"type":"patch_apply_end","call_id":"q1","stdout":"","stderr":"","success":true}),
            ),
        ]);
        assert_eq!(
            produced,
            json!([
                tool("p1#0", "Edit", "src/lib.rs"),
                tool("p1#1", "Write", "docs/new.md"),
                tool("p1#2", "Edit", "old.txt"),
                tool("p1#3", "Edit", "a.txt → b.txt"),
                with_id(diff(json!({"oldStart":3,"oldLines":3,"newStart":3,"newLines":3,"lines":[" fn main() {","-    old();","+    new();"," }"]}), 1, 1), "p1#0"),
                with_id(diff(json!({"oldStart":0,"oldLines":0,"newStart":1,"newLines":2,"lines":["+# 标题","+内容"]}), 2, 0), "p1#1"),
                {"kind":"result","at":AT,"id":"p1#2","ok":true,"added":0,"removed":0},
                with_id(diff(json!({"oldStart":0,"oldLines":1,"newStart":0,"newLines":1,"lines":["-x","+y"]}), 1, 1), "p1#3"),
                tool("p2", "Edit", "missing.rs"),
                result("p2", false, Some("apply_patch verification failed: Failed to find expected lines in missing.rs")),
                tool("f1#0", "Edit", "gone.rs"),
                tool("f1#1", "Write", "new.rs"),
                with_id(diff(json!({"oldStart":1,"oldLines":2,"newStart":0,"newLines":0,"lines":["-x","-y"]}), 0, 2), "f1#0"),
                with_id(diff(json!({"oldStart":0,"oldLines":0,"newStart":1,"newLines":1,"lines":["+fn a() {}"]}), 1, 0), "f1#1"),
                tool("q1", "Edit", "c.rs"),
                with_id(diff(json!({"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["-a","+b"]}), 1, 1), "q1"),
            ])
        );

        // 超過 300 行只保留開頭，增減行數仍以全文計算。
        let big = (0..450)
            .map(|index| format!("+line{index}\n"))
            .collect::<String>();
        let produced = events(&[
            response(
                json!({"type":"custom_tool_call","name":"apply_patch","call_id":"p3","input":format!("*** Begin Patch\n*** Add File: big.txt\n{big}*** End Patch")}),
            ),
            response(
                json!({"type":"custom_tool_call_output","call_id":"p3","output":"{\"output\":\"Success. Updated the following files:\\nA big.txt\\n\",\"metadata\":{\"exit_code\":0}}"}),
            ),
        ]);
        let result = &produced[1];
        assert_eq!(result["diff"][0]["lines"].as_array().unwrap().len(), 300);
        assert_eq!(result["diff"][0]["newLines"], 450);
        assert_eq!(
            (&result["added"], &result["truncated"]),
            (&json!(450), &json!(true))
        );
    }

    #[test]
    fn shell_patches_and_legacy_exec_events() {
        let patch = "*** Begin Patch\n*** Update File: a.rs\n@@\n-x\n+y\n*** End Patch";
        let edited = |id: &str, start: u64| json!({"kind":"result","at":AT,"id":id,"ok":true,"diff":[{"oldStart":start,"oldLines":1,"newStart":start,"newLines":1,"lines":["-x","+y"]}],"added":1,"removed":1});
        assert_eq!(
            events(&[
                line("session_meta", json!({"id":ID,"cwd":"/work/app"})),
                // 舊版經由殼層工具呼叫 apply_patch。
                response(
                    json!({"type":"function_call","name":"shell","call_id":"s1","arguments":json!({"command":["apply_patch",patch]}).to_string()})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"s1","output":"{\"output\":\"Success. Updated the following files:\\nM a.rs\\n\",\"metadata\":{\"exit_code\":0}}"})
                ),
                // exec_command 的 heredoc；介面紀錄補上行號。
                response(
                    json!({"type":"function_call","name":"exec_command","call_id":"e1","arguments":json!({"cmd":format!("apply_patch <<'EOF'\n{patch}\nEOF")}).to_string()})
                ),
                item(
                    json!({"type":"FileChange","id":"e1","status":"completed","changes":{"/work/app/a.rs":{"type":"update","unified_diff":"@@ -7 +7 @@\n-x\n+y\n","move_path":null}}})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"e1","output":"Chunk ID: 1\nWall time: 0.1 seconds\nProcess exited with code 0\nOutput:\nSuccess.\n"})
                ),
                // 舊版的命令事件與 function_call 是同一個呼叫：只呈現一次，結果取先到的一筆。
                response(
                    json!({"type":"function_call","name":"shell","call_id":"s2","arguments":"{\"command\":[\"bash\",\"-lc\",\"make\"]}"})
                ),
                event(
                    json!({"type":"exec_command_begin","call_id":"s2","command":["bash","-lc","make"],"cwd":"/work/app"})
                ),
                event(
                    json!({"type":"exec_command_end","call_id":"s2","stdout":"","stderr":"boom\n","exit_code":2})
                ),
                response(
                    json!({"type":"function_call_output","call_id":"s2","output":"{\"output\":\"boom\",\"metadata\":{\"exit_code\":2}}"})
                ),
                event(
                    json!({"type":"exec_command_begin","call_id":"s3","command":["ls"],"cwd":"/work/app"})
                ),
                event(
                    json!({"type":"exec_command_end","call_id":"s3","aggregated_output":"a\n","exit_code":0})
                ),
            ]),
            json!([
                tool("s1", "Edit", "a.rs"),
                edited("s1", 0),
                tool("e1", "Edit", "a.rs"),
                edited("e1", 7),
                command("s2", "make", "make"),
                result("s2", false, Some("boom")),
                command("s3", "ls", "ls"),
                result("s3", true, Some("a")),
            ])
        );
    }

    #[test]
    fn a_turn_written_by_0_166_0_reads_in_full() {
        // 真實紀錄（已去除內容）：列出檔案、以 exec_command 執行 apply_patch、開一個子代理並等它回來。
        let lines: Vec<Value> = include_str!("testdata/0.166.0-parent.jsonl")
            .lines()
            .map(|raw| serde_json::from_str(raw).unwrap())
            .collect();
        // 每次回應的用量（token_usage_record）與給模型的背景資訊（world_state）不產生事件，也不影響其他事件；
        // 思考的用時從上一行的時間算起，少了這兩種行會差幾毫秒，不比較。
        let compared = |lines: &[Value]| -> Vec<Value> {
            all_events(lines)
                .into_iter()
                .map(|mut event| {
                    if event["kind"] == "thinking" {
                        event.as_object_mut().unwrap().remove("ms");
                    }
                    event
                })
                .collect()
        };
        let without: Vec<Value> = lines
            .iter()
            .filter(|line| {
                !matches!(
                    line["type"].as_str(),
                    Some("token_usage_record" | "world_state")
                )
            })
            .cloned()
            .collect();
        assert!(without.len() < lines.len());
        assert_eq!(compared(&lines), compared(&without));

        let events = events(&lines);
        let events = events.as_array().unwrap();
        let outline: Vec<String> = events
            .iter()
            .map(|event| match event["kind"].as_str().unwrap() {
                "tool" => format!("tool {} {}", event["name"], event["summary"]),
                "result" => format!("result {}", event["ok"]),
                kind => kind.to_string(),
            })
            .collect();
        assert_eq!(
            outline,
            [
                "user",
                "thinking",
                "assistant",
                r#"tool "Bash" "ls -la""#,
                "describe",
                "result true",
                "thinking",
                "assistant",
                r#"tool "Edit" "note.txt""#,
                "result true",
                "thinking",
                "assistant",
                r#"tool "Agent" """#,
                "result true",
                "thinking",
                "thinking",
                "assistant",
                "turn",
            ]
        );
        // exec_command 的輸出有兩層表頭（外層沒有結束碼）：照 apply_patch 自己的結束碼算成功，
        // 附上介面紀錄裡的差異。
        let patch = events
            .iter()
            .find(|event| {
                event["kind"] == "result" && event["id"] == "call_LkWDyjkDKqyhDxeAYFMES7D1"
            })
            .unwrap();
        assert_eq!(
            patch["diff"],
            json!([{"oldStart":1,"oldLines":1,"newStart":1,"newLines":2,"lines":[" hello","+world"]}])
        );
        assert_eq!((&patch["added"], &patch["removed"]), (&json!(1), &json!(0)));
        // 一輪的用量照 token_count 算，每次回應只算一次。
        let turn = events.last().unwrap();
        assert_eq!(turn["tokens"]["replies"], 5);
        assert_eq!(
            (
                &turn["tokens"]["input"],
                &turn["tokens"]["cacheRead"],
                &turn["tokens"]["output"]
            ),
            (&json!(20_248), &json!(28_416), &json!(692))
        );
    }

    #[test]
    fn status_speed_follows_the_service_tier() {
        // Codex 0.166 的設定事件：/fast 開著是 priority，關掉是 default。
        let settings = |tier: &str| {
            event(
                json!({"type":"thread_settings_applied","thread_settings":{"model":"gpt-6.1-sol","service_tier":tier,"approval_policy":"on-request"}}),
            )
        };
        let speeds = statuses(&[settings("priority"), settings("default")])
            .into_iter()
            .map(|status| status["speed"].clone())
            .collect::<Vec<_>>();
        assert_eq!(speeds, [json!("fast"), json!("standard")]);
        assert_eq!(speed_of("fast"), "fast");
        assert_eq!(speed_of("flex"), "standard");
    }

    #[test]
    fn status_follows_settings_usage_and_plan_limits() {
        let usage = |rate_limits: Value| {
            event(
                json!({"type":"token_count","info":{"total_token_usage":{"input_tokens":9000},"last_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":100},"model_context_window":272_000},"rate_limits":rate_limits}),
            )
        };
        let limits = json!([
            {"kind":"five_hour","usedPercent":12.5,"resetsAt":1_792_050_000u64,"windowMinutes":300},
            {"kind":"seven_day","usedPercent":40.0,"resetsAt":1_792_600_000u64,"windowMinutes":10_080}
        ]);
        assert_eq!(
            statuses(&[
                line(
                    "turn_context",
                    json!({"cwd":"/work/app","model":"gpt-5.1-codex-max","effort":"xhigh","approval_policy":"never","sandbox_policy":{"type":"danger-full-access"}})
                ),
                usage(
                    json!({"limit_id":"codex","secondary":{"used_percent":40.0,"window_minutes":10_080,"resets_at":1_792_600_000u64},"primary":{"used_percent":12.5,"window_minutes":300,"resets_at":1_792_050_000u64}})
                ),
                // 內容相同不再送出；沒有額度或其他額度的紀錄保留已知數值。
                usage(json!({"limit_id":"codex","primary":null,"secondary":null})),
                usage(
                    json!({"limit_id":"premium","primary":{"used_percent":99.0,"window_minutes":300}})
                ),
                event(
                    json!({"type":"thread_settings_applied","thread_settings":{"model":"gpt-5.1-codex-max","reasoning_effort":"low","approval_policy":"on-request","approvals_reviewer":"user","permission_profile":{"type":"managed","file_system":{"type":"restricted","entries":[{"access":"read"},{"access":"write"}]}}}})
                ),
            ]),
            vec![
                json!({"kind":"status","model":"gpt-5.1-codex-max","modelName":"GPT-5.1-Codex-Max","effort":"xhigh","permissionMode":"full-access"}),
                json!({"kind":"status","model":"gpt-5.1-codex-max","modelName":"GPT-5.1-Codex-Max","effort":"xhigh","permissionMode":"full-access","contextTokens":5000,"contextUsage":{"input":1000,"cacheRead":4000,"cacheWrite":0,"output":100},"contextWindow":272_000,"limits":limits}),
                json!({"kind":"status","model":"gpt-5.1-codex-max","modelName":"GPT-5.1-Codex-Max","effort":"low","permissionMode":"on-request","contextTokens":5000,"contextUsage":{"input":1000,"cacheRead":4000,"cacheWrite":0,"output":100},"contextWindow":272_000,"limits":limits}),
            ]
        );
        assert_eq!(model_name("gpt-5"), "GPT-5");
        let read_only = json!({"type":"managed","file_system":{"entries":[{"access":"read"}]}});
        assert_eq!(profile_sandbox(&read_only).as_deref(), Some("read-only"));
        assert_eq!(
            permission_mode(
                Some("on-request"),
                Some("workspace-write"),
                Some("auto_review")
            )
            .as_deref(),
            Some("auto-review")
        );
        assert_eq!(
            permission_mode(Some("on-request"), Some("read-only"), Some("user")).as_deref(),
            Some("read-only")
        );
        assert_eq!(
            permission_mode(Some("on-request"), Some("workspace-write"), None).as_deref(),
            Some("on-request")
        );
        assert_eq!(model_name("o3"), "o3");
        assert_eq!(model_name("sub2/gpt-6.1-sol"), "GPT-6.1-Sol");
        // 較早的格式：剩餘秒數依該行時間換算、攤平的欄位、無法辨識長度時以欄位名稱表示。
        let value = |limits: Vec<Limit>| serde_json::to_value(limits).unwrap();
        assert_eq!(
            value(rate_limits(
                &json!({"primary":{"used_percent":5.0,"window_minutes":299,"resets_in_seconds":600},"secondary":{"used_percent":150.0,"window_minutes":43_200}}),
                Some(AT),
            )),
            json!([
                {"kind":"five_hour","usedPercent":5.0,"resetsAt":1_792_049_126u64,"windowMinutes":299},
                {"kind":"secondary","usedPercent":100.0,"windowMinutes":43_200}
            ])
        );
        assert_eq!(
            value(rate_limits(
                &json!({"primary_used_percent":20.0,"secondary_used_percent":3.5,"primary_window_minutes":300,"secondary_window_minutes":10_080}),
                None,
            )),
            json!([
                {"kind":"five_hour","usedPercent":20.0,"windowMinutes":300},
                {"kind":"seven_day","usedPercent":3.5,"windowMinutes":10_080}
            ])
        );
        assert!(rate_limits(&json!(null), Some(AT)).is_empty());
    }

    #[test]
    fn invalid_lines_are_skipped() {
        let mut parser = Parser::new(None);
        let mut out = Vec::new();
        parser.line(b"{not json", &mut out);
        parser.line(b"[1,2,3]", &mut out);
        parser.line(b"{\"type\":\"event_msg\"}", &mut out);
        parser.line(b"{\"type\":\"mystery\",\"payload\":{}}", &mut out);
        parser.line(b"{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"y\"}}", &mut out);
        assert!(out.is_empty());
    }

    #[test]
    fn resume_ids_come_only_from_an_explicit_resume() {
        let args = |values: &[&str]| {
            values
                .iter()
                .map(|value| value.to_string())
                .collect::<Vec<_>>()
        };
        let upper = ID.to_uppercase();
        for given in [
            vec!["resume", ID],
            vec!["resume", upper.as_str()],
            vec!["-m", "gpt-5", "resume", "--search", ID, "继续"],
            vec!["--config", "a=b", "resume", "-c", "x=y", ID],
        ] {
            assert_eq!(resume_id(&args(&given)), Some(ID.into()), "{given:?}");
        }
        for given in [
            vec!["resume", "--last"],
            vec!["resume"],
            vec!["resume", "--last", ID],
            vec!["resume", "not-a-uuid"],
            vec!["exec", "resume", ID],
            vec![ID],
            vec!["fork", ID],
            vec!["--", "resume", ID],
            vec!["-m", "resume", ID],
        ] {
            assert_eq!(resume_id(&args(&given)), None, "{given:?}");
        }
    }

    #[test]
    fn locate_searches_sessions_then_archived() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/15");
        fs::create_dir_all(&day).unwrap();
        let name = format!("rollout-2026-10-15T07-15-26-{ID}.jsonl");
        fs::write(day.join(&name), "{}\n").unwrap();
        fs::write(day.join("notes.jsonl"), "{}\n").unwrap();
        assert_eq!(rollout_id(&name), Some(ID.into()));
        assert_eq!(rollout_id(&format!("rollout-{ID}.jsonl")), None);
        assert_eq!(
            rollout_id(&format!("rollout-2026-10-15T07-15-26-{ID}.json")),
            None
        );
        assert_eq!(
            rollout_id("rollout-2026-10-15T07-15-26-0199e3a1-5d55-7c1d-9a39-2f1f0e3b7a1x.jsonl"),
            None
        );
        assert_eq!(locate(home.path(), ID), Some(day.join(&name)));
        assert_eq!(
            locate(home.path(), &ID.to_uppercase()),
            Some(day.join(&name))
        );
        assert_eq!(
            rollouts(home.path()),
            vec![(day.join(&name), ID.to_string())]
        );
        // 封存後原路徑不在了，重新尋找。
        let archived = home.path().join("archived_sessions");
        fs::create_dir_all(&archived).unwrap();
        fs::rename(day.join(&name), archived.join(&name)).unwrap();
        assert_eq!(locate(home.path(), ID), Some(archived.join(&name)));
        assert_eq!(locate(home.path(), OTHER), None);
        assert_eq!(locate(home.path(), "../../etc/passwd"), None);
    }

    #[test]
    fn windows_follow_complete_lines_like_claude_transcripts() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rollout.jsonl");
        let prompt = |index: usize| {
            format!(
                "{}\n",
                item(
                    json!({"type":"UserMessage","id":format!("u{index}"),"content":[{"type":"text","text":format!("prompt {index}")}]})
                )
            )
        };
        let first = [prompt(0), prompt(1)].concat();
        let next = prompt(2);
        fs::write(&path, format!("{first}{}", &next[..10])).unwrap();
        let limits = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let texts = |page: &Page| {
            page.events
                .iter()
                .filter_map(|event| match event {
                    Event::User { text, .. } => Some(text.clone()),
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        let page = read(&path, Window::Tail, &limits, Some("/work/app")).unwrap();
        assert_eq!(
            (page.start, page.cursor, page.more),
            (0, first.len() as u64, false)
        );
        assert_eq!(texts(&page), ["prompt 0", "prompt 1"]);
        assert_eq!(page.rounds_before, Some(0));
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        file.write_all(next[10..].as_bytes()).unwrap();
        let page = read(&path, Window::After(first.len() as u64), &limits, None).unwrap();
        assert_eq!(texts(&page), ["prompt 2"]);
        // 跳轉點：這一段之前還有兩輪（掃描接著上次掃到的地方往下）。
        assert_eq!(page.rounds_before, Some(2));
        let page = read(
            &path,
            Window::Before(first.len() as u64),
            &Limits {
                window: prompt(1).len() as u64,
                ..limits
            },
            None,
        )
        .unwrap();
        assert_eq!((page.start, page.more), (prompt(0).len() as u64, true));
        assert_eq!(texts(&page), ["prompt 1"]);
    }

    #[test]
    fn incremental_reads_pair_calls_across_pages() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rollout.jsonl");
        let text = |values: &[Value]| {
            values
                .iter()
                .map(|value| format!("{value}\n"))
                .collect::<String>()
        };
        let head = text(&[
            line(
                "turn_context",
                json!({"cwd":"/work/app","model":"gpt-5-codex","effort":"high","approval_policy":"on-request"}),
            ),
            response(
                json!({"type":"custom_tool_call","name":"apply_patch","call_id":"p1","input":"*** Begin Patch\n*** Update File: a.rs\n@@\n-x\n+y\n*** Update File: b.rs\n@@\n-1\n+2\n*** End Patch"}),
            ),
        ]);
        let tail = text(&[
            item(
                json!({"type":"FileChange","id":"p1","status":"completed","changes":{
                    "/work/app/a.rs":{"type":"update","unified_diff":"@@ -4 +4 @@\n-x\n+y\n","move_path":null},
                    "/work/app/b.rs":{"type":"update","unified_diff":"@@ -9 +9 @@\n-1\n+2\n","move_path":null}
                }}),
            ),
            response(
                json!({"type":"custom_tool_call_output","call_id":"p1","output":"Exit code: 0\nWall time: 0 seconds\nOutput:\nSuccess.\n"}),
            ),
        ]);
        fs::write(&path, &head).unwrap();
        let limits = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let kinds = |page: &Page| {
            page.events
                .iter()
                .map(|event| {
                    let value = serde_json::to_value(event).unwrap();
                    format!(
                        "{}:{}",
                        value["kind"].as_str().unwrap(),
                        value["id"].as_str().unwrap_or("")
                    )
                })
                .collect::<Vec<_>>()
        };
        let first = read(&path, Window::Tail, &limits, None).unwrap();
        assert_eq!(kinds(&first), ["status:", "tool:p1#0", "tool:p1#1"]);
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        file.write_all(tail.as_bytes()).unwrap();
        // 下一次讀取只有介面紀錄與輸出：預讀之前的呼叫，結果附上精確差異，工具不重複、狀態不重送。
        let next = read(&path, Window::After(first.cursor), &limits, None).unwrap();
        assert_eq!(kinds(&next), ["result:p1#0", "result:p1#1"]);
        let diff = serde_json::to_value(&next.events[1]).unwrap();
        assert_eq!(diff["diff"][0]["oldStart"], 9);
        // 初始視窗從中間開始時，先送出預讀得到的設定。
        let small = Limits {
            window: tail.len() as u64,
            ..limits
        };
        let page = read(&path, Window::Tail, &small, None).unwrap();
        assert_eq!(page.start, head.len() as u64);
        assert_eq!(kinds(&page), ["status:", "result:p1#0", "result:p1#1"]);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn open_rollout_follows_writable_descriptors_in_the_process_tree() {
        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/15");
        fs::create_dir_all(&day).unwrap();
        let own = day.join(format!("rollout-2026-10-15T07-15-26-{ID}.jsonl"));
        let side = day.join(format!("rollout-2026-10-15T07-16-00-{OTHER}.jsonl"));
        fs::write(
            &own,
            format!(
                "{}\n",
                line(
                    "session_meta",
                    json!({"id":ID,"cwd":"/work/app","source":"cli"})
                )
            ),
        )
        .unwrap();
        fs::write(&side, format!("{}\n", line("session_meta", json!({"id":OTHER,"cwd":"/work/app","source":{"subagent":{"other":"x"}},"thread_source":"subagent"})))).unwrap();
        // 唯讀開啟（例如瀏覽舊對話）不算。
        let _reader = File::open(&own).unwrap();
        assert_eq!(open_rollout(std::process::id(), home.path()), None);
        // 子孫程序以附加模式開著兩份紀錄：使用者自己的執行緒優先於子代理。
        let mut child = std::process::Command::new("sh")
            .arg("-c")
            .arg("exec 3>>\"$1\" 4>>\"$2\"; sleep 30")
            .arg("sh")
            .arg(&own)
            .arg(&side)
            .spawn()
            .unwrap();
        let found = (0..200).find_map(|_| {
            std::thread::sleep(std::time::Duration::from_millis(10));
            open_rollout(std::process::id(), home.path())
        });
        let _ = child.kill();
        let _ = child.wait();
        // 系統回報的是真實路徑（macOS 的暫存目錄 /var 是 /private/var 的連結）。
        assert_eq!(
            found,
            Some((ID.to_string(), fs::canonicalize(&own).unwrap()))
        );
        assert_eq!(open_rollout(u32::MAX, home.path()), None);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn open_rollout_cache_hits_single_pid_handles_rotation_and_falls_back_on_dead_child() {
        use std::time::{Duration, Instant, UNIX_EPOCH};

        struct ChildGuard(Vec<std::process::Child>);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                for child in &mut self.0 {
                    let _ = child.kill();
                    let _ = child.wait();
                }
            }
        }

        const NEXT: &str = "0199e3a3-1111-7222-8333-444455556666";
        const FALLBACK: &str = "0199e3a4-7777-7888-9999-aaaabbbbcccc";

        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/15");
        fs::create_dir_all(&day).unwrap();
        let first = day.join(format!("rollout-2026-10-15T07-15-26-{ID}.jsonl"));
        let rotated = day.join(format!("rollout-2026-10-15T07-20-00-{NEXT}.jsonl"));
        let side = day.join(format!("rollout-2026-10-15T07-21-00-{OTHER}.jsonl"));
        let replacement = day.join(format!("rollout-2026-10-15T07-25-00-{FALLBACK}.jsonl"));
        let flag = home.path().join("rotate.flag");

        for (path, id, is_side, secs) in [
            (&first, ID, false, 1_700_000_100),
            (&rotated, NEXT, false, 1_700_000_200),
            (&side, OTHER, true, 1_700_000_300),
            (&replacement, FALLBACK, false, 1_700_000_400),
        ] {
            let payload = if is_side {
                json!({"id": id, "cwd": "/work/app", "source": {"subagent": {"other": "x"}}, "thread_source": "subagent"})
            } else {
                json!({"id": id, "cwd": "/work/app", "source": "cli"})
            };
            fs::write(path, format!("{}\n", line("session_meta", payload))).unwrap();
            File::options()
                .write(true)
                .open(path)
                .unwrap()
                .set_modified(UNIX_EPOCH + Duration::from_secs(secs))
                .unwrap();
        }

        // 外層 wrapper 程序（模擬啟動器）啟動內層子程序持有 rollout，收到旗標檔後切換至新 rollout 與子代理 rollout。
        let wrapper = std::process::Command::new("sh")
            .arg("-c")
            .arg(
                "sh -c 'exec 3>>\"$1\"; while [ ! -f \"$4\" ]; do sleep 0.02; done; exec 3>&- 4>>\"$2\" 5>>\"$3\"; sleep 30' sh \"$1\" \"$2\" \"$3\" \"$4\" &
                 child=$!
                 wait \"$child\" 2>/dev/null || true
                 exec 6>>\"$5\"
                 sleep 30",
            )
            .arg("sh")
            .arg(&first)
            .arg(&rotated)
            .arg(&side)
            .arg(&flag)
            .arg(&replacement)
            .spawn()
            .unwrap();
        let root_pid = wrapper.id();
        let mut guard = ChildGuard(vec![wrapper]);

        let wait_for = |expected_id: &str| {
            let deadline = Instant::now() + Duration::from_secs(30);
            loop {
                if let Some((id, path)) = open_rollout(root_pid, home.path()) {
                    if id == expected_id {
                        return (id, path);
                    }
                }
                assert!(Instant::now() < deadline, "等待 rollout {expected_id} 逾時");
                std::thread::sleep(Duration::from_millis(15));
            }
        };

        let (_, first_real) = wait_for(ID);
        assert_eq!(first_real, fs::canonicalize(&first).unwrap());
        let child_pid = open_rollout_cache()
            .lock()
            .unwrap()
            .get(&root_pid)
            .unwrap()
            .child_pid;
        assert_ne!(child_pid, root_pid, "快取應記錄實際持有描述元的子程序 PID");

        // 1. 快取命中：連續查詢不再掃描全機程序樹。
        let scans_before = rollout_tree_scans(root_pid);
        for _ in 0..5 {
            assert_eq!(
                open_rollout(root_pid, home.path()),
                Some((ID.to_string(), first_real.clone()))
            );
        }
        assert_eq!(
            rollout_tree_scans(root_pid),
            scans_before,
            "快取命中時不得觸發 process_tree 掃描"
        );

        // 2. 同一子程序切換至新 rollout（並同時開著較晚修改的子代理 rollout）：快取路徑直接檢出新主對話且不掃程序樹。
        fs::write(&flag, "1").unwrap();
        File::options()
            .write(true)
            .open(&rotated)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_200))
            .unwrap();
        File::options()
            .write(true)
            .open(&side)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_300))
            .unwrap();
        let (_, rotated_real) = wait_for(NEXT);
        assert_eq!(rotated_real, fs::canonicalize(&rotated).unwrap());
        assert_eq!(
            rollout_tree_scans(root_pid),
            scans_before,
            "同一子程序切換 rollout 時應走單一 PID 快取路徑"
        );

        // 3. 子程序結束後退回完整程序樹探索，改綁定外層程序新開啟的 rollout；整個樹結束後移除快取。
        unsafe {
            libc::kill(child_pid as libc::pid_t, libc::SIGKILL);
        }
        let (_, replacement_real) = wait_for(FALLBACK);
        assert_eq!(replacement_real, fs::canonicalize(&replacement).unwrap());
        assert!(
            rollout_tree_scans(root_pid) > scans_before,
            "舊子程序結束後應退回完整程序樹探索"
        );

        for proc in &mut guard.0 {
            let _ = proc.kill();
            let _ = proc.wait();
        }
        assert_eq!(open_rollout(root_pid, home.path()), None);
        assert!(!open_rollout_cache().lock().unwrap().contains_key(&root_pid));
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn open_rollout_waits_for_complete_first_line_before_caching_or_switching() {
        use std::io::Write as _;
        use std::time::{Duration, Instant, UNIX_EPOCH};

        struct ChildGuard(std::process::Child);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }

        const COLD_OWN: &str = "0199e3a5-0000-7111-8222-333344445555";
        const COLD_SIDE: &str = "0199e3a6-0000-7111-8222-666677778888";

        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/15");
        fs::create_dir_all(&day).unwrap();
        let own = day.join(format!("rollout-2026-10-15T07-15-26-{ID}.jsonl"));
        let side = day.join(format!("rollout-2026-10-15T07-21-00-{OTHER}.jsonl"));
        let side_flag = home.path().join("open-side.flag");
        let side_ready = home.path().join("side-opened.flag");

        fs::write(
            &own,
            format!(
                "{}\n",
                line(
                    "session_meta",
                    json!({"id": ID, "cwd": "/work/app", "source": "cli"})
                )
            ),
        )
        .unwrap();
        File::options()
            .write(true)
            .open(&own)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_100))
            .unwrap();

        // 子代理紀錄剛建立時首行只寫到一半（尚無換行），且修改時間晚於主對話。
        let full_side_line = format!(
            "{}\n",
            line(
                "session_meta",
                json!({
                    "id": OTHER,
                    "cwd": "/work/app",
                    "source": {"subagent": {"other": "x"}},
                    "thread_source": "subagent"
                })
            )
        );
        let split_at = full_side_line.len() / 2;
        fs::write(&side, &full_side_line.as_bytes()[..split_at]).unwrap();
        File::options()
            .write(true)
            .open(&side)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_300))
            .unwrap();

        // 1. 快取路徑：先綁定主對話，之後同程序開啟首行尚未寫完的子代理紀錄。
        let child = std::process::Command::new("sh")
            .arg("-c")
            .arg(
                "exec 3>>\"$1\"; while [ ! -f \"$3\" ]; do sleep 0.01; done; exec 4>>\"$2\"; : > \"$4\"; sleep 30",
            )
            .arg("sh")
            .arg(&own)
            .arg(&side)
            .arg(&side_flag)
            .arg(&side_ready)
            .spawn()
            .unwrap();
        let pid = child.id();
        let _guard = ChildGuard(child);

        let own_real = fs::canonicalize(&own).unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            if open_rollout(pid, home.path()) == Some((ID.to_string(), own_real.clone())) {
                break;
            }
            assert!(Instant::now() < deadline, "等待主對話綁定逾時");
            std::thread::sleep(Duration::from_millis(10));
        }

        fs::write(&side_flag, "1").unwrap();
        while !side_ready.exists() {
            assert!(Instant::now() < deadline, "等待子代理開啟描述元逾時");
            std::thread::sleep(Duration::from_millis(10));
        }
        File::options()
            .write(true)
            .open(&side)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_300))
            .unwrap();

        // 首行未完成時不得切換到子代理紀錄，亦不得寫入確定快取。
        assert_eq!(
            open_rollout(pid, home.path()),
            Some((ID.to_string(), own_real.clone())),
            "子代理首行尚未寫完時不得誤切離開目前的主對話"
        );

        // 補完子代理首行後，下一次查詢應辨識出子代理並維持在主對話。
        {
            let mut f = File::options().append(true).open(&side).unwrap();
            f.write_all(&full_side_line.as_bytes()[split_at..]).unwrap();
            f.flush().unwrap();
            f.set_modified(UNIX_EPOCH + Duration::from_secs(1_700_000_400))
                .unwrap();
        }
        assert_eq!(
            open_rollout(pid, home.path()),
            Some((ID.to_string(), own_real)),
            "子代理首行寫完後仍須維持在主對話，不得因先前未讀完而誤當成主對話快取"
        );

        // 2. 冷啟動路徑：首次掃描時主對話與半行子代理同時開著，也不得選中子代理。
        let cold_own = day.join(format!("rollout-2026-10-15T08-00-00-{COLD_OWN}.jsonl"));
        let cold_side = day.join(format!("rollout-2026-10-15T08-01-00-{COLD_SIDE}.jsonl"));
        fs::write(
            &cold_own,
            format!(
                "{}\n",
                line(
                    "session_meta",
                    json!({"id": COLD_OWN, "cwd": "/work/app", "source": "cli"})
                )
            ),
        )
        .unwrap();
        File::options()
            .write(true)
            .open(&cold_own)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_001_100))
            .unwrap();
        let cold_side_full = format!(
            "{}\n",
            line(
                "session_meta",
                json!({
                    "id": COLD_SIDE,
                    "cwd": "/work/app",
                    "source": {"subagent": "review"},
                    "thread_source": "guardian_review"
                })
            )
        );
        fs::write(&cold_side, &cold_side_full.as_bytes()[..40]).unwrap();
        File::options()
            .write(true)
            .open(&cold_side)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_001_300))
            .unwrap();
        let cold_ready = home.path().join("cold-ready.flag");
        let cold_child = std::process::Command::new("sh")
            .arg("-c")
            .arg("exec 3>>\"$1\" 4>>\"$2\"; : > \"$3\"; sleep 30")
            .arg("sh")
            .arg(&cold_own)
            .arg(&cold_side)
            .arg(&cold_ready)
            .spawn()
            .unwrap();
        let cold_pid = cold_child.id();
        let _cold_guard = ChildGuard(cold_child);
        while !cold_ready.exists() {
            assert!(Instant::now() < deadline, "等待冷啟動程序開啟描述元逾時");
            std::thread::sleep(Duration::from_millis(10));
        }
        File::options()
            .write(true)
            .open(&cold_side)
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_700_001_300))
            .unwrap();

        let cold_own_real = fs::canonicalize(&cold_own).unwrap();
        assert_eq!(
            open_rollout(cold_pid, home.path()),
            Some((COLD_OWN.to_string(), cold_own_real.clone())),
            "首次探索程序樹時遇到首行未完成的較新檔案，應保守留在已確認的主對話"
        );
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn open_rollout_caps_rereads_on_empty_or_corrupt_files_and_resumes_rotation_once_complete() {
        use std::io::Write as _;
        use std::time::{Duration, Instant, UNIX_EPOCH};

        struct ChildGuard(std::process::Child);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }

        const EMPTY_ID: &str = "0199e3a7-0000-7111-8222-111111111111";
        const STALLED_ID: &str = "0199e3a8-0000-7111-8222-222222222222";
        const CORRUPT_ID: &str = "0199e3a9-0000-7111-8222-333333333333";
        const OVERSIZE_ID: &str = "0199e3aa-0000-7111-8222-444444444444";
        const ROTATED_ID: &str = "0199e3ab-0000-7111-8222-555555555555";

        let home = tempfile::tempdir().unwrap();
        let day = home.path().join("sessions/2026/10/15");
        fs::create_dir_all(&day).unwrap();
        let own = day.join(format!("rollout-2026-10-15T07-15-26-{ID}.jsonl"));
        let empty = day.join(format!("rollout-2026-10-15T07-16-00-{EMPTY_ID}.jsonl"));
        let stalled = day.join(format!("rollout-2026-10-15T07-17-00-{STALLED_ID}.jsonl"));
        let corrupt = day.join(format!("rollout-2026-10-15T07-18-00-{CORRUPT_ID}.jsonl"));
        let oversize = day.join(format!("rollout-2026-10-15T07-19-00-{OVERSIZE_ID}.jsonl"));
        let rotated = day.join(format!("rollout-2026-10-15T07-25-00-{ROTATED_ID}.jsonl"));
        let rotate_flag = home.path().join("rotate.flag");
        let rotated_ready = home.path().join("rotated-ready.flag");
        let ready = home.path().join("ready.flag");

        fs::write(
            &own,
            format!(
                "{}\n",
                line(
                    "session_meta",
                    json!({"id": ID, "cwd": "/work/app", "source": "cli"})
                )
            ),
        )
        .unwrap();
        fs::write(&empty, b"").unwrap();
        fs::write(&stalled, vec![b' '; 512 * 1024]).unwrap();
        fs::write(&corrupt, b"{not-valid-json\n").unwrap();
        fs::write(&oversize, vec![b'x'; 1200 * 1024]).unwrap();

        let rotated_full = format!(
            "{}\n",
            line(
                "session_meta",
                json!({"id": ROTATED_ID, "cwd": "/work/app", "source": "cli"})
            )
        );
        fs::write(&rotated, &rotated_full.as_bytes()[..32]).unwrap();

        for (p, secs) in [
            (&own, 1_700_000_100),
            (&empty, 1_700_000_200),
            (&stalled, 1_700_000_300),
            (&corrupt, 1_700_000_400),
            (&oversize, 1_700_000_500),
            (&rotated, 1_700_000_600),
        ] {
            File::options()
                .write(true)
                .open(p)
                .unwrap()
                .set_modified(UNIX_EPOCH + Duration::from_secs(secs))
                .unwrap();
        }

        let child = std::process::Command::new("sh")
            .arg("-c")
            .arg(
                "exec 3>>\"$1\" 4>>\"$2\" 5>>\"$3\" 6>>\"$4\" 7>>\"$5\"; : > \"$8\"; \
                 while [ ! -f \"$6\" ]; do sleep 0.01; done; \
                 exec 3>&- 8>>\"$7\"; : > \"$9\"; sleep 30",
            )
            .arg("sh")
            .arg(&own)
            .arg(&empty)
            .arg(&stalled)
            .arg(&corrupt)
            .arg(&oversize)
            .arg(&rotate_flag)
            .arg(&rotated)
            .arg(&ready)
            .arg(&rotated_ready)
            .spawn()
            .unwrap();
        let pid = child.id();
        let _guard = ChildGuard(child);

        let deadline = Instant::now() + Duration::from_secs(10);
        while !ready.exists() {
            assert!(Instant::now() < deadline, "等待測試子程序就緒逾時");
            std::thread::sleep(Duration::from_millis(10));
        }

        let own_real = fs::canonicalize(&own).unwrap();
        let empty_real = fs::canonicalize(&empty).unwrap();
        let stalled_real = fs::canonicalize(&stalled).unwrap();
        let corrupt_real = fs::canonicalize(&corrupt).unwrap();
        let oversize_real = fs::canonicalize(&oversize).unwrap();
        let rotated_real = fs::canonicalize(&rotated).unwrap();

        // 首次查詢：忽略空檔、半行停滯檔、損壞首行與 >1 MiB 無換行檔，維持在主對話。
        assert_eq!(
            open_rollout(pid, home.path()),
            Some((ID.to_string(), own_real.clone()))
        );
        let stalled_read_once = first_line_bytes_read(&stalled_real);
        let corrupt_read_once = first_line_bytes_read(&corrupt_real);
        let oversize_read_once = first_line_bytes_read(&oversize_real);
        assert_eq!(first_line_bytes_read(&empty_real), 0, "空檔不應讀取內容");

        // 損壞首行的檔案即使後續不斷往檔尾附加大量內容，首行已確定損壞，不得每次重讀。
        {
            let mut f = File::options().append(true).open(&corrupt).unwrap();
            f.write_all(&vec![b'a'; 512 * 1024]).unwrap();
            f.write_all(b"\n").unwrap();
            f.flush().unwrap();
        }
        for _ in 0..10 {
            assert_eq!(
                open_rollout(pid, home.path()),
                Some((ID.to_string(), own_real.clone()))
            );
        }
        assert_eq!(first_line_bytes_read(&empty_real), 0);
        assert_eq!(
            first_line_bytes_read(&stalled_real),
            stalled_read_once,
            "長度未變的未完成首行不得重複讀取大量內容"
        );
        assert_eq!(
            first_line_bytes_read(&corrupt_real),
            corrupt_read_once,
            "首行已損壞的檔案後續附加內容時不得重複讀取首行"
        );
        assert_eq!(
            first_line_bytes_read(&oversize_real),
            oversize_read_once,
            "首行超過 1 MiB 無換行的損壞檔案不得每次重讀 1 MiB"
        );

        // 模擬 /new 關閉舊主對話、開啟首行尚未寫完的新主對話：完成前保守回傳 None，寫完後立即切換至新主對話。
        fs::write(&rotate_flag, "1").unwrap();
        while !rotated_ready.exists() {
            assert!(Instant::now() < deadline, "等待切換描述元逾時");
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            open_rollout(pid, home.path()),
            None,
            "唯一新主對話首行尚未寫完時應保守不綁定，待下一輪重判"
        );
        {
            let mut f = File::options().append(true).open(&rotated).unwrap();
            f.write_all(&rotated_full.as_bytes()[32..]).unwrap();
            f.flush().unwrap();
        }
        assert_eq!(
            open_rollout(pid, home.path()),
            Some((ROTATED_ID.to_string(), rotated_real))
        );
    }

    #[test]
    fn extension_search_shows_query_count_and_expandable_titles_with_domains() {
        let long_query = "q".repeat(SUMMARY_TEXT + 20);
        let events = all_events(&[
            item(json!({
                "type": "Extension",
                "id": "exec-1",
                "kind": "web.search",
                "query": "rust axum router",
                "action": {"type": "search", "query": "rust axum router"},
                "results": [
                    {"title": "Router [v0.8] *axum* #1", "domain": "docs.rs", "url": "https://docs.rs/axum(0.8)"},
                    {"title": "axum\nexamples", "url": "https://github.com/tokio-rs/axum"},
                    {"domain": "crates.io"}
                ]
            })),
            // 同一 id 重複寫入時不重複呈現。
            item(json!({
                "type": "Extension",
                "id": "exec-1",
                "action": {"type": "search", "query": "rust axum router"},
                "results": []
            })),
            // 打開網頁（openPage）呈現為 WebFetch，摘要取 action.url，展開仍顯示附帶結果。
            item(json!({
                "type": "Extension",
                "id": "exec-open-1",
                "kind": "web.search",
                "action": {"type": "openPage", "url": "https://docs.rs/axum"},
                "results": [
                    {"title": "Router in axum", "domain": "docs.rs", "url": "https://docs.rs/axum"}
                ]
            })),
            // 無結果清單與缺 id 時仍呈現查詢，且結果文字為空。
            item(json!({
                "type": "Extension",
                "action": {"type": "search", "queries": ["empty query"]},
                "results": []
            })),
            // 超長查詢截斷時保留完整結果數後綴，不會被 SUMMARY_TEXT 切掉尾字。
            item(json!({
                "type": "Extension",
                "id": "exec-long",
                "kind": "web.search",
                "query": long_query,
                "action": {"type": "search", "query": long_query},
                "results": vec![json!({"title": "A", "domain": "example.com"}); 18]
            })),
            // 未知 action.type 不應產生對話事件。
            item(json!({
                "type": "Extension",
                "id": "exec-unknown",
                "action": {"type": "browse_other", "url": "https://example.com"}
            })),
        ]);
        assert_eq!(events.len(), 8);
        assert_eq!(events[0]["kind"], "tool");
        assert_eq!(events[0]["id"], "exec-1");
        assert_eq!(events[0]["name"], "WebSearch");
        assert_eq!(events[0]["summary"], "rust axum router · 3 条结果");
        assert_eq!(events[1]["kind"], "result");
        assert_eq!(events[1]["id"], "exec-1");
        assert_eq!(events[1]["ok"], true);
        assert_eq!(
            events[1]["text"],
            "- [Router \\[v0.8\\] \\*axum\\* \\#1](https://docs.rs/axum%280.8%29) · docs.rs\n- [axum examples](https://github.com/tokio-rs/axum) · github.com\n- crates.io"
        );
        assert_eq!(events[2]["kind"], "tool");
        assert_eq!(events[2]["id"], "exec-open-1");
        assert_eq!(events[2]["name"], "WebFetch");
        assert_eq!(events[2]["summary"], "https://docs.rs/axum");
        assert_eq!(events[3]["kind"], "result");
        assert_eq!(
            events[3]["text"],
            "- [Router in axum](https://docs.rs/axum) · docs.rs"
        );
        assert_eq!(events[4]["kind"], "tool");
        assert_eq!(events[4]["name"], "WebSearch");
        assert_eq!(events[4]["summary"], "empty query");
        assert_eq!(events[5]["kind"], "result");
        assert!(events[5]["text"].is_null());
        assert_eq!(events[6]["kind"], "tool");
        let long_summary = events[6]["summary"].as_str().unwrap();
        assert!(
            long_summary.ends_with("… · 18 条结果"),
            "後綴不應被切掉：{long_summary}"
        );
        assert!(long_summary.chars().count() <= SUMMARY_TEXT);
    }

    #[test]
    fn sample_0_177_3_parses_extension_search_and_skips_noise() {
        let mut parser = Parser::new(None);
        let mut out = Vec::new();
        for raw in include_str!("testdata/0.177.3.jsonl").lines() {
            parser.line(raw.as_bytes(), &mut out);
        }
        let values: Vec<Value> = out
            .iter()
            .map(|ev| serde_json::to_value(ev).unwrap())
            .collect();
        let search_tool = values
            .iter()
            .find(|ev| ev["kind"] == "tool" && ev["id"] == "exec-search-1")
            .expect("0.177.3 樣本中的 Extension 搜尋應產出 WebSearch 工具事件");
        assert_eq!(search_tool["name"], "WebSearch");
        assert_eq!(search_tool["summary"], "rust axum router · 2 条结果");
        let search_result = values
            .iter()
            .find(|ev| ev["kind"] == "result" && ev["id"] == "exec-search-1")
            .expect("應產出對應的搜尋結果清單");
        assert_eq!(
            search_result["text"],
            "- [Router in axum - Rust](https://docs.rs/axum/latest/axum/struct.Router.html) · docs.rs\n- [tokio-rs/axum](https://github.com/tokio-rs/axum) · github.com"
        );
        let open_tool = values
            .iter()
            .find(|ev| ev["kind"] == "tool" && ev["id"] == "exec-open-1")
            .expect("0.177.3 樣本中的 Extension openPage 應產出 WebFetch 工具事件");
        assert_eq!(open_tool["name"], "WebFetch");
        assert_eq!(
            open_tool["summary"],
            "https://docs.rs/axum/latest/axum/struct.Router.html"
        );
        // raw_response_completed 與 configuration_update 不應產生錯誤或額外步驟。
        assert!(values
            .iter()
            .any(|ev| ev["kind"] == "assistant"
                && ev["text"] == "已查到 axum Router 的路由注册方式。"));
    }

    #[test]
    fn parse_reconnecting_extracts_attempt_and_ignores_other_stream_errors() {
        assert_eq!(
            parse_reconnecting("Reconnecting... 1/5"),
            Some(CliReconnecting {
                attempt: Some(1),
                max_attempts: Some(5),
            })
        );
        assert_eq!(
            parse_reconnecting(
                "Reconnecting... 3/5 (stream disconnected before completion: 2026/12/13)"
            ),
            Some(CliReconnecting {
                attempt: Some(3),
                max_attempts: Some(5),
            })
        );
        assert_eq!(
            parse_reconnecting("Server is busy, reconnecting 2/5"),
            Some(CliReconnecting {
                attempt: Some(2),
                max_attempts: Some(5),
            })
        );
        assert_eq!(
            parse_reconnecting("Reconnecting (2/4)"),
            Some(CliReconnecting {
                attempt: Some(2),
                max_attempts: Some(4),
            })
        );
        assert_eq!(
            parse_reconnecting("Reconnecting... waiting for network"),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );
        assert_eq!(
            parse_reconnecting("Reconnecting to server…"),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );
        assert_eq!(
            parse_reconnecting("Reconnecting... (error on 2026/12/13)"),
            Some(CliReconnecting {
                attempt: None,
                max_attempts: None,
            })
        );
        assert_eq!(
            parse_reconnecting("stream disconnected before completion"),
            None
        );
        assert_eq!(
            parse_reconnecting("exceeded retry limit, last status: 502"),
            None
        );
        // 錯誤詳情中夾帶 reconnecting 字樣時不得誤判為重連中。
        assert_eq!(
            parse_reconnecting("failed after reconnecting 1/5: connection refused"),
            None
        );
    }

    #[test]
    fn turn_activity_tracks_reconnecting_and_clears_on_normal_progress_or_turn_end() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rollout-reconnect.jsonl");
        let append = |lines: &[Value]| {
            use std::io::Write;
            let mut file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
                .unwrap();
            for row in lines {
                writeln!(file, "{row}").unwrap();
            }
        };

        append(&[
            line("session_meta", json!({"id": ID})),
            event(json!({"type":"task_started","turn_id":"t1"})),
        ]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: None,
                reconnecting_at: None,
            }
        );

        // 第一次重連：標記為工作中且重連 1/5，並記下時間戳供備援逾時判斷。
        append(&[event(json!({
            "type": "stream_error",
            "message": "Reconnecting... 1/5"
        }))]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: Some(CliReconnecting {
                    attempt: Some(1),
                    max_attempts: Some(5),
                }),
                reconnecting_at: Some(AT),
            }
        );

        // 使用者中途插話不應誤清重連狀態。
        append(&[event(json!({"type":"user_message","message":"继续"}))]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: Some(CliReconnecting {
                    attempt: Some(1),
                    max_attempts: Some(5),
                }),
                reconnecting_at: Some(AT),
            }
        );

        // 進入第二次重連：更新為 2/5。
        append(&[event(json!({
            "type": "stream_error",
            "message": "Reconnecting... 2/5 (timeout)"
        }))]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: Some(CliReconnecting {
                    attempt: Some(2),
                    max_attempts: Some(5),
                }),
                reconnecting_at: Some(AT),
            }
        );

        // 收到正常進度事件（如 agent_message 或工具呼叫）：清除重連狀態，維持工作中。
        append(&[event(json!({"type":"agent_message","message":"已恢复"}))]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: None,
                reconnecting_at: None,
            }
        );

        // 再次重連後收到非重連的終止型 stream_error：清除重連狀態。
        append(&[
            event(json!({"type":"stream_error","message":"Reconnecting... 5/5"})),
            event(json!({"type":"stream_error","message":"exceeded retry limit"})),
        ]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(true),
                reconnecting: None,
                reconnecting_at: None,
            }
        );

        // 回合結束（即使後面再附 token_count）：running 為 false 且無重連狀態。
        append(&[
            event(json!({"type":"stream_error","message":"Reconnecting... 1/5"})),
            event(json!({"type":"task_complete","turn_id":"t1"})),
            event(json!({"type":"token_count","info":null})),
        ]);
        assert_eq!(
            turn_activity(&path),
            TurnActivity {
                running: Some(false),
                reconnecting: None,
                reconnecting_at: None,
            }
        );
    }
}

#[cfg(test)]
mod image_tests {
    use super::*;

    #[test]
    fn latest_limits_reads_the_last_token_count_from_the_tail() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout.jsonl");
        let line = |time: &str, used: f64| {
            format!(
                "{{\"timestamp\":\"{time}\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"token_count\",\"rate_limits\":{{\"primary\":{{\"used_percent\":{used},\"window_minutes\":300,\"resets_at\":1900000000}}}}}}}}\n"
            )
        };
        let text = format!(
            "{}{}{{\"timestamp\":\"2026-10-19T07:02:00Z\",\"type\":\"event_msg\",\"payload\":{{\"type\":\"agent_message\",\"message\":\"hi\"}}}}\n",
            line("2026-10-19T07:00:00Z", 12.0),
            line("2026-10-19T07:01:00Z", 15.5),
        );
        std::fs::write(&path, text).unwrap();
        let (at, limits) = latest_limits(&path).unwrap();
        assert_eq!(at, parse_timestamp("2026-10-19T07:01:00Z").unwrap());
        assert_eq!(limits[0].kind, "five_hour");
        assert_eq!(limits[0].used_percent, 15.5);
        assert_eq!(limits[0].resets_at, Some(1900000000));
    }
    use serde_json::json;

    fn parse_at(lines: &[(u64, Value)]) -> Vec<Value> {
        let mut parser = Parser::new(Some("/work/app".into()));
        let mut out = Vec::new();
        for (offset, line) in lines {
            parser.parse_line_at(*offset, line.to_string().as_bytes(), &mut out);
        }
        out.iter()
            .map(|event| serde_json::to_value(event).unwrap())
            .filter(|event| event["kind"] != "status")
            .collect()
    }

    #[test]
    fn uploaded_images_become_thumbnails_instead_of_paths() {
        let events = parse_at(&[(
            120,
            json!({"timestamp":"2026-10-15T07:15:26.280Z","type":"event_msg","payload":{
                "type":"user_message",
                "message":"看看这个报错 .tap-code/uploads/截图-1a2b3c.png\n还有 @.tap-code/uploads/b-9f8e7d.JPG 和日志 .tap-code/uploads/run-1.log",
                "images":[],"local_images":[]
            }}),
        )]);
        assert_eq!(events[0]["uuid"], "@120");
        assert_eq!(events[0]["images"], 2);
        // 圖片路徑改成縮圖，不是圖片的上傳檔照樣留在文字裡。
        assert_eq!(
            events[0]["text"],
            "看看这个报错\n还有 和日志 .tap-code/uploads/run-1.log"
        );
    }

    #[test]
    fn replies_citing_images_use_the_line_offset_as_uuid() {
        let events = parse_at(&[
            (
                40,
                json!({"timestamp":"2026-10-15T07:15:26.280Z","type":"event_msg","payload":{
                    "type":"agent_message","message":"截圖在這：\n\n![首頁](docs/home.png)"
                }}),
            ),
            (
                90,
                json!({"timestamp":"2026-10-15T07:15:27.280Z","type":"event_msg","payload":{
                    "type":"agent_message","message":"沒有圖的回覆"
                }}),
            ),
        ]);
        let replies: Vec<_> = events.iter().filter(|e| e["kind"] == "assistant").collect();
        assert_eq!(replies[0]["uuid"], "@40");
        assert_ne!(replies[1]["uuid"], "@90");
    }

    #[test]
    fn line_images_keep_a_fixed_order() {
        let line = json!({"type":"event_msg","payload":{
            "type":"user_message",
            "message":"a .tap-code/uploads/x-1.png",
            "images":["data:image/png;base64,AAAA","https://example.com/remote.png"],
            "local_images":["/tmp/shot.png"]
        }});
        assert_eq!(
            line_images(&line),
            [
                ImageSource::Data("data:image/png;base64,AAAA".into()),
                ImageSource::File("/tmp/shot.png".into()),
                ImageSource::Upload(".tap-code/uploads/x-1.png".into()),
            ]
        );
        // 上傳路徑只認 uploads 目錄底下的單一檔案。
        assert!(crate::uploads::image_path(".tap-code/uploads/../../etc/x.png").is_none());
        assert!(crate::uploads::image_path(".tap-code/uploads/sub/x.png").is_none());
        let output = json!({"type":"response_item","payload":{
            "type":"custom_tool_call_output","call_id":"c1",
            "output":[{"type":"input_text","text":"截图"},{"type":"input_image","image_url":"data:image/jpeg;base64,BBBB"}]
        }});
        assert_eq!(
            line_images(&output),
            [ImageSource::Data("data:image/jpeg;base64,BBBB".into())]
        );
    }
}

#[cfg(test)]
mod reviewer_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_reviewer_of_a_turn_comes_from_its_turn_context() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout.jsonl");
        let context = |turn: &str, reviewer: &str| {
            json!({"type":"turn_context","payload":{"turn_id":turn,"approval_policy":"on-request","approvals_reviewer":reviewer}})
                .to_string()
        };
        let lines = [
            json!({"type":"session_meta","payload":{"id":"s1","cwd":"/work"}}).to_string(),
            context("turn-1", "user"),
            json!({"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1"}})
                .to_string(),
            // 第二輪開始前在 /permissions 換成 Approve for me：那一輪的 turn_context 寫 auto_review。
            context("turn-2", "auto_review"),
        ];
        fs::write(&path, lines.join("\n") + "\n").unwrap();
        assert_eq!(reviewer_of(&path, "turn-1").as_deref(), Some("user"));
        assert_eq!(reviewer_of(&path, "turn-2").as_deref(), Some("auto_review"));
        assert_eq!(reviewer_of(&path, "turn-3"), None);
        assert_eq!(
            reviewer_of(&dir.path().join("missing.jsonl"), "turn-1"),
            None
        );
    }

    #[test]
    fn compact_summary_streams_oversize_compacted_strips_prefix_and_handles_mid_turn_steer() {
        use crate::harness::{
            codex::Codex,
            compact::{CompactCache, ScanLimits, MAX_LINE_BYTES, SUMMARY_MAX_CHARS},
            CompactSummaryStatus, Harness,
        };

        let dir = tempfile::tempdir().unwrap();
        let codex = Codex::new(&dir.path().join("no-codex-home"));
        let path = dir.path().join("rollout.jsonl");

        // 1. 檔案不存在、或只有 ContextCompaction／response_item（含英文開頭文字）但沒有 compacted 時回傳 NotFound。
        assert_eq!(
            codex.latest_compact_summary(&path).status,
            CompactSummaryStatus::NotFound
        );
        let no_compacted = [
            json!({"timestamp":"2026-12-06T01:00:00Z","type":"event_msg","payload":{"type":"context_compacted"}}),
            json!({"timestamp":"2026-12-06T01:00:01Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"ContextCompaction","id":"c1"}}}),
            json!({"timestamp":"2026-12-06T01:00:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Another language model started to solve this problem and produced a summary..."}]}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, no_compacted).unwrap();
        assert_eq!(
            codex.latest_compact_summary(&path).status,
            CompactSummaryStatus::NotFound
        );

        // 2. 照 Codex 0.170.0 真實結構合成樣本：
        //    - 最新一筆 compacted 帶 ordinal、超過 512 KiB 的 replacement_history / guardian_history / retained_context（約 650 KiB），
        //    - payload.message 帶固定英文前綴 "Another language model started..."（須自動剝除），
        //    - 壓縮發生在回合 t0 中途：壓縮後出現 ContextCompaction、同回合內的插話（steer UserMessage）、再接 task_complete（插話不得算成新一輪），
        //    - 之後進行第 1 輪（含同輪插話）與第 2 輪（進行中尚未結束），合計未涵蓋輪數應精確為 2，
        //    - 尾端附帶普通未寫完行（應安全跳過）。
        let t_old = "2026-12-06T02:00:00.000Z";
        let t_new = "2026-12-06T04:15:30.250Z";
        let expected_at = parse_timestamp(t_new).unwrap();
        let prefixed_msg = format!(
            "{CODEX_SUMMARY_PREFIX}\n\n## 当前进度\n已完成数据库迁移与权限校验，准备联调。"
        );
        let huge_history_blob = "h".repeat(MAX_LINE_BYTES + 140_000);
        // 注意鍵順序照真實 0.170.0：timestamp -> ordinal -> type -> payload{message, replacement_history, ...}。
        let oversize_compacted_line = format!(
            "{{\"timestamp\":\"{t_new}\",\"ordinal\":42,\"type\":\"compacted\",\"payload\":{{\"message\":{},\"replacement_history\":[{{\"role\":\"user\",\"content\":{}}}],\"guardian_history\":[],\"retained_context\":{{}}}}}}",
            serde_json::to_string(&prefixed_msg).unwrap(),
            serde_json::to_string(&huge_history_blob).unwrap(),
        );
        assert!(oversize_compacted_line.len() > MAX_LINE_BYTES);

        let prefix_lines = [
            json!({"timestamp":"2026-12-06T01:50:00Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"t-old"}}),
            json!({"timestamp":"2026-12-06T01:50:01Z","ordinal":2,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"初始需求"}]}}}),
            json!({"timestamp":t_old,"ordinal":3,"type":"compacted","payload":{"message":"第一份旧摘要","replacement_history":[]}}),
            json!({"timestamp":"2026-12-06T02:01:00Z","ordinal":4,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-old"}}),
            // 壓縮發生在此回合 t-mid 的中途：
            json!({"timestamp":"2026-12-06T04:10:00Z","ordinal":40,"type":"event_msg","payload":{"type":"task_started","turn_id":"t-mid"}}),
            json!({"timestamp":"2026-12-06T04:10:01Z","ordinal":41,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"开始重构模块"}]}}}),
        ];
        let suffix_lines = [
            json!({"timestamp":"2026-12-06T04:15:30.300Z","ordinal":43,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"ContextCompaction","id":"cc-2"}}}),
            // 回合 t-mid 中途壓縮後的插話（steer），隨後才 task_complete：不得算成新的一輪！
            json!({"timestamp":"2026-12-06T04:15:35Z","ordinal":44,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"顺便注意边界日志"}]}}}),
            json!({"timestamp":"2026-12-06T04:15:45Z","ordinal":45,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-mid"}}),
            // 續接 response_item、環境注入、子代理通知與超長工具輸出都不算使用者回合。
            json!({"timestamp":"2026-12-06T04:15:46Z","ordinal":46,"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Continuation prompt"}]}}),
            json!({"timestamp":"2026-12-06T04:15:47Z","ordinal":47,"type":"event_msg","payload":{"type":"user_message","kind":"environment_context","message":"cwd=/work"}}),
            json!({"timestamp":"2026-12-06T04:15:48Z","ordinal":48,"type":"event_msg","payload":{"type":"user_message","message":"<subagent_notification>done</subagent_notification>"}}),
            json!({"timestamp":"2026-12-06T04:15:49Z","ordinal":49,"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"o".repeat(600_000)}}),
            // 壓縮後的第 1 輪新對話（含同一輪內 steer 插話，合算 1 輪）。
            json!({"timestamp":"2026-12-06T04:16:00Z","ordinal":50,"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}),
            json!({"timestamp":"2026-12-06T04:16:01Z","ordinal":51,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"检查路由权限"}]}}}),
            json!({"timestamp":"2026-12-06T04:16:10Z","ordinal":52,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"补测边界条件"}]}}}),
            json!({"timestamp":"2026-12-06T04:16:30Z","ordinal":53,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}),
            // 壓縮後的第 2 輪新對話（進行中尚未 task_complete，仍算 1 輪）。
            json!({"timestamp":"2026-12-06T04:17:00Z","ordinal":54,"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}),
            json!({"timestamp":"2026-12-06T04:17:01Z","ordinal":55,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"输出验收报告"}]}}}),
        ];
        let mut base_content = String::new();
        for v in &prefix_lines {
            base_content.push_str(&format!("{v}\n"));
        }
        base_content.push_str(&oversize_compacted_line);
        base_content.push('\n');
        for v in &suffix_lines {
            base_content.push_str(&format!("{v}\n"));
        }

        let mut with_plain_tail = base_content.clone();
        with_plain_tail.push_str(r#"{"timestamp":"2026-12-06T04:18:00Z","type":"response_item","payload":{"output":"普通输出写一半"#);
        fs::write(&path, &with_plain_tail).unwrap();
        File::open(&path)
            .unwrap()
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000_000))
            .unwrap();

        let summary = codex.latest_compact_summary(&path);
        assert_eq!(summary.status, CompactSummaryStatus::Available);
        assert_eq!(
            summary.text.as_deref(),
            Some("## 当前进度\n已完成数据库迁移与权限校验，准备联调。")
        );
        assert_eq!(summary.at, Some(expected_at));
        assert_eq!(summary.uncovered_turns, Some(2));
        assert!(summary.count_exact);
        assert!(!summary.truncated);

        // 3. 尾端正在寫入一筆尚未換行的新 compacted 時，回傳 Unreadable，絕不跳過它去回傳舊摘要（不呼叫 forget 驗證快取自動失效）。
        let mut with_compacted_tail = base_content;
        with_compacted_tail.push_str(
            r#"{"timestamp":"2026-12-06T04:18:00Z","type":"compacted","payload":{"message":"未写完"#,
        );
        fs::write(&path, &with_compacted_tail).unwrap();
        assert_eq!(
            codex.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        // 4. 中文或自訂開頭摘要（不帶英文固定前綴）照常保留，且自動遮蔽殘留紀錄路徑與原生會話 UUID。
        let custom_msg = "中文摘要正文，原记录 ~/.codex/sessions/2026/12/06/rollout-019b1234-5678-7abc-9def-0123456789ab.jsonl 会话 019b1234-5678-7abc-9def-0123456789ab";
        fs::write(
            &path,
            format!(
                "{}\n",
                json!({"timestamp":t_new,"type":"compacted","payload":{"message":custom_msg,"replacement_history":[]}})
            ),
        )
        .unwrap();
        let custom_res = codex.latest_compact_summary(&path);
        assert_eq!(custom_res.status, CompactSummaryStatus::Available);
        let txt = custom_res.text.unwrap();
        assert!(txt.starts_with("中文摘要正文"));
        assert!(!txt.contains(".jsonl"));
        assert!(!txt.contains("019b1234-5678-7abc-9def-0123456789ab"));
        assert!(txt.contains("[已隐去记录路径]"));
        assert!(txt.contains("[已隐去会话ID]"));

        // 5. 最新一筆 compacted 若 message 為空（如遠端加密壓縮只有 replacement_history）或行損壞，回傳 Unreadable，不退回舊摘要。
        let encrypted_latest = format!(
            "{}\n{}\n",
            json!({"timestamp":t_old,"type":"compacted","payload":{"message":"旧明文摘要","replacement_history":[]}}),
            json!({"timestamp":t_new,"type":"compacted","payload":{"message":"","replacement_history":[{"encrypted":"blob"}]}}),
        );
        fs::write(&path, encrypted_latest).unwrap();
        assert_eq!(
            codex.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        let corrupt_latest = format!(
            "{}\n{{\"timestamp\":\"{t_new}\",\"type\":\"compacted\",\"payload\":broken}}\n",
            json!({"timestamp":t_old,"type":"compacted","payload":{"message":"旧明文摘要"}}),
        );
        fs::write(&path, corrupt_latest).unwrap();
        assert_eq!(
            codex.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        // 6. 超過串流上限（max_stream_line）的異常巨大行回傳 Unreadable；超過掃描預算回傳 NotFound。
        let tiny_stream_limits = ScanLimits {
            max_line: 128,
            max_stream_line: 256,
            ..ScanLimits::default()
        };
        let huge_beyond_stream = format!(
            "{}\n{}\n",
            json!({"timestamp":t_old,"type":"compacted","payload":{"message":"旧摘要"}}),
            json!({"timestamp":t_new,"type":"compacted","payload":{"message":"正常短摘要","replacement_history":["x".repeat(400)]}}),
        );
        fs::write(&path, huge_beyond_stream).unwrap();
        assert_eq!(
            latest_compact_summary(&path, &CompactCache::default(), tiny_stream_limits).status,
            CompactSummaryStatus::Unreadable
        );

        let tight_budget = ScanLimits {
            budget: 128 * 1024,
            chunk: 32 * 1024,
            ..ScanLimits::default()
        };
        let mut beyond = format!(
            "{}\n",
            json!({"timestamp":t_old,"type":"compacted","payload":{"message":"超出预算范围的摘要"}})
        );
        let pad = format!(
            "{}\n",
            json!({"timestamp":t_new,"type":"event_msg","payload":{"type":"agent_message","message":"m".repeat(4096)}})
        );
        while (beyond.len() as u64) <= tight_budget.budget + 16_384 {
            beyond.push_str(&pad);
        }
        fs::write(&path, beyond).unwrap();
        assert_eq!(
            latest_compact_summary(&path, &CompactCache::default(), tight_budget).status,
            CompactSummaryStatus::NotFound
        );

        // 7. 超長 UTF-8 摘要安全截短並標記 truncated = true。
        let long_utf8 = format!(
            "前段摘要📦{}後段待辦🔧",
            "語".repeat(SUMMARY_MAX_CHARS + 300)
        );
        fs::write(
            &path,
            format!(
                "{}\n",
                json!({"timestamp":t_new,"type":"compacted","payload":{"message":long_utf8}})
            ),
        )
        .unwrap();
        let trunc = codex.latest_compact_summary(&path);
        assert_eq!(trunc.status, CompactSummaryStatus::Available);
        assert!(trunc.truncated);
        let trunc_txt = trunc.text.unwrap();
        assert!(trunc_txt.starts_with("前段摘要📦") && trunc_txt.ends_with("後段待辦🔧"));
        assert!(trunc_txt.chars().count() <= SUMMARY_MAX_CHARS);
    }

    #[test]
    fn compact_summary_streams_oversize_compacted_above_512kib_without_loading_history() {
        use crate::harness::{
            codex::Codex, compact::MAX_LINE_BYTES, CompactSummaryStatus, Harness,
        };

        let dir = tempfile::tempdir().unwrap();
        let codex = Codex::new(&dir.path().join("no-codex-home"));
        let path = dir.path().join("oversize-rollout.jsonl");
        let ts = "2026-12-06T08:00:00.000Z";
        let payload_blob = "z".repeat(MAX_LINE_BYTES + 600_000);
        let line = format!(
            "{{\"timestamp\":\"{ts}\",\"ordinal\":99,\"type\":\"compacted\",\"payload\":{{\"message\":{},\"replacement_history\":[{{\"role\":\"assistant\",\"content\":{}}}],\"retained_context\":{{\"blob\":{}}}}}}}\n",
            serde_json::to_string(&format!("{CODEX_SUMMARY_PREFIX}\n核心进度：超长行串流提取成功")).unwrap(),
            serde_json::to_string(&payload_blob).unwrap(),
            serde_json::to_string(&"k".repeat(120_000)).unwrap(),
        );
        assert!(line.len() > 1024 * 1024);
        fs::write(&path, line).unwrap();

        let res = codex.latest_compact_summary(&path);
        assert_eq!(res.status, CompactSummaryStatus::Available);
        assert_eq!(res.text.as_deref(), Some("核心进度：超长行串流提取成功"));
        assert_eq!(res.uncovered_turns, Some(0));
        assert!(res.count_exact);
    }

    #[test]
    fn compact_summary_mid_turn_steer_and_ambiguous_bare_user_message() {
        use crate::harness::{codex::Codex, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let codex = Codex::new(&dir.path().join("no-codex-home"));
        let path = dir.path().join("mid-turn.jsonl");

        // 場景 A：壓縮後先出現插話，緊接著 task_complete（明確證明壓縮在回合中途），不計入新的一輪且精確。
        let mid_turn_doc = [
            json!({"timestamp":"2026-12-06T08:00:00Z","ordinal":10,"type":"compacted","payload":{"message":"压缩完成","replacement_history":[]}}),
            json!({"timestamp":"2026-12-06T08:00:05Z","ordinal":11,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"中途补充要求"}]}}}),
            json!({"timestamp":"2026-12-06T08:00:10Z","ordinal":12,"type":"event_msg","payload":{"type":"task_complete","turn_id":"t-mid"}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, mid_turn_doc).unwrap();
        let res_a = codex.latest_compact_summary(&path);
        assert_eq!(res_a.status, CompactSummaryStatus::Available);
        assert_eq!(res_a.uncovered_turns, Some(0));
        assert!(res_a.count_exact);

        // 場景 B：前後皆無 task_started / task_complete 回合邊界，只有壓縮後一則裸訊息：不多算並保守標記 count_exact = false。
        let ambiguous_doc = [
            json!({"timestamp":"2026-12-06T09:00:00Z","ordinal":10,"type":"compacted","payload":{"message":"压缩完成B","replacement_history":[]}}),
            json!({"timestamp":"2026-12-06T09:00:05Z","ordinal":11,"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"input_text","text":"边界不明的提问"}]}}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, ambiguous_doc).unwrap();
        let res_b = codex.latest_compact_summary(&path);
        assert_eq!(res_b.status, CompactSummaryStatus::Available);
        assert_eq!(res_b.uncovered_turns, Some(0));
        assert!(!res_b.count_exact);
    }
}

#[cfg(test)]
mod recorded_subagent_tests {
    use super::*;

    /// 0.170.0 實錄的 v1 `send_input`（再次派工）：參數是 `target` 與 `message`（不是 `id`），畫成標題為子代理 ID、
    /// 內容為任務的 Agent 卡片，跟 v2 的 `send_message`、`followup_task` 一樣算子代理的步驟。
    #[test]
    fn recorded_v1_send_input_card_uses_target_and_message() {
        let mut parser = Parser::new(None);
        let mut out = Vec::new();
        for line in include_str!("testdata/0.170.0-v1-parent.jsonl").lines() {
            parser.line(line.as_bytes(), &mut out);
        }
        let cards: Vec<Value> = out
            .iter()
            .map(|event| serde_json::to_value(event).unwrap())
            .filter(|event| event["kind"] == "tool" && event["name"] == "Agent")
            .collect();
        let send = cards
            .iter()
            .find(|card| card["id"] == "call_send_input_4")
            .expect("send_input 應畫成 Agent 卡片");
        assert_eq!(send["summary"], "01a26372-019a-76c3-9d56-47f7491f639c");
        assert!(send["detail"]
            .as_str()
            .is_some_and(|detail| detail.contains("probe-second-task")));
        assert!(cards.iter().any(|card| card["id"] == "call_spawn_agent_1"));
    }

    #[test]
    fn line_prefilter_skips_unhandled_dom_and_preserves_exact_thinking_ms() {
        // world_state 與 token_usage_record 內含 "event_msg"／"response_item" 字樣時仍走零 DOM 快速路徑，
        // 且精確保留 timestamp 對下一筆思考耗時（ms）與子代理 ordinal 門檻的影響。
        let synthetic = [
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:00.000Z",
                "ordinal": 1,
                "type": "session_meta",
                "payload": { "cwd": "/work/app", "cli_version": "0.170.0" }
            })
            .to_string(),
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:01.000Z",
                "ordinal": 2,
                "type": "event_msg",
                "payload": { "type": "user_message", "message": "检查配置" }
            })
            .to_string(),
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:02.250Z",
                "ordinal": 3,
                "type": "world_state",
                "payload": {
                    "full": true,
                    "notes": "mentions \"event_msg\" and \"response_item\" inside large state"
                }
            })
            .to_string(),
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:05.750Z",
                "ordinal": 4,
                "type": "event_msg",
                "payload": { "type": "agent_reasoning", "text": "**Checking files**" }
            })
            .to_string(),
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:06.100Z",
                "ordinal": 5,
                "type": "token_usage_record",
                "payload": { "usage": { "input_tokens": 100, "output_tokens": 10 } }
            })
            .to_string(),
            serde_json::json!({
                "timestamp": "2026-10-30T04:35:07.600Z",
                "ordinal": 6,
                "type": "event_msg",
                "payload": { "type": "agent_reasoning", "text": "**Summarizing**" }
            })
            .to_string(),
        ];

        for start in [0u64, 4] {
            let mut fast = Parser::subagent(Some("/work/app".into()), start);
            let mut fast_out = Vec::new();
            let mut full = Parser::subagent(Some("/work/app".into()), start);
            let mut full_out = Vec::new();
            for raw in synthetic
                .iter()
                .map(String::as_str)
                .chain(include_str!("testdata/0.166.0-parent.jsonl").lines())
            {
                fast.line(raw.as_bytes(), &mut fast_out);
                if let Ok(val) = serde_json::from_slice::<Value>(raw.as_bytes()) {
                    full.value(&val, &mut full_out);
                }
            }
            assert_eq!(fast_out, full_out, "start={start}");
        }
    }
}
