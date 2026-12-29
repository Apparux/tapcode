//! agy 原生 JSONL；測試資料由官方 1.5.17 / 1.5.18 寫入。
//! 正規化工具名稱、步驟配對、差異與輸出清理，與 Claude Code／Codex 呈現一致。
use super::fabricated::{self, Part, Source};
use crate::transcript::{
    self, created, first_line, first_short_string, keep_head, keep_tail, relative, strip_ansi,
    ContextUsage, Event, Hunk, LineParser, Patch, ReplyPhase, Status, TaskItem, TurnCosts,
    ASSISTANT_TEXT, BASH_DETAIL, BASH_TAIL, DIFF_LINES, DIFF_LINE_CHARS, ERROR_TEXT, NOTICE_TEXT,
    PROMPT_TEXT, RESULT_TEXT, SUMMARY_TEXT, THINKING_TEXT,
};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};

pub fn at(value: &Value) -> Option<u64> {
    value["created_at"]
        .as_str()
        .and_then(transcript::parse_timestamp)
}

pub(super) fn anchor(value: &Value, offset: u64) -> String {
    value["step_index"]
        .as_u64()
        .map(|index| format!("step-{index}"))
        .unwrap_or_else(|| format!("@{offset}"))
}

/// 只呈現使用者原文，不把 CLI 注入的時間與設定變更提示當成訊息。
pub fn prompt(value: &Value) -> Option<&str> {
    if value["type"] != "USER_INPUT" || value["source"] != "USER_EXPLICIT" {
        return None;
    }
    let content = value["content"].as_str()?;
    let body = content.strip_prefix("<USER_REQUEST>\n")?;
    let (body, _) = body.rsplit_once("\n</USER_REQUEST>")?;
    Some(body)
}

/// 讀取 `<SYSTEM_MESSAGE>` 封套內的正文（含 `[Message] ... content=...` 拆封）。
pub(super) fn system_message_body(value: &Value) -> Option<&str> {
    if value["type"] != "SYSTEM_MESSAGE" {
        return None;
    }
    let content = value["content"].as_str()?;
    let (_, body) = content.split_once("<SYSTEM_MESSAGE>\n")?;
    let (body, _) = body.rsplit_once("\n</SYSTEM_MESSAGE>")?;
    let body = body.trim();
    if body.starts_with("[Message] ") {
        body.split_once(" content=").map(|(_, rest)| rest.trim())
    } else {
        Some(body)
    }
}

/// 讀取 `<SYSTEM_MESSAGE>` 封套內帶明確發送者的訊息 `(sender, content)`。
pub(super) fn system_message_from(value: &Value) -> Option<(&str, &str)> {
    if value["type"] != "SYSTEM_MESSAGE" {
        return None;
    }
    let content = value["content"].as_str()?;
    let (_, body) = content.split_once("<SYSTEM_MESSAGE>\n")?;
    let (body, _) = body.rsplit_once("\n</SYSTEM_MESSAGE>")?;
    let rest = body.trim().strip_prefix("[Message] ")?;
    let (header, text) = rest.split_once(" content=")?;
    let sender = header
        .split_whitespace()
        .find_map(|part| part.strip_prefix("sender="))?;
    Some((sender.trim(), text.trim()))
}

/// 從 `invoke_subagent` 的 `GENERIC` 輸出擷取新建子代理的 `conversationId`。
pub(super) fn created_subagent_id(raw: &str) -> Option<String> {
    let cleaned = strip_tool_headers(raw);
    let rest = cleaned.strip_prefix("Created the following subagent:")?;
    let start = rest.find('{')?;
    let end = rest.rfind('}')?;
    let parsed: Value = serde_json::from_str(&rest[start..=end]).ok()?;
    session_uuid_str(parsed["conversationId"].as_str()?)
}

/// 辨識父對話收到子代理進入閒置的系統通知（`Subagent <uuid> has gone idle...`）。
pub(super) fn subagent_idle_id(body: &str) -> Option<String> {
    let rest = body.strip_prefix("Subagent ")?;
    let (id, tail) = rest.split_once(" has gone idle")?;
    if !tail.is_empty() && !tail.starts_with('.') && !tail.starts_with(' ') {
        return None;
    }
    session_uuid_str(id.trim())
}

fn session_uuid_str(raw: &str) -> Option<String> {
    crate::native::session_uuid(raw)
}

/// 辨識系統通知中明確屬於限額或錯誤的訊息（例如 `[Error]` 或含 `RESOURCE_EXHAUSTED`／`quota exhausted`）。
fn system_error_text(body: &str) -> Option<&str> {
    if let Some(rest) = body.strip_prefix("[Error]").map(str::trim) {
        return (!rest.is_empty()).then_some(rest);
    }
    let low = body.to_ascii_lowercase();
    if low.contains("resource_exhausted")
        || low.contains("quota reached")
        || low.contains("quota exhausted")
        || low.contains("quota exceeded")
        || low.contains("rate limit")
        || low.contains("usage limit reached")
    {
        return Some(body.trim());
    }
    None
}

fn background_running_id(content: &str) -> Option<&str> {
    let id = content
        .lines()
        .find_map(|line| line.strip_prefix("Tool is running as a background task with task id: "))?
        .trim();
    let (conv, task) = id.split_once('/')?;
    crate::native::session_uuid(conv)?;
    let num = task.strip_prefix("task-")?;
    (!num.is_empty() && num.bytes().all(|b| b.is_ascii_digit())).then_some(id)
}

fn background_ended(body: &str) -> Option<(&str, &str)> {
    let rest = body.strip_prefix("Task id \"")?;
    let (id, tail) = rest.split_once("\" ")?;
    let (conv, task) = id.split_once('/')?;
    crate::native::session_uuid(conv)?;
    let num = task.strip_prefix("task-")?;
    if num.is_empty() || !num.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    [
        "finished with result:",
        "was canceled",
        "was cancelled",
        "failed",
        "stopped",
        "terminated",
        "timed out",
        "exited",
        "killed",
        "completed",
    ]
    .iter()
    .any(|prefix| tail.starts_with(prefix))
    .then_some((id, tail))
}

/// 移除背景任務完成訊息尾部的 `Log: file://...` 行，讓退出碼與測試統計更乾淨。
fn strip_task_log_footer(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some((head, last)) = trimmed.rsplit_once('\n') {
        if last.trim().starts_with("Log: ") {
            return head.trim_end();
        }
    }
    trimmed
}

/// 只讀原生明確標記的通知；封套內其餘內容是給模型的指示，不能當成對話顯示。
pub fn notice(value: &Value) -> Option<&str> {
    let message = system_message_body(value)?;
    message
        .strip_prefix("[Notice]")
        .map(str::trim)
        .filter(|text| !text.is_empty())
}

/// Antigravity 的 `input_tokens` 已是不含快取命中的新輸入量，不可再減去 `cache_read_tokens`。
pub fn tokens(value: &Value) -> crate::usage::Tokens {
    crate::usage::Tokens {
        input: value["input_tokens"].as_u64().unwrap_or(0),
        cache_read: value["cache_read_tokens"].as_u64().unwrap_or(0),
        output: value["output_tokens"].as_u64().unwrap_or(0),
        cache_write: 0,
    }
}

pub fn argument(value: &Value) -> Value {
    // agy 的 tool_calls.args 每個欄位是一段 JSON 字串，不能直接把外層引號畫到命令裡。
    value
        .as_str()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_else(|| value.clone())
}

/// 待配對工具呼叫的型別，決定後續 GENERIC 結果如何清理與呈現。
enum PendingKind {
    Bash,
    Read,
    Edit(Option<Patch>),
    Write(Option<Patch>),
    Markdown,
    Quiet,
    Other,
}

#[derive(Clone)]
enum SubagentOp {
    Invoke,
    Message(String),
    KillAll,
    Kill(Vec<String>),
}

struct PendingCall {
    id: String,
    kind: PendingKind,
    /// 是否屬於會阻擋本輪收尾的背景工作（常駐背景服務 `IsDaemon` 與 `schedule` 計時器不阻擋）。
    blocking_bg: bool,
    subagent_op: Option<SubagentOp>,
}

pub struct Parser {
    full_replies: bool,
    cwd: Option<String>,
    /// 子代理紀錄解析時帶入父對話 UUID，將父對話傳來的 `<SYSTEM_MESSAGE>` 轉為子代理收到的輸入訊息。
    parent_id: Option<String>,
    asked_at: Option<u64>,
    pending: VecDeque<PendingCall>,
    /// 尚未收到終結通知的原生背景任務識別碼；仍有任務執行時無工具回覆改發 Pause 而非 Turn。
    backgrounds: HashSet<String>,
    /// 進入背景執行的工具呼叫（task id -> 原始 PendingCall），待完成通知到達時補發 Result，
    /// 避免背景測試命令永遠沒有結果而被前端判成「测试没有跑完」。
    background_calls: HashMap<String, PendingCall>,
    /// 本對話曾經啟動過的子代理 UUID，供後續 `send_message` 喚醒時辨識。
    known_subagents: HashSet<String>,
    /// 尚未收到閒置回報或終止的子代理 UUID；仍有子代理執行時無工具回覆改發 Pause（等子代理）。
    active_subagents: HashSet<String>,
    /// 自最近一次啟動／完成／查詢背景任務或子代理後，模型另行執行的實質工具輪數。
    /// 數值大於 0 表示模型未停下等待背景工作，而是另做工作後才輸出回覆，該回覆屬正式結果而非等待旁白。
    work_since_bg: usize,
    costs: TurnCosts,
    offset: u64,
}

impl Parser {
    pub fn new(cwd: Option<String>) -> Self {
        Self {
            full_replies: false,
            cwd,
            parent_id: None,
            asked_at: None,
            pending: VecDeque::new(),
            backgrounds: HashSet::new(),
            background_calls: HashMap::new(),
            known_subagents: HashSet::new(),
            active_subagents: HashSet::new(),
            work_since_bg: 0,
            costs: TurnCosts::default(),
            offset: 0,
        }
    }

    pub fn subagent(cwd: Option<String>, parent_id: Option<String>) -> Self {
        Self {
            parent_id,
            ..Self::new(cwd)
        }
    }

    pub(super) fn has_pending_background_work(&self) -> bool {
        !self.backgrounds.is_empty() || !self.active_subagents.is_empty()
    }

    fn track_background(&mut self, task_id: &str) {
        let blocking = if let Some(pending) = self.pending.pop_front() {
            let blocking = pending.blocking_bg;
            self.background_calls
                .entry(task_id.into())
                .or_insert(pending);
            blocking
        } else {
            !self.background_calls.contains_key(task_id)
        };
        if blocking {
            self.backgrounds.insert(task_id.into());
            self.work_since_bg = 0;
        }
    }

    fn clear_background(&mut self, task_id: &str) {
        if self.backgrounds.remove(task_id) {
            self.work_since_bg = 0;
        }
        self.background_calls.remove(task_id);
    }

    fn finish_background(
        &mut self,
        task_id: &str,
        tail: &str,
        anchor: String,
        at: Option<u64>,
        out: &mut Vec<Event>,
    ) {
        self.backgrounds.remove(task_id);
        self.work_since_bg = 0;
        let Some(pending) = self.background_calls.remove(task_id) else {
            return;
        };
        if let Some(raw_result) = tail.strip_prefix("finished with result:") {
            let cleaned = strip_task_log_footer(raw_result);
            emit_result(pending, anchor, at, cleaned, None, out);
        } else if !matches!(pending.kind, PendingKind::Quiet) {
            let ok = tail.starts_with("completed");
            let text = strip_task_log_footer(tail);
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text: (!text.is_empty()).then(|| keep_head(text, RESULT_TEXT)),
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: None,
                images: None,
            });
        }
    }

    fn abort_all_backgrounds(&mut self, anchor: &str, at: Option<u64>, out: &mut Vec<Event>) {
        self.backgrounds.clear();
        self.active_subagents.clear();
        self.work_since_bg = 0;
        for (_, pending) in self.background_calls.drain() {
            if matches!(pending.kind, PendingKind::Quiet) {
                continue;
            }
            out.push(Event::Result {
                uuid: Some(anchor.to_string()),
                at,
                id: pending.id,
                ok: false,
                text: Some("后台任务已中止".into()),
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: None,
                images: None,
            });
        }
    }
}

fn str_arg<'a>(args: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|key| args.get(*key).and_then(Value::as_str))
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn u64_arg(args: &Map<String, Value>, keys: &[&str]) -> Option<u64> {
    keys.iter().find_map(|key| {
        let value = args.get(*key)?;
        value.as_u64().or_else(|| {
            value
                .as_f64()
                .filter(|n| n.is_finite() && *n >= 0.0)
                .map(|n| n.round() as u64)
        })
    })
}

fn line_range_detail(args: &Map<String, Value>) -> Option<String> {
    let start = u64_arg(args, &["StartLine", "start_line"]);
    let end = u64_arg(args, &["EndLine", "end_line"]);
    match (start, end) {
        (Some(s), Some(e)) => Some(format!("第 {s}-{e} 行")),
        (Some(s), None) => Some(format!("第 {s} 行起")),
        (None, Some(e)) => Some(format!("前 {e} 行")),
        (None, None) => None,
    }
}

/// 依舊新文字合成精簡的單段差異，供編輯步驟直接渲染 diff 與增刪行數。
fn edit_patch(old: &str, new: &str) -> Patch {
    fn split(text: &str) -> Vec<&str> {
        let mut lines: Vec<&str> = text.split('\n').collect();
        if text.is_empty() || text.ends_with('\n') {
            lines.pop();
        }
        lines
    }
    let old_lines = split(old);
    let new_lines = split(new);
    let prefix = old_lines
        .iter()
        .zip(&new_lines)
        .take_while(|(a, b)| a == b)
        .count();
    let suffix = old_lines[prefix..]
        .iter()
        .rev()
        .zip(new_lines[prefix..].iter().rev())
        .take_while(|(a, b)| a == b)
        .count();
    let old_end = old_lines.len() - suffix;
    let new_end = new_lines.len() - suffix;
    let removed = (old_end - prefix) as u64;
    let added = (new_end - prefix) as u64;
    if added == 0 && removed == 0 {
        return Patch {
            hunks: Vec::new(),
            added: 0,
            removed: 0,
            truncated: false,
        };
    }
    let ctx_before = prefix.saturating_sub(2);
    let ctx_after = (old_end + 2).min(old_lines.len());
    let new_ctx_after = (new_end + 2).min(new_lines.len());
    let mut lines = Vec::new();
    let mut truncated = false;
    let push_line = |lines: &mut Vec<String>, truncated: &mut bool, prefix_ch: char, line: &str| {
        if lines.len() >= DIFF_LINES {
            *truncated = true;
            return;
        }
        let line = line.strip_suffix('\r').unwrap_or(line);
        lines.push(format!("{prefix_ch}{}", keep_head(line, DIFF_LINE_CHARS)));
    };
    for line in &old_lines[ctx_before..prefix] {
        push_line(&mut lines, &mut truncated, ' ', line);
    }
    for line in &old_lines[prefix..old_end] {
        push_line(&mut lines, &mut truncated, '-', line);
    }
    for line in &new_lines[prefix..new_end] {
        push_line(&mut lines, &mut truncated, '+', line);
    }
    for line in &old_lines[old_end..ctx_after] {
        push_line(&mut lines, &mut truncated, ' ', line);
    }
    let hunk = Hunk {
        old_start: (ctx_before + 1) as u64,
        old_lines: (ctx_after - ctx_before) as u64,
        new_start: (ctx_before + 1) as u64,
        new_lines: (new_ctx_after - ctx_before) as u64,
        lines,
    };
    Patch {
        hunks: vec![hunk],
        added,
        removed,
        truncated,
    }
}

/// 格式化未知工具的參數為易讀的多行 key: value，避免直接呈現跳脫 JSON 字串。
fn format_args(args: &Map<String, Value>) -> Option<String> {
    if args.is_empty() {
        return None;
    }
    let mut lines = Vec::new();
    for (key, value) in args {
        if key == "toolSummary" {
            continue;
        }
        let rendered = match value {
            Value::Null => continue,
            Value::String(s) => {
                let s = s.trim();
                if s.is_empty() {
                    continue;
                }
                s.to_string()
            }
            Value::Bool(b) => b.to_string(),
            Value::Number(n) => n.to_string(),
            other => other.to_string(),
        };
        lines.push(format!("{key}: {rendered}"));
    }
    if lines.is_empty() {
        None
    } else {
        Some(keep_head(&lines.join("\n"), BASH_DETAIL))
    }
}

/// 剝除 agy 在工具結果前段重複附帶的 Created At / Completed At 時間戳與截斷預覽包裝前綴。
fn strip_tool_headers(raw: &str) -> String {
    fn strip_leading_times(input: &str) -> &str {
        let mut rest = input;
        loop {
            let trimmed = rest.trim_start_matches(['\r', '\n']);
            if trimmed.starts_with("Created At:") || trimmed.starts_with("Completed At:") {
                rest = match trimmed.find('\n') {
                    Some(index) => &trimmed[index + 1..],
                    None => "",
                };
                continue;
            }
            return trimmed;
        }
    }
    let mut rest = strip_leading_times(raw);
    if rest.starts_with("The tool's output was truncated due to being too long.") {
        if let Some(marker) =
            rest.find("Here is a preview with the middle of the output truncated:")
        {
            let after = &rest[marker..];
            if let Some(newline) = after.find('\n') {
                rest = strip_leading_times(&after[newline + 1..]);
            }
        }
    }
    rest.trim().to_string()
}

/// 清理 run_command 的輸出：擷取退出碼，移除無意義的 `Command exited with code 0.` 與 `Command output:` 標籤。
fn parse_bash_result(raw: &str) -> (bool, Option<String>) {
    let cleaned = strip_ansi(&strip_tool_headers(raw));
    let mut exit_code: Option<i32> = None;
    let mut kept = Vec::new();
    let mut saw_exit_line = false;
    for line in cleaned.lines() {
        let trimmed = line.trim();
        if exit_code.is_none() {
            if let Some(code_str) = trimmed.strip_prefix("Command exited with code ") {
                if let Ok(code) = code_str.trim_end_matches('.').trim().parse::<i32>() {
                    exit_code = Some(code);
                    saw_exit_line = true;
                    continue;
                }
            }
        }
        if saw_exit_line && kept.is_empty() && (trimmed.is_empty() || trimmed == "Command output:")
        {
            continue;
        }
        kept.push(line);
    }
    let body = kept.join("\n");
    let body = body.trim();
    let ok = exit_code.is_none_or(|code| code == 0) && !looks_like_error(body);
    let text = if !body.is_empty() {
        Some(keep_tail(body, BASH_TAIL))
    } else if let Some(code) = exit_code.filter(|&code| code != 0) {
        Some(format!("退出码：{code}"))
    } else {
        None
    };
    (ok, text)
}

fn looks_like_error(text: &str) -> bool {
    let first = text.lines().next().unwrap_or_default().trim();
    first.starts_with("Error:")
        || first.starts_with("error:")
        || first.starts_with("Failed to ")
        || first.starts_with("Tool call failed")
        || first.starts_with("Permission denied")
}

/// 判斷 `send_message` 的 `GENERIC` 結果文字是否為 agy 1.5.26 實際寫出的送達成功文字
///（執行檔字串：`Message sent to %q.`、`Message sent to %d subagents: %s.`、
/// `Message sent to %d of %d subagents: %s.`）。
/// 避免以 `status: "DONE"` 回傳非成功文字時誤判並顯示「等 1 个子代理回来」。
pub(super) fn send_message_succeeded(raw: &str) -> bool {
    let cleaned = strip_ansi(&strip_tool_headers(raw));
    let trimmed = cleaned.trim();
    !looks_like_error(trimmed) && trimmed.starts_with("Message sent to ")
}

/// 正規化 update_steps 任務狀態，對齊 Tap-Code 的任務清單狀態名稱：`done` 換成 `completed`；
/// `skipped`、`failed` 照原樣交出（用戶端把這兩種也算作走完，清單只剩它們時一樣收起）。
fn map_step_status(status: &str) -> String {
    match status {
        "done" => "completed".into(),
        other => other.into(),
    }
}

fn build_tasks(args: &Map<String, Value>) -> Option<Vec<TaskItem>> {
    let steps = args.get("steps")?.as_array()?;
    let items: Vec<TaskItem> = steps
        .iter()
        .enumerate()
        .filter_map(|(index, step)| {
            let title = step["title"].as_str()?.trim();
            if title.is_empty() {
                return None;
            }
            Some(TaskItem {
                id: index.to_string(),
                subject: title.into(),
                status: step["status"].as_str().map(map_step_status),
            })
        })
        .collect();
    (!items.is_empty()).then_some(items)
}

/// 快速位元組預篩：略過不可能命中任何處理分支的串流中間行（例如一般 `status == "RUNNING"` 步驟），
/// 僅在出現 `DONE`、`ERROR`（含 `ERROR_MESSAGE`）或背景任務啟動字樣時才反序列化 JSON DOM。
fn may_handle_agy_line(raw: &[u8]) -> bool {
    memchr::memmem::find(raw, b"DONE").is_some()
        || memchr::memmem::find(raw, b"ERROR").is_some()
        || memchr::memmem::find(raw, b"Background").is_some()
        || memchr::memmem::find(raw, b"background").is_some()
}

impl LineParser for Parser {
    fn retain_full_replies(&mut self) {
        self.full_replies = true;
    }

    // 每次增量讀取會建立新的解析器；先讀有界前文才能將稍後寫入的結果配回工具。
    fn prime_bytes(&self) -> u64 {
        transcript::WINDOW
    }

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        self.parse_line_at(self.offset, raw, out);
        self.offset = self.offset.saturating_add(raw.len() as u64 + 1);
    }

    fn parse_line_at(&mut self, offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        if !may_handle_agy_line(raw) {
            return;
        }
        let Ok(value) = serde_json::from_slice::<Value>(raw) else {
            return;
        };
        let status = value["status"].as_str().unwrap_or_default();
        let kind = value["type"].as_str().unwrap_or_default();
        let is_generic_error = kind == "GENERIC" && status == "ERROR";
        let is_generic_running = kind == "GENERIC" && status == "RUNNING";
        let is_error_message = kind == "ERROR_MESSAGE" && status != "RUNNING";
        if is_generic_running {
            if let Some(content) = value["content"].as_str() {
                if let Some(id) = background_running_id(content) {
                    self.track_background(id);
                }
            }
            return;
        }
        if status != "DONE" && !is_generic_error && !is_error_message {
            return;
        }
        let at = at(&value);
        if kind == "CHECKPOINT" {
            out.push(Event::Compact { at });
            return;
        }
        if is_error_message {
            let text = ["error", "message", "content"]
                .iter()
                .filter_map(|key| value[*key].as_str())
                .map(|raw| strip_ansi(raw).trim().to_string())
                .find(|text| !text.is_empty());
            if let Some(text) = text {
                // 重試或限額錯誤並未結束這一輪；保留原生錯誤文字，不自行補上 Turn 或更改忙閒。
                out.push(Event::Error {
                    at,
                    text: keep_head(&text, ERROR_TEXT),
                    retry_in_ms: None,
                    attempt: None,
                    max: None,
                });
            }
            return;
        }
        let anchor = anchor(&value, offset);
        if kind == "SYSTEM_MESSAGE" {
            if let Some((sender, body)) = system_message_from(&value) {
                if self.parent_id.as_deref() == Some(sender) {
                    if body.is_empty() {
                        return;
                    }
                    self.asked_at = at;
                    self.pending.clear();
                    self.work_since_bg = 0;
                    self.costs = TurnCosts::default();
                    let text = if crate::uploads::image_paths(body).is_empty() {
                        body.to_string()
                    } else {
                        crate::uploads::strip_images(body).trim().to_string()
                    };
                    out.push(Event::User {
                        uuid: Some(anchor),
                        at,
                        text: keep_head(&text, PROMPT_TEXT),
                        images: super::images::count(&value),
                        origin: None,
                    });
                    return;
                }
                if let Some(child) = session_uuid_str(sender) {
                    if self.active_subagents.remove(&child) {
                        self.work_since_bg = 0;
                    }
                    self.known_subagents.insert(child);
                    // 回報正文是子代理的文字，不是執行內核的錯誤或通知。
                    return;
                }
            }
            if let Some(body) = system_message_body(&value) {
                if body.starts_with(
                    "[Notice] All your subagents and background tasks have been stopped",
                ) {
                    self.abort_all_backgrounds(&anchor, at, out);
                } else if let Some(sub_id) = subagent_idle_id(body) {
                    if self.active_subagents.remove(&sub_id) {
                        self.work_since_bg = 0;
                    }
                    return;
                } else if let Some((id, tail)) = background_ended(body) {
                    self.finish_background(id, tail, anchor, at, out);
                    return;
                } else if let Some(err) = system_error_text(body) {
                    out.push(Event::Error {
                        at,
                        text: keep_head(err, ERROR_TEXT),
                        retry_in_ms: None,
                        attempt: None,
                        max: None,
                    });
                    return;
                }
            }
        }
        if let Some(text) = notice(&value) {
            out.push(Event::Notice {
                at,
                text: keep_head(text, NOTICE_TEXT),
                tool: None,
            });
            return;
        }
        if let Some(text) = prompt(&value) {
            self.asked_at = at;
            self.pending.clear();
            self.work_since_bg = 0;
            self.costs = TurnCosts::default();
            let text = if crate::uploads::image_paths(text).is_empty() {
                text.to_string()
            } else {
                crate::uploads::strip_images(text).trim().to_string()
            };
            out.push(Event::User {
                uuid: Some(anchor),
                at,
                text: keep_head(&text, PROMPT_TEXT),
                images: super::images::count(&value),
                origin: None,
            });
            return;
        }
        if value["type"] == "PLANNER_RESPONSE" {
            // 新的模型規劃回應代表上一批工具呼叫已收束，清空殘餘未配對呼叫避免錯位。
            self.pending.clear();
            let model = value["model"].as_str().map(String::from);
            let usage = tokens(&value);
            if usage.total() > 0 {
                let model_id = model.as_deref().unwrap_or("");
                let cost = crate::pricing::agy_message(model_id, &usage);
                self.costs.put(&anchor, model_id, usage, cost);
            }
            if let Some(model) = model.as_ref() {
                out.push(Event::Status(Status {
                    model: Some(model.clone()),
                    context_tokens: Some(usage.total()),
                    context_usage: Some(ContextUsage {
                        input: usage.input,
                        cache_read: usage.cache_read,
                        cache_write: 0,
                        output: usage.output,
                    }),
                    ..Status::default()
                }));
            }
            if let Some(thinking) = value["thinking"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                out.push(Event::Thinking {
                    uuid: Some(format!("{anchor}-thinking")),
                    at,
                    text: Some(keep_head(thinking, THINKING_TEXT)),
                    ms: None,
                    title: None,
                });
            }
            let calls = value["tool_calls"].as_array();
            let has_calls = calls.is_some_and(|list| !list.is_empty());
            let only_ask = has_calls
                && calls
                    .into_iter()
                    .flatten()
                    .all(|call| call["name"].as_str() == Some("ask_question"));
            let reply_phase = if has_calls {
                if only_ask {
                    None
                } else {
                    Some(ReplyPhase::Commentary)
                }
            } else if !self.has_pending_background_work() || self.work_since_bg > 0 {
                Some(ReplyPhase::Final)
            } else {
                Some(ReplyPhase::Commentary)
            };
            // 模型自己編的系統訊息與使用者訊息從正文切開；收尾與忙閒只看剩下的回覆，全部都是編的就跟空白的回覆一樣。
            let mut spoke: Option<usize> = None;
            for part in value["content"]
                .as_str()
                .map(fabricated::split)
                .unwrap_or_default()
            {
                let text = match part {
                    Part::Reply(text) if text.trim().is_empty() => continue,
                    Part::Reply(text) => text,
                    Part::Fabricated { source, text } => {
                        let running = source == Source::System
                            && fabricated::task(text).is_some_and(|id| {
                                self.background_calls.contains_key(id)
                                    || self.backgrounds.contains(id)
                            });
                        out.push(Event::Fabricated {
                            uuid: Some(anchor.clone()),
                            at,
                            source: source.name(),
                            text: keep_head(text, ASSISTANT_TEXT),
                            running,
                        });
                        continue;
                    }
                };
                // 團隊投影照紀錄的一行存一則回覆：拆成幾則會讓已經存過的那一行多出新的鍵，所以併回同一則。
                if let Some(Event::Assistant { text: before, .. }) = spoke
                    .filter(|_| self.full_replies)
                    .and_then(|index| out.get_mut(index))
                {
                    before.push_str("\n\n");
                    before.push_str(text);
                    continue;
                }
                spoke = Some(out.len());
                out.push(Event::Assistant {
                    uuid: Some(anchor.clone()),
                    at,
                    cwd: self.cwd.clone(),
                    text: if self.full_replies {
                        text.to_string()
                    } else {
                        keep_head(text.trim(), ASSISTANT_TEXT)
                    },
                    model: model.clone(),
                    fast: false,
                    phase: reply_phase,
                });
            }
            let mut touched_manage_task = false;
            let mut had_work_tool = false;
            for (index, call) in calls.into_iter().flatten().enumerate() {
                let Some(raw_name) = call["name"].as_str() else {
                    continue;
                };
                let args = call["args"]
                    .as_object()
                    .map(|fields| {
                        fields
                            .iter()
                            .map(|(k, v)| (k.clone(), argument(v)))
                            .collect::<Map<String, Value>>()
                    })
                    .unwrap_or_default();
                let id = format!("{anchor}-tool-{index}");
                if raw_name == "update_steps" {
                    if let Some(items) = build_tasks(&args) {
                        out.push(Event::Tasks { at, items });
                    }
                    self.pending.push_back(PendingCall {
                        id,
                        kind: PendingKind::Quiet,
                        blocking_bg: false,
                        subagent_op: None,
                    });
                    continue;
                }
                let subagent_op = match raw_name {
                    "invoke_subagent" => Some(SubagentOp::Invoke),
                    "send_message" => str_arg(&args, &["Recipient"])
                        .and_then(session_uuid_str)
                        .map(SubagentOp::Message),
                    "manage_subagents" => match str_arg(&args, &["Action"]) {
                        Some("kill_all") => Some(SubagentOp::KillAll),
                        Some("kill") => {
                            let ids = args
                                .get("ConversationIds")
                                .and_then(Value::as_array)
                                .into_iter()
                                .flatten()
                                .filter_map(Value::as_str)
                                .filter_map(session_uuid_str)
                                .collect::<Vec<_>>();
                            Some(SubagentOp::Kill(ids))
                        }
                        _ => None,
                    },
                    _ => None,
                };
                if matches!(
                    raw_name,
                    "manage_task" | "invoke_subagent" | "manage_subagents"
                ) {
                    touched_manage_task = true;
                } else if raw_name != "ask_question" {
                    had_work_tool = true;
                }
                let is_daemon = args
                    .get("IsDaemon")
                    .or_else(|| args.get("is_daemon"))
                    .and_then(Value::as_bool)
                    == Some(true);
                let blocking_bg = raw_name != "schedule" && !is_daemon;
                let cwd = self.cwd.as_deref();
                let (name, summary, detail, description, reads, kind) =
                    normalize_tool(raw_name, &args, cwd);
                self.pending.push_back(PendingCall {
                    id: id.clone(),
                    kind,
                    blocking_bg,
                    subagent_op,
                });
                out.push(Event::Tool {
                    uuid: Some(anchor.clone()),
                    at,
                    cwd: self.cwd.clone(),
                    id,
                    name,
                    summary: keep_head(&summary, SUMMARY_TEXT),
                    detail,
                    description,
                    reads,
                });
            }
            if touched_manage_task {
                self.work_since_bg = 0;
            } else if had_work_tool && self.has_pending_background_work() {
                self.work_since_bg = self.work_since_bg.saturating_add(1);
            }
            // 已核對的格式只有無工具呼叫的完整文字回覆才是收尾；若此時仍有背景任務或背景子代理執行中，改發 Pause
            // 而非 Turn，避免在任務尚未真正完結時提早冒出結束按鈕與測試卡片。
            if calls.is_none_or(Vec::is_empty) && spoke.is_some() {
                if self.has_pending_background_work() {
                    out.push(Event::Pause {
                        at,
                        agents: (!self.active_subagents.is_empty())
                            .then_some(self.active_subagents.len() as u64),
                        workflows: (!self.backgrounds.is_empty())
                            .then_some(self.backgrounds.len() as u64),
                    });
                } else {
                    let ms = at
                        .zip(self.asked_at)
                        .map_or(0, |(end, start)| end.saturating_sub(start));
                    let (cost, tokens) = self.costs.take();
                    out.push(Event::Turn {
                        at,
                        ms,
                        messages: None,
                        cost,
                        tps: None,
                        tokens,
                    });
                    self.asked_at = None;
                }
            }
        } else if value["type"] == "GENERIC" {
            if let Some(content) = value["content"].as_str() {
                if let Some(id) = background_running_id(content) {
                    self.track_background(id);
                    return;
                }
                if let Some(id) = super::backgrounds::ended_generic_id(content) {
                    self.clear_background(id);
                }
                for line in content.lines() {
                    if let Some((id, tail)) = background_ended(line.trim()) {
                        self.finish_background(id, tail, anchor.clone(), at, out);
                    }
                }
            }
            let images = super::images::count(&value);
            if is_generic_error {
                let error_text = value["error"]
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .or_else(|| {
                        value["content"].as_str().map(|raw| {
                            let cleaned = strip_ansi(&strip_tool_headers(raw));
                            cleaned
                                .strip_prefix("Encountered error in step execution:")
                                .unwrap_or(&cleaned)
                                .trim()
                                .to_string()
                        })
                    })
                    .filter(|s| !s.is_empty());
                if let Some(pending) = self.pending.pop_front() {
                    if matches!(pending.kind, PendingKind::Quiet) {
                        if let Some(text) = error_text {
                            out.push(Event::Error {
                                at,
                                text: keep_head(&text, ERROR_TEXT),
                                retry_in_ms: None,
                                attempt: None,
                                max: None,
                            });
                        }
                    } else {
                        out.push(Event::Result {
                            uuid: Some(anchor),
                            at,
                            id: pending.id,
                            ok: false,
                            text: error_text.map(|t| keep_head(&t, RESULT_TEXT)),
                            diff: None,
                            added: None,
                            removed: None,
                            truncated: None,
                            image: images.map(|_| true),
                            images,
                        });
                    }
                } else if let Some(text) = error_text {
                    out.push(Event::Error {
                        at,
                        text: keep_head(&text, ERROR_TEXT),
                        retry_in_ms: None,
                        attempt: None,
                        max: None,
                    });
                }
                return;
            }
            let Some(raw_text) = value["content"].as_str().or(images.map(|_| "")) else {
                return;
            };
            if let Some(pending) = self.pending.pop_front() {
                if let Some(op) = pending.subagent_op.clone() {
                    match op {
                        SubagentOp::Invoke => {
                            if let Some(sub_id) = created_subagent_id(raw_text) {
                                self.known_subagents.insert(sub_id.clone());
                                self.active_subagents.insert(sub_id);
                                self.work_since_bg = 0;
                            }
                        }
                        SubagentOp::Message(target) => {
                            // 主對話（沒有父對話）裡 `send_message` 的對象一定是它開的子代理：讀取範圍之前開的也算，
                            // 不然對範圍外的子代理傳話後不發 Pause。子代理自己的紀錄只認已知的（避免把傳給父對話的
                            // 訊息當成等子代理）。結果必須確認確實送出，避免非 `Error:` 前綴的失敗文字誤觸 Pause。
                            if (self.known_subagents.contains(&target) || self.parent_id.is_none())
                                && send_message_succeeded(raw_text)
                            {
                                self.active_subagents.insert(target);
                                self.work_since_bg = 0;
                            }
                        }
                        SubagentOp::KillAll => {
                            if !looks_like_error(&strip_ansi(&strip_tool_headers(raw_text))) {
                                self.active_subagents.clear();
                                self.work_since_bg = 0;
                            }
                        }
                        SubagentOp::Kill(ids) => {
                            if !looks_like_error(&strip_ansi(&strip_tool_headers(raw_text))) {
                                for sub_id in ids {
                                    self.active_subagents.remove(&sub_id);
                                }
                                self.work_since_bg = 0;
                            }
                        }
                    }
                }
                emit_result(pending, anchor, at, raw_text, images, out);
            } else {
                // 視窗邊界等無對應工具呼叫時，清理時間戳噪音；純確認字樣不當成通知顯示。
                let cleaned = strip_ansi(&strip_tool_headers(raw_text));
                let trimmed = cleaned.trim();
                if !trimmed.is_empty() && trimmed != "OK" {
                    out.push(Event::Notice {
                        at,
                        text: keep_head(trimmed, NOTICE_TEXT),
                        tool: None,
                    });
                }
            }
        }
    }
}

/// 將 Antigravity 原生工具名稱與參數正規化為 Tap-Code 共用事件欄位。
fn normalize_tool(
    raw_name: &str,
    args: &Map<String, Value>,
    cwd: Option<&str>,
) -> (
    String,
    String,
    Option<String>,
    Option<String>,
    Option<Vec<String>>,
    PendingKind,
) {
    let tool_summary = str_arg(args, &["toolSummary"]).map(String::from);
    match raw_name {
        "run_command" => {
            let command = str_arg(args, &["CommandLine", "command"]).unwrap_or_default();
            let summary = if command.is_empty() {
                raw_name.into()
            } else {
                first_line(command)
            };
            let detail = (!command.is_empty()).then(|| keep_head(command, BASH_DETAIL));
            (
                "Bash".into(),
                summary,
                detail,
                tool_summary,
                None,
                PendingKind::Bash,
            )
        }
        "read_file" | "view_file" => {
            let path = str_arg(args, &["Path", "AbsolutePath", "path", "file_path"])
                .map(|p| relative(p, cwd))
                .unwrap_or_else(|| raw_name.into());
            let reads = (path != raw_name).then(|| vec![path.clone()]);
            (
                "Read".into(),
                path,
                line_range_detail(args),
                None,
                reads,
                PendingKind::Read,
            )
        }
        "edit_file" | "replace_file_content" | "multi_replace_file_content" => {
            let path = str_arg(args, &["Path", "TargetFile", "AbsolutePath", "path"])
                .map(|p| relative(p, cwd))
                .unwrap_or_else(|| raw_name.into());
            let patch = str_arg(args, &["Target", "TargetContent"])
                .zip(
                    args.get("Replacement")
                        .or_else(|| args.get("ReplacementContent"))
                        .and_then(Value::as_str),
                )
                .map(|(old, new)| edit_patch(old, new))
                .filter(|p| !p.hunks.is_empty());
            let detail = if patch.is_some() {
                None
            } else {
                str_arg(args, &["Instruction"]).map(|s| keep_head(s, BASH_DETAIL))
            };
            (
                "Edit".into(),
                path,
                detail,
                None,
                None,
                PendingKind::Edit(patch),
            )
        }
        "write_file" | "write_to_file" => {
            let path = str_arg(args, &["Path", "TargetFile", "AbsolutePath", "path"])
                .map(|p| relative(p, cwd))
                .unwrap_or_else(|| raw_name.into());
            let patch = args
                .get("Content")
                .or_else(|| args.get("CodeContent"))
                .and_then(Value::as_str)
                .map(created)
                .filter(|p| !p.hunks.is_empty());
            (
                "Write".into(),
                path,
                None,
                None,
                None,
                PendingKind::Write(patch),
            )
        }
        "grep_search" | "search_files" => {
            let query = str_arg(args, &["Query", "Pattern", "query"]).unwrap_or(raw_name);
            let path =
                str_arg(args, &["SearchPath", "Path", "DirectoryPath"]).map(|p| relative(p, cwd));
            let summary = match path {
                Some(p) if query != raw_name => format!("{query} · {p}"),
                _ => query.into(),
            };
            ("Grep".into(), summary, None, None, None, PendingKind::Other)
        }
        "find_by_name" => {
            let pattern = str_arg(args, &["Pattern", "SearchDirectory"]).unwrap_or(raw_name);
            (
                "Glob".into(),
                relative(pattern, cwd),
                None,
                None,
                None,
                PendingKind::Other,
            )
        }
        "list_dir" => {
            let path = str_arg(args, &["DirectoryPath", "Path"])
                .map(|p| relative(p, cwd))
                .unwrap_or_else(|| ".".into());
            ("LS".into(), path, None, None, None, PendingKind::Other)
        }
        "search_web" => {
            let query = str_arg(args, &["query", "Query"]).unwrap_or(raw_name);
            (
                "WebSearch".into(),
                query.into(),
                None,
                None,
                None,
                PendingKind::Markdown,
            )
        }
        "read_url_content" | "fetch_url" => {
            let url = str_arg(args, &["url", "Url", "URL"]).unwrap_or(raw_name);
            (
                "WebFetch".into(),
                url.into(),
                None,
                None,
                None,
                PendingKind::Markdown,
            )
        }
        "invoke_subagent" => {
            let role = str_arg(args, &["Role", "TypeName"]).unwrap_or("子代理");
            let detail = str_arg(args, &["Prompt"]).map(|s| keep_head(s, BASH_DETAIL));
            (
                "Agent".into(),
                role.into(),
                detail,
                None,
                None,
                PendingKind::Markdown,
            )
        }
        "ask_question" => {
            let question = args
                .get("questions")
                .and_then(Value::as_array)
                .and_then(|list| list.first())
                .and_then(|item| item["question"].as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("提问");
            (
                "AskUserQuestion".into(),
                question.into(),
                None,
                None,
                None,
                PendingKind::Markdown,
            )
        }
        "manage_task" => {
            let action = str_arg(args, &["Action"]).unwrap_or("status");
            let task = str_arg(args, &["TaskId"]).unwrap_or_default();
            let name = if action == "kill" {
                "KillShell"
            } else {
                "BashOutput"
            };
            let summary = if task.is_empty() {
                action.into()
            } else {
                format!("{action} {task}")
            };
            (name.into(), summary, None, None, None, PendingKind::Other)
        }
        _ => {
            let summary = tool_summary
                .clone()
                .or_else(|| {
                    str_arg(args, &["Path", "AbsolutePath", "Prompt", "query", "Query"])
                        .map(|s| relative(s, cwd))
                })
                .or_else(|| {
                    let s = first_short_string(&Value::Object(args.clone()));
                    (!s.is_empty()).then_some(s)
                })
                .unwrap_or_else(|| raw_name.into());
            (
                raw_name.into(),
                summary,
                format_args(args),
                None,
                None,
                PendingKind::Other,
            )
        }
    }
}

fn emit_result(
    pending: PendingCall,
    anchor: String,
    at: Option<u64>,
    raw_text: &str,
    images: Option<u32>,
    out: &mut Vec<Event>,
) {
    let cleaned = strip_ansi(&strip_tool_headers(raw_text));
    match pending.kind {
        PendingKind::Quiet => {
            if looks_like_error(&cleaned) {
                out.push(Event::Error {
                    at,
                    text: keep_head(&cleaned, ERROR_TEXT),
                    retry_in_ms: None,
                    attempt: None,
                    max: None,
                });
            }
        }
        PendingKind::Bash => {
            let (ok, text) = parse_bash_result(raw_text);
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text,
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: images.map(|_| true),
                images,
            });
        }
        PendingKind::Read => {
            let ok = !looks_like_error(&cleaned);
            let text = (!ok && !cleaned.is_empty()).then(|| keep_head(&cleaned, RESULT_TEXT));
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text,
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: images.map(|_| true),
                images,
            });
        }
        PendingKind::Edit(patch) | PendingKind::Write(patch) => {
            let ok = !looks_like_error(&cleaned);
            let patch = ok.then_some(patch).flatten();
            let text = if !ok {
                Some(keep_head(&cleaned, RESULT_TEXT))
            } else if patch.is_none() && !cleaned.is_empty() {
                Some(keep_head(&cleaned, RESULT_TEXT))
            } else {
                None
            };
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text: text.filter(|t| !t.is_empty()),
                diff: patch.as_ref().map(|p| p.hunks.clone()),
                added: patch.as_ref().map(|p| p.added),
                removed: patch.as_ref().map(|p| p.removed),
                truncated: patch.as_ref().filter(|p| p.truncated).map(|_| true),
                image: images.map(|_| true),
                images,
            });
        }
        PendingKind::Markdown => {
            let ok = !looks_like_error(&cleaned);
            let text = (!cleaned.is_empty()).then(|| keep_head(&cleaned, BASH_DETAIL));
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text,
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: images.map(|_| true),
                images,
            });
        }
        PendingKind::Other => {
            let ok = !looks_like_error(&cleaned);
            let text = (!cleaned.is_empty()).then(|| keep_head(&cleaned, RESULT_TEXT));
            out.push(Event::Result {
                uuid: Some(anchor),
                at,
                id: pending.id,
                ok,
                text,
                diff: None,
                added: None,
                removed: None,
                truncated: None,
                image: images.map(|_| true),
                images,
            });
        }
    }
}

fn looks_like_agy_checkpoint(bytes: &[u8]) -> bool {
    memchr::memmem::find(bytes, br#""type":"CHECKPOINT""#).is_some()
        || memchr::memmem::find(bytes, br#""type": "CHECKPOINT""#).is_some()
}

fn contains_agy_truncation_marker(text: &str) -> bool {
    let mut rest = text;
    while let Some((_, after)) = rest.split_once("<truncated ") {
        if let Some((digits, tail)) = after.split_once(" bytes>") {
            if !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()) {
                return true;
            }
            rest = tail;
        } else {
            break;
        }
    }
    false
}

/// 僅提取已核實的成對 `<summary>...</summary>` 結構化壓縮摘要：
/// 先尋找最後一個 `</summary>`，再從其前方尋找最接近它的 `<summary>` 開頭標籤，
/// 避免 `# User Requests` 請求摘錄內引用 `<summary>` 字樣時切錯位置；
/// 若缺少成對標籤或摘要本體遭精簡版 `<truncated N bytes>` 切斷，一律回傳 `None`（轉 `Unreadable`），不回傳請求摘錄。
fn extract_agy_checkpoint_text(raw: &str) -> Option<String> {
    let (before_close, _) = raw
        .rsplit_once("\n</summary>")
        .or_else(|| raw.rsplit_once("</summary>"))?;
    let body = if let Some((_, after_open)) = before_close.rsplit_once("\n<summary>\n") {
        after_open
    } else if let Some(after_open) = before_close.strip_prefix("<summary>\n") {
        after_open
    } else {
        return None;
    };
    if contains_agy_truncation_marker(body) {
        return None;
    }
    let trimmed = body.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

/// 離線讀取 Antigravity 紀錄中最新一筆 `SYSTEM` `CHECKPOINT` 壓縮摘要與後續未涵蓋輪數。
pub fn latest_compact_summary(
    path: &std::path::Path,
    cache: &crate::harness::compact::CompactCache,
    limits: crate::harness::compact::ScanLimits,
) -> crate::harness::CompactSummary {
    use crate::harness::{
        compact::{
            available_summary, scan_backward_lines, scan_forward_range, ForwardLine, ScanControl,
            ScannedLine,
        },
        CompactSummary,
    };

    struct FoundCheckpoint {
        end: u64,
        text: String,
        at: Option<u64>,
    }

    cache.read_or_compute(path, limits, looks_like_agy_checkpoint, |ctx| {
        let mut found: Option<FoundCheckpoint> = None;

        // 第一階段：從檔尾以位元組標記快速往回尋找最新一筆 SYSTEM CHECKPOINT。
        let early = scan_backward_lines(
            ctx.file,
            ctx.min_offset,
            ctx.end_cursor,
            limits,
            looks_like_agy_checkpoint,
            |_file, scanned| match scanned {
                ScannedLine::Oversize { has_marker, .. } => {
                    if has_marker {
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    }
                    Ok(ScanControl::Continue)
                }
                ScannedLine::Complete { end, raw, .. } => {
                    if !looks_like_agy_checkpoint(raw) {
                        return Ok(ScanControl::Continue);
                    }
                    let Ok(line) = serde_json::from_slice::<Value>(raw) else {
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    };
                    if line["type"].as_str() == Some("CHECKPOINT")
                        && line["source"].as_str().unwrap_or("SYSTEM") == "SYSTEM"
                    {
                        if line
                            .get("status")
                            .is_some_and(|s| !s.is_null() && s.as_str() != Some("DONE"))
                        {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        }
                        let at = match line.get("created_at") {
                            None | Some(Value::Null) => None,
                            Some(_) => match at(&line) {
                                Some(ms) => Some(ms),
                                None => return Ok(ScanControl::Stop(CompactSummary::unreadable())),
                            },
                        };
                        let Some(content) = line["content"].as_str() else {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        };
                        let Some(text) = extract_agy_checkpoint_text(content) else {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        };
                        found = Some(FoundCheckpoint { end, text, at });
                        return Ok(ScanControl::Stop(CompactSummary::not_found()));
                    }
                    Ok(ScanControl::Continue)
                }
            },
        )?;

        let Some(cand) = found else {
            return Ok(early.unwrap_or_else(CompactSummary::not_found));
        };

        // 第二階段：正向掃描 cand.end .. ctx.end_cursor 統計後續真實 USER_INPUT 輪數。
        let mut turns_after = 0u64;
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
                            || memchr::memmem::find(head, br#""USER_INPUT""#).is_some()
                            || memchr::memmem::find(tail, br#""USER_INPUT""#).is_some()
                        {
                            inexact_after = true;
                        }
                    }
                    ForwardLine::Complete { raw, .. } => {
                        if memchr::memmem::find(raw, br#""USER_INPUT""#).is_none() {
                            if serde_json::from_slice::<serde::de::IgnoredAny>(raw).is_err() {
                                inexact_after = true;
                            }
                            return true;
                        }
                        let Ok(line) = serde_json::from_slice::<Value>(raw) else {
                            inexact_after = true;
                            return true;
                        };
                        if line["status"].as_str() == Some("DONE") && prompt(&line).is_some() {
                            turns_after += 1;
                        }
                    }
                }
                true
            },
        )?;

        Ok(available_summary(
            &cand.text,
            cand.at,
            turns_after,
            !inexact_after,
            false,
            limits.max_chars,
        ))
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn team_projection_retains_full_replies_without_changing_default_limits() {
        let text = format!("  开始\n{}\n保留末尾  ", "界".repeat(200_001));
        let raw = serde_json::json!({"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","source":"MODEL","created_at":"2026-12-02T13:00:00Z","content":text}).to_string();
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

    use super::*;

    #[test]
    fn child_reports_finish_two_waits_without_becoming_system_errors() {
        let child = "2f75816b-60e1-4cf6-a5b1-7b4563610ef9";
        let mut parser = Parser::new(None);
        let mut events = Vec::new();
        for line in include_str!("testdata/1.5.26-subagent-parent.jsonl")
            .lines()
            .take(4)
        {
            parser.parse_line(line.as_bytes(), &mut events);
        }
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Pause {
                agents: Some(1),
                ..
            }
        )));
        for round in 0..2 {
            let mut feed = |kind: &str, fields: Value| {
                let mut v = fields;
                v["type"] = kind.into();
                v["status"] = "DONE".into();
                let mut out = vec![];
                parser.parse_line(v.to_string().as_bytes(), &mut out);
                out
            };
            if round == 1 {
                feed(
                    "PLANNER_RESPONSE",
                    serde_json::json!({"tool_calls":[{"name":"send_message","args":{"Recipient":child,"Message":"continue"}}]}),
                );
                feed(
                    "GENERIC",
                    serde_json::json!({"content":format!("Message sent to {child}.")}),
                );
                assert!(
                    feed("PLANNER_RESPONSE", serde_json::json!({"content":"waiting"}))
                        .iter()
                        .any(|e| matches!(
                            e,
                            Event::Pause {
                                agents: Some(1),
                                ..
                            }
                        ))
                );
            }
            assert!(feed("SYSTEM_MESSAGE",serde_json::json!({"content":format!("<SYSTEM_MESSAGE>\n[Message] timestamp=now sender={child} priority=MESSAGE_PRIORITY_HIGH content=rate limit or quota exceeded\n</SYSTEM_MESSAGE>")})).is_empty());
            let end = feed(
                "PLANNER_RESPONSE",
                serde_json::json!({"content":"finished"}),
            );
            assert!(end.iter().any(|e| matches!(e, Event::Turn { .. })));
            assert!(!end
                .iter()
                .any(|e| matches!(e, Event::Pause { .. } | Event::Error { .. })));
        }
    }
    /// 主對話對讀取範圍之前開的子代理（範圍內沒有 invoke_subagent）`send_message` 後停下：發 Pause 等它，不發 Turn。
    #[test]
    fn send_message_to_subagent_started_before_the_window_pauses() {
        let child = "2f75816b-60e1-4cf6-a5b1-7b4563610ef9";
        let lines = [
            serde_json::json!({"step_index": 10, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-12-11T02:30:00Z", "content": "<USER_REQUEST>\nAsk the researcher to count words.\n</USER_REQUEST>"}),
            serde_json::json!({"step_index": 11, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:01Z", "tool_calls": [{"name": "send_message", "args": {"Recipient": child, "Message": "Count the words too."}}]}),
            serde_json::json!({"step_index": 12, "source": "MODEL", "type": "GENERIC", "status": "DONE", "created_at": "2026-12-11T02:30:01Z", "content": format!("Message sent to \"{child}\".")}),
            serde_json::json!({"step_index": 13, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:02Z", "content": "Waiting for the researcher."}),
        ]
        .iter()
        .map(|line| line.to_string())
        .collect::<Vec<_>>()
        .join("\n");
        let events = parsed(&lines);
        assert!(
            events.iter().any(|e| matches!(
                e,
                Event::Pause {
                    agents: Some(1),
                    ..
                }
            )),
            "{events:?}"
        );
        assert!(!events.iter().any(|e| matches!(e, Event::Turn { .. })));
    }

    /// `send_message` 回傳 agy 實際錯誤文字（無論 `status: "ERROR"` 或以 `DONE` 寫出非 `Message sent to ` 開頭文字）時，
    /// 不得將目標加入 `active_subagents` 而誤發「等 1 个子代理回来」（Pause），應正常結束回合（Turn）；
    /// 僅 agy 1.5.26 實際寫出的 `Message sent to …` 成功格式觸發 Pause。
    #[test]
    fn send_message_error_text_does_not_pause_waiting_for_subagent() {
        let child = "2f75816b-60e1-4cf6-a5b1-7b4563610ef9";
        for (status, error_content) in [
            ("ERROR", format!("Encountered error in step execution: recipient \"{child}\" not found")),
            ("ERROR", format!("Encountered error in step execution: failed to deliver the message to \"{child}\": EOF")),
            ("DONE", format!("recipient \"{child}\" not found")),
            ("DONE", format!("failed to deliver the message to \"{child}\": closed")),
            ("DONE", format!("Error: recipient \"{child}\" not found")),
            ("DONE", String::new()),
        ] {
            let lines = [
                serde_json::json!({"step_index": 10, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-12-11T02:30:00Z", "content": "<USER_REQUEST>\nFollow up with the researcher.\n</USER_REQUEST>"}),
                serde_json::json!({"step_index": 11, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:01Z", "tool_calls": [{"name": "send_message", "args": {"Recipient": child, "Message": "Continue."}}]}),
                serde_json::json!({"step_index": 12, "source": "MODEL", "type": "GENERIC", "status": status, "created_at": "2026-12-11T02:30:01Z", "content": error_content}),
                serde_json::json!({"step_index": 13, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:02Z", "content": "The subagent is gone, I will handle it directly."}),
            ]
            .iter()
            .map(|line| line.to_string())
            .collect::<Vec<_>>()
            .join("\n");
            let events = parsed(&lines);
            assert!(
                !events.iter().any(|e| matches!(e, Event::Pause { .. })),
                "失败文字不应触发 Pause（{status}/{error_content:?}）：{events:?}"
            );
            assert!(
                events.iter().any(|e| matches!(e, Event::Turn { .. })),
                "失败后模型回复应正常发 Turn（{status}/{error_content:?}）：{events:?}"
            );
        }

        // agy 1.5.26 執行檔實際寫出的三種成功文字（含工具時間標頭）均正常觸發 Pause。
        for ok_content in [
            format!("Created At: 2026-12-11T02:30:01Z\nCompleted At: 2026-12-11T02:30:01Z\nMessage sent to \"{child}\"."),
            format!("Message sent to 2 subagents: {child}, 11111111-2222-4333-8444-555555555555."),
            format!("Message sent to 1 of 2 subagents: {child}."),
        ] {
            let lines = [
                serde_json::json!({"step_index": 10, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-12-11T02:30:00Z", "content": "<USER_REQUEST>\nFollow up.\n</USER_REQUEST>"}),
                serde_json::json!({"step_index": 11, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:01Z", "tool_calls": [{"name": "send_message", "args": {"Recipient": child, "Message": "Continue."}}]}),
                serde_json::json!({"step_index": 12, "source": "MODEL", "type": "GENERIC", "status": "DONE", "created_at": "2026-12-11T02:30:01Z", "content": ok_content}),
                serde_json::json!({"step_index": 13, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-11T02:30:02Z", "content": "Waiting for reply."}),
            ]
            .iter()
            .map(|line| line.to_string())
            .collect::<Vec<_>>()
            .join("\n");
            let events = parsed(&lines);
            assert!(
                events.iter().any(|e| matches!(
                    e,
                    Event::Pause {
                        agents: Some(1),
                        ..
                    }
                )),
                "成功文字应触发 Pause（{ok_content:?}）：{events:?}"
            );
        }
    }

    fn parsed(text: &str) -> Vec<Event> {
        let mut out = vec![];
        let mut parser = Parser::new(Some("/workspace".into()));
        for line in text.lines() {
            parser.parse_line(line.as_bytes(), &mut out)
        }
        out
    }

    /// 模型編的系統訊息：照 CLI 注入的格式寫，內容說背景命令已經成功結束。
    fn made_up_result(task: &str) -> String {
        format!("The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n{}", system_result(task, 0))
    }

    fn system_result(task: &str, code: u32) -> String {
        format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-20T09:03:00Z sender={task} priority=MESSAGE_PRIORITY_HIGH content=Task id \"{task}\" finished with result:\nCommand exited with code {code}.\n\nCommand output:\n完成 {code}\nLog: file:///workspace/task-7.log\n</SYSTEM_MESSAGE>")
    }

    fn native_step(index: u64, kind: &str, extra: Value) -> String {
        let mut line = serde_json::json!({"step_index":index,"source":"MODEL","type":kind,"status":"DONE","created_at":format!("2026-12-20T09:00:{index:02}Z")});
        for (key, value) in extra.as_object().unwrap() {
            line[key] = value.clone();
        }
        line.to_string()
    }

    /// 提問、開始跑測試、命令進入背景。
    fn background_test(task: &str) -> [String; 3] {
        [
            native_step(
                1,
                "USER_INPUT",
                serde_json::json!({"source":"USER_EXPLICIT","content":"<USER_REQUEST>\n跑测试\n</USER_REQUEST>"}),
            ),
            native_step(
                2,
                "PLANNER_RESPONSE",
                serde_json::json!({"tool_calls":[{"name":"run_command","args":{"CommandLine":"\"cargo test\""}}]}),
            ),
            native_step(
                3,
                "GENERIC",
                serde_json::json!({"status":"RUNNING","content":format!("Tool is running as a background task with task id: {task}")}),
            ),
        ]
    }

    #[test]
    fn made_up_results_leave_the_reply_and_never_finish_the_background_command() {
        let task = "11111111-1111-4111-8111-111111111111/task-7";
        let mut parser = Parser::new(None);
        let mut feed = |line: String| {
            let mut out = Vec::new();
            parser.parse_line(line.as_bytes(), &mut out);
            (out, parser.has_pending_background_work())
        };
        for line in background_test(task) {
            feed(line);
        }
        let fake = made_up_result(task);
        let (events, pending) = feed(native_step(
            4,
            "PLANNER_RESPONSE",
            serde_json::json!({"content":format!("等待测试完成。\nuser\n{fake}\n\n稍后汇报。")}),
        ));
        assert!(pending);
        let reply = |text: &str| Event::Assistant {
            uuid: Some("step-4".into()),
            at: transcript::parse_timestamp("2026-12-20T09:00:04Z"),
            cwd: None,
            text: text.into(),
            model: None,
            fast: false,
            phase: Some(ReplyPhase::Commentary),
        };
        assert_eq!(
            events,
            [
                reply("等待测试完成。"),
                Event::Fabricated {
                    uuid: Some("step-4".into()),
                    at: transcript::parse_timestamp("2026-12-20T09:00:04Z"),
                    source: "system",
                    text: format!("user\n{fake}"),
                    running: true,
                },
                reply("稍后汇报。"),
                Event::Pause {
                    at: transcript::parse_timestamp("2026-12-20T09:00:04Z"),
                    agents: None,
                    workflows: Some(1),
                },
            ]
        );
        assert_eq!(
            serde_json::to_value(&events[1]).unwrap(),
            serde_json::json!({"kind":"fabricated","uuid":"step-4","at":1797757204000u64,"source":"system","text":format!("user\n{fake}"),"running":true})
        );
        assert_eq!(transcript::latest_step(&events).unwrap().text, "稍后汇报。");

        // 真的那一筆到了才結束，結果照它寫的。
        let (events, pending) = feed(native_step(
            5,
            "SYSTEM_MESSAGE",
            serde_json::json!({"source":"SYSTEM","content":system_result(task, 1)}),
        ));
        assert!(!pending);
        assert!(
            matches!(&events[..], [Event::Result { id, ok: false, text: Some(text), .. }] if id == "step-2-tool-0" && text.contains("完成 1")),
            "{events:?}"
        );

        // 已經結束的任務不寫「仍在运行」；講到使用者的也不寫。
        let (events, _) = feed(native_step(
            6,
            "PLANNER_RESPONSE",
            serde_json::json!({"content":format!("测试失败。\n\n{fake}\n<USER_REQUEST>\n{task} 不用管\n</USER_REQUEST>")}),
        ));
        let sources: Vec<_> = events
            .iter()
            .filter_map(|event| match event {
                Event::Fabricated {
                    source, running, ..
                } => Some((*source, *running)),
                _ => None,
            })
            .collect();
        assert_eq!(sources, [("system", false), ("user", false)]);
        assert!(matches!(events.last(), Some(Event::Turn { .. })));
    }

    /// 實際最常見的樣子：角色行黏在句號後面、寫完就停、沒有呼叫工具；真的通知一分多鐘後緊接在下一步，結果不同。
    #[test]
    fn the_real_result_in_the_next_step_decides_not_the_one_glued_to_the_reply() {
        let task = "11111111-1111-4111-8111-111111111111/task-7";
        let mut parser = Parser::new(None);
        let mut events = Vec::new();
        for line in background_test(task) {
            parser.parse_line(line.as_bytes(), &mut events);
        }
        let before = events.len();
        let fake = made_up_result(task);
        parser.parse_line(
            native_step(
                4,
                "PLANNER_RESPONSE",
                serde_json::json!({"content":format!("测试完成后把结果发给你。user\n{fake}"),"tool_calls":[],"thinking":""}),
            )
            .as_bytes(),
            &mut events,
        );
        assert!(
            matches!(
                &events[before..],
                [
                    Event::Assistant { text: reply, .. },
                    Event::Fabricated { source: "system", text, running: true, .. },
                    Event::Pause { workflows: Some(1), .. },
                ] if reply == "测试完成后把结果发给你。" && *text == format!("user\n{fake}")
            ),
            "{:?}",
            &events[before..]
        );
        assert!(parser.has_pending_background_work());

        let before = events.len();
        parser.parse_line(
            native_step(
                5,
                "SYSTEM_MESSAGE",
                serde_json::json!({"source":"SYSTEM","created_at":"2026-12-20T09:01:29Z","content":made_up_result(task).replace("code 0", "code 1").replace("完成 0", "完成 1")}),
            )
            .as_bytes(),
            &mut events,
        );
        // 真的結果只補在那個命令上，前面那一行標示不改寫。
        assert!(
            matches!(&events[before..], [Event::Result { id, ok: false, text: Some(text), .. }] if id == "step-2-tool-0" && text.contains("完成 1")),
            "{:?}",
            &events[before..]
        );
        assert!(!parser.has_pending_background_work());
    }

    #[test]
    fn a_reply_with_nothing_but_made_up_messages_counts_as_blank() {
        let task = "11111111-1111-4111-8111-111111111111/task-7";
        let fake = made_up_result(task);
        let request =
            "user\n<USER_REQUEST>\n可以，合并吧。\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>";
        for waiting in [true, false] {
            for content in [fake.clone(), request.to_string()] {
                let mut parser = Parser::new(None);
                let mut events = Vec::new();
                for line in background_test(task)
                    .iter()
                    .take(if waiting { 3 } else { 2 })
                {
                    parser.parse_line(line.as_bytes(), &mut events);
                }
                let step = transcript::latest_step(&events);
                let before = events.len();
                parser.parse_line(
                    native_step(
                        4,
                        "PLANNER_RESPONSE",
                        serde_json::json!({ "content": content }),
                    )
                    .as_bytes(),
                    &mut events,
                );
                assert!(
                    matches!(&events[before..], [Event::Fabricated { text, .. }] if text == &content),
                    "{:?}",
                    &events[before..]
                );
                assert_eq!(parser.has_pending_background_work(), waiting);
                // 會話欄與「完成了」通知寫的仍是最後真的做過的那一步。
                assert_eq!(transcript::latest_step(&events), step);
            }
        }
    }

    #[test]
    fn tools_called_next_to_a_made_up_request_stay_in_order() {
        let events = parsed(&native_step(
            2,
            "PLANNER_RESPONSE",
            serde_json::json!({
                "content":"要合并吗？\nuser\n<USER_REQUEST>\n合并吧。\n</USER_REQUEST>",
                "tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git merge\""}}]
            }),
        ));
        assert!(
            matches!(
                &events[..],
                [
                    Event::Assistant { text, phase: Some(ReplyPhase::Commentary), .. },
                    Event::Fabricated { source: "user", running: false, .. },
                    Event::Tool { .. },
                ] if text == "要合并吗？"
            ),
            "{events:?}"
        );
    }

    #[test]
    fn uploaded_images_become_user_thumbnails_without_hiding_other_attachments() {
        let mut parser = Parser::new(None);
        let mut out = Vec::new();
        for text in [
            "请检查 .tap-code/uploads/shot.png 与 @.tap-code/uploads/second.JPG\n日志 .tap-code/uploads/run.log",
            ".tap-code/uploads/only.webp",
            "  保留原有空白  ",
        ] {
            parser.parse_line(serde_json::json!({"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","step_index":1,
                "content":format!("<USER_REQUEST>\n{text}\n</USER_REQUEST>")}).to_string().as_bytes(), &mut out);
        }
        let users: Vec<_> = out
            .into_iter()
            .map(|e| serde_json::to_value(e).unwrap())
            .collect();
        assert_eq!(
            users[0]["text"],
            "请检查 与\n日志 .tap-code/uploads/run.log"
        );
        assert_eq!(users[0]["images"], 2);
        assert_eq!(users[1]["text"], "");
        assert_eq!(users[1]["images"], 1);
        assert_eq!(users[2]["text"], "  保留原有空白  ");
        assert!(users[2].get("images").is_none());
    }

    #[test]
    fn native_parallel_read_results_include_their_own_image_anchor_and_count() {
        let events = parsed(include_str!("testdata/1.5.18-images.jsonl"));
        let results: Vec<_> = events
            .into_iter()
            .filter_map(|event| match event {
                Event::Result {
                    uuid,
                    id,
                    image,
                    images,
                    ..
                } => Some((uuid, id, image, images)),
                _ => None,
            })
            .collect();
        assert_eq!(
            results,
            [
                (
                    Some("step-404".into()),
                    "step-403-tool-0".into(),
                    Some(true),
                    Some(1)
                ),
                (
                    Some("step-405".into()),
                    "step-403-tool-1".into(),
                    Some(true),
                    Some(1)
                ),
            ]
        );
    }
    #[test]
    fn native_restart_notices_are_visible_without_the_internal_envelope() {
        let events = parsed(include_str!("testdata/1.5.17-notices.jsonl"));
        assert_eq!(events.len(), 1);
        let Event::Notice { text, .. } = &events[0] else {
            panic!("expected notice")
        };
        assert!(text.starts_with("All your subagents and background tasks have been stopped"));
        assert!(!text.contains("<SYSTEM_MESSAGE>"));
        assert!(!text.contains("sender="));
        assert!(!text.contains("priority="));
        assert!(notice(&serde_json::json!({"type":"SYSTEM_MESSAGE","content":"[Notice] outside a verified envelope"})).is_none());
        assert!(notice(&serde_json::json!({"type":"PLANNER_RESPONSE","content":"<SYSTEM_MESSAGE>\n[Notice] user text\n</SYSTEM_MESSAGE>"})).is_none());
    }
    #[test]
    fn native_api_retry_errors_are_visible_without_finishing_the_turn() {
        let events = parsed(include_str!("testdata/1.5.17-errors.jsonl"));
        assert!(!events.is_empty());
        assert!(events.iter().all(|event| matches!(event, Event::Error { text, .. } if text.contains("Error 429") && text.contains("RESOURCE_EXHAUSTED"))));
        let err =
            serde_json::json!({"type":"ERROR_MESSAGE","status":"DONE","error":"Access denied"})
                .to_string();
        assert!(matches!(&parsed(&err)[0], Event::Error { text, .. } if text == "Access denied"));
        let quota_err = serde_json::json!({
            "type":"ERROR_MESSAGE",
            "status":"ERROR",
            "message":"Quota exhausted, try again later"
        })
        .to_string();
        assert!(
            matches!(&parsed(&quota_err)[0], Event::Error { text, .. } if text.contains("Quota exhausted"))
        );
        // 有背景任務執行中時，無工具回覆改發 Pause，不提早發 Turn；待背景任務完成通知後才真正收尾。
        let bg_round = [
            serde_json::json!({"type":"USER_INPUT","source":"USER_EXPLICIT","status":"DONE","step_index":1,"created_at":"2026-11-26T08:00:00Z","content":"<USER_REQUEST>\n跑測試\n</USER_REQUEST>"}).to_string(),
            serde_json::json!({"type":"GENERIC","status":"RUNNING","step_index":2,"created_at":"2026-11-26T08:00:01Z","content":"Tool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-2"}).to_string(),
            serde_json::json!({"type":"PLANNER_RESPONSE","status":"DONE","step_index":3,"created_at":"2026-11-26T08:00:02Z","content":"已在后台执行，稍候自动回报。"}).to_string(),
            serde_json::json!({"type":"SYSTEM_MESSAGE","status":"DONE","step_index":4,"created_at":"2026-11-26T08:00:10Z","content":"<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-26T08:00:10Z sender=11111111-1111-4111-8111-111111111111/task-2 content=Task id \"11111111-1111-4111-8111-111111111111/task-2\" finished with result: ok\n</SYSTEM_MESSAGE>"}).to_string(),
            serde_json::json!({"type":"PLANNER_RESPONSE","status":"DONE","step_index":5,"created_at":"2026-11-26T08:00:12Z","content":"全部通过。"}).to_string(),
        ].join("\n");
        let bg_events = parsed(&bg_round);
        assert!(bg_events.iter().any(|e| matches!(
            e,
            Event::Pause {
                workflows: Some(1),
                ..
            }
        )));
        assert_eq!(
            bg_events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );
    }
    #[test]
    fn official_text_record_strips_runtime_metadata() {
        let events = parsed(include_str!("testdata/1.5.17-text.jsonl"));
        assert!(matches!(&events[0],Event::User{text,..} if text=="请回复隔离验收文字"));
        assert!(events
            .iter()
            .any(|e| matches!(e,Event::Assistant{text,..} if text.contains("隔离验收回复"))));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );
        assert!(!serde_json::to_string(&events)
            .unwrap()
            .contains("ADDITIONAL_METADATA"));
    }
    #[test]
    fn official_tool_round_keeps_thinking_and_results_before_final_turn() {
        let events = parsed(include_str!("testdata/1.5.17-tools.jsonl"));
        let tool = events
            .iter()
            .position(|e| matches!(e, Event::Tool { name, summary, .. } if name == "Bash" && summary == "printf \"agy-probe-output\\n\""))
            .unwrap();
        let result = events
            .iter()
            .position(|e| matches!(e, Event::Result { ok: true, text: Some(text), .. } if text.contains("agy-probe-output") && !text.contains("Command exited with code 0") && !text.contains("Created At:")))
            .unwrap();
        let turn = events
            .iter()
            .position(|e| matches!(e, Event::Turn { .. }))
            .unwrap();
        assert!(tool < result && result < turn);
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );
        assert!(events.iter().any(|e| matches!(e, Event::Thinking { .. })));
    }
    #[test]
    fn parallel_tools_and_read_edit_steps_pair_cleanly_without_spurious_notices() {
        let lines = [
            serde_json::json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-11-26T06:00:00Z",
                "model": "gemini-4-neon-high",
                "tool_calls": [
                    {"name": "read_file", "args": {"Path": "\"/workspace/src/main.rs\"", "StartLine": "1", "EndLine": "50"}},
                    {"name": "run_command", "args": {"CommandLine": "\"cargo --version\"", "toolSummary": "\"检查版本\""}},
                    {"name": "edit_file", "args": {"Path": "\"/workspace/src/main.rs\"", "Target": "\"fn old() {}\"", "Replacement": "\"fn new() {}\""}},
                    {"name": "update_steps", "args": {"steps": "[{\"title\":\"实现修复\",\"status\":\"in_progress\"},{\"title\":\"运行测试\",\"status\":\"pending\"}]"}}
                ]
            }),
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created At: 2026-11-26T06:00:01Z\nCompleted At: 2026-11-26T06:00:02Z\n1: fn main() {}\n"
            }),
            serde_json::json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created At: 2026-11-26T06:00:01Z\nCompleted At: 2026-11-26T06:00:02Z\nCreated At: 2026-11-26T06:00:01Z\nCompleted At: 2026-11-26T06:00:02Z\nCommand exited with code 0.\n\nCommand output:\ncargo 1.99.1\n"
            }),
            serde_json::json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created At: 2026-11-26T06:00:02Z\nCompleted At: 2026-11-26T06:00:03Z\nMade 1 replacement."
            }),
            serde_json::json!({
                "step_index": 5,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created At: 2026-11-26T06:00:02Z\nCompleted At: 2026-11-26T06:00:03Z\nOK"
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");
        let events = parsed(&lines);
        assert!(
            !events.iter().any(|e| matches!(e, Event::Notice { .. })),
            "parallel tool results must not spill into notices: {events:?}"
        );
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Tool { name, summary, detail: Some(d), reads: Some(r), .. }
            if name == "Read" && summary == "src/main.rs" && d == "第 1-50 行" && r == &vec!["src/main.rs".to_string()]
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Tool { name, summary, description: Some(desc), detail: Some(d), .. }
            if name == "Bash" && summary == "cargo --version" && desc == "检查版本" && d == "cargo --version"
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, text: None, .. } if id == "step-1-tool-0"
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, text: Some(t), .. } if id == "step-1-tool-1" && t == "cargo 1.99.1"
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, diff: Some(hunks), added: Some(1), removed: Some(1), .. }
            if id == "step-1-tool-2" && !hunks.is_empty()
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Tasks { items, .. } if items.len() == 2 && items[0].subject == "实现修复"
        )));
    }
    #[test]
    fn update_steps_keeps_skipped_and_failed_statuses() {
        let args = [(
            "steps".to_string(),
            argument(&Value::String(
                r#"[{"title":"读代码","status":"done"},{"title":"补文档","status":"skipped"},{"title":"跑测试","status":"failed"},{"title":"收尾","status":"in_progress"}]"#
                    .into(),
            )),
        )]
        .into_iter()
        .collect::<Map<String, Value>>();
        let items = build_tasks(&args).expect("应解析出任务");
        let statuses: Vec<_> = items.iter().map(|item| item.status.as_deref()).collect();
        assert_eq!(
            statuses,
            [
                Some("completed"),
                Some("skipped"),
                Some("failed"),
                Some("in_progress")
            ]
        );
    }

    #[test]
    fn failed_command_marks_result_failed_and_strips_duplicate_timestamps() {
        let lines = [
            serde_json::json!({
                "step_index": 1,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [{"name": "run_command", "args": {"CommandLine": "\"false\""}}]
            }),
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Created At: 2026-11-26T06:06:54Z\nCompleted At: 2026-11-26T06:07:12Z\nCommand exited with code 1.\n\nCommand output:\nSyntaxError: bad input"
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");
        let events = parsed(&lines);
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { ok: false, text: Some(t), .. } if t == "SyntaxError: bad input"
        )));
    }
    #[test]
    fn resumed_native_records_append_a_second_turn_without_showing_system_prompts() {
        let events = parsed(include_str!("testdata/1.5.17-resume.jsonl"));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::User { .. }))
                .count(),
            2
        );
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            2
        );
        assert!(!serde_json::to_string(&events)
            .unwrap()
            .contains("SYSTEM_MESSAGE"));
    }
    #[test]
    fn read_tool_result_pairs_without_leaking_file_contents_as_notice() {
        let fixture = include_str!("testdata/1.5.17-tools.jsonl")
            .replace("\"name\":\"run_command\"", "\"name\":\"view_file\"");
        let events = parsed(&fixture);
        assert!(events.iter().any(|event| matches!(
            event,
            Event::Result {
                ok: true,
                text: None,
                ..
            }
        )));
        assert!(!events
            .iter()
            .any(|event| matches!(event, Event::Notice { .. })));
    }
    #[test]
    fn malformed_or_incomplete_records_do_not_create_messages() {
        assert!(parsed(
            "{\n{\"type\":\"PLANNER_RESPONSE\",\"status\":\"RUNNING\",\"content\":\"partial\"}"
        )
        .is_empty());
        assert!(prompt(
            &serde_json::json!({"type":"USER_INPUT","source":"MODEL","content":"secret"})
        )
        .is_none());
    }

    #[test]
    fn generic_error_results_pair_with_failed_tools_and_checkpoints_emit_compact() {
        let lines = [
            serde_json::json!({
                "step_index": 10,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-11-26T08:44:50Z",
                "tool_calls": [
                    {"name": "edit_file", "args": {"Path": "\"/workspace/a.rs\"", "Target": "\"old\"", "Replacement": "\"new\""}},
                    {"name": "read_file", "args": {"Path": "\"/workspace/b.rs\""}}
                ]
            }),
            serde_json::json!({
                "step_index": 11,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "ERROR",
                "error": "target content not found in the file",
                "created_at": "2026-11-26T08:44:55Z",
                "content": "Created At: 2026-11-26T08:44:55Z\nCompleted At: 2026-11-26T08:45:01Z\nEncountered error in step execution: target content not found in the file"
            }),
            serde_json::json!({
                "step_index": 12,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-11-26T08:45:02Z",
                "content": "Created At: 2026-11-26T08:45:02Z\n1: fn ok() {}\n"
            }),
            serde_json::json!({
                "step_index": 13,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": "2026-11-26T08:46:00Z",
                "content": "# Resuming from a compaction\n..."
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");
        let events = parsed(&lines);
        // 失敗的 edit_file 必須正確消耗第一個 pending 並標記 ok: false，後面的 read_file 才能正確配對。
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: false, text: Some(t), .. }
            if id == "step-10-tool-0" && t == "target content not found in the file"
        )));
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, text: None, .. }
            if id == "step-10-tool-1"
        )));
        assert!(events.iter().any(|e| matches!(e, Event::Compact { .. })));
    }

    #[test]
    fn background_test_command_emits_final_result_for_original_tool_call() {
        let lines = [
            serde_json::json!({
                "step_index": 1,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:00Z",
                "content": "<USER_REQUEST>\n跑測試\n</USER_REQUEST>"
            }),
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:01Z",
                "tool_calls": [
                    {
                        "name": "run_command",
                        "args": {"CommandLine": "\"cargo test\"", "toolSummary": "\"執行單元測試\""}
                    },
                    {
                        "name": "read_file",
                        "args": {"Path": "\"/repo/README.md\""}
                    }
                ]
            }),
            serde_json::json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "RUNNING",
                "created_at": "2026-11-27T09:00:11Z",
                "content": "Created At: 2026-11-27T09:00:11Z\nTool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-3\nLog output:\n   Compiling app..."
            }),
            serde_json::json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:12Z",
                "content": "Created At: 2026-11-27T09:00:12Z\nShowing lines 1-10\nhello"
            }),
            serde_json::json!({
                "step_index": 5,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:13Z",
                "content": "測試正在背景執行。"
            }),
            serde_json::json!({
                "step_index": 6,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:30Z",
                "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-11-27T09:00:30Z sender=11111111-1111-4111-8111-111111111111/task-3 priority=MESSAGE_PRIORITY_HIGH content=Task id \"11111111-1111-4111-8111-111111111111/task-3\" finished with result:\nCommand exited with code 0.\n\nCommand output:\ntest result: ok. 6 passed; 0 failed; 0 ignored\n\nLog: file:///tmp/task-3.log\n</SYSTEM_MESSAGE>"
            }),
            serde_json::json!({
                "step_index": 7,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-11-27T09:00:32Z",
                "content": "全部 6 項測試均已通過。"
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");

        let events = parsed(&lines);
        // 排在背景任務後面的 read_file 必須正確配對到 step-2-tool-1，不與背景 run_command 錯位。
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, text: None, .. } if id == "step-2-tool-1"
        )));
        // 背景測試完成後必須補發 step-2-tool-0 的最終通過結果（且剝掉尾部 Log 路徑）。
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Result { id, ok: true, text: Some(text), .. }
            if id == "step-2-tool-0"
                && text.contains("6 passed; 0 failed")
                && !text.contains("Log: file://")
        )));
        // 任務未完成前發 Pause，完成後才發 Turn。
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Pause {
                workflows: Some(1),
                ..
            }
        )));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );
        // 剛啟動背景測試即停下等待的提示屬 commentary，任務完成後的回覆屬 final。
        let phases: Vec<_> = events
            .iter()
            .filter_map(|e| match e {
                Event::Assistant { text, phase, .. } => Some((text.as_str(), *phase)),
                _ => None,
            })
            .collect();
        assert_eq!(
            phases,
            [
                ("測試正在背景執行。", Some(ReplyPhase::Commentary)),
                ("全部 6 項測試均已通過。", Some(ReplyPhase::Final)),
            ]
        );
    }

    #[test]
    fn distinguishes_process_commentary_and_final_answers_across_tools_and_lingering_background() {
        let lines = [
            serde_json::json!({
                "step_index": 1,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-06T08:24:00Z",
                "content": "<USER_REQUEST>\n梳理发布流程\n</USER_REQUEST>"
            }),
            // 伴隨工具（含 update_steps）的文字屬過程旁白。
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:24:01Z",
                "content": "正在扫描发布脚本。",
                "tool_calls": [
                    {"name": "update_steps", "args": {"steps": "[{\"title\":\"扫描\",\"status\":\"in_progress\"}]"}},
                    {"name": "run_command", "args": {"CommandLine": "\"grep -rn foo .\""}}
                ]
            }),
            serde_json::json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "OK"
            }),
            serde_json::json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "RUNNING",
                "created_at": "2026-12-06T08:24:11Z",
                "content": "Tool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-4"
            }),
            // 忽略舊背景任務，模型另做同步工具呼叫完成調查。
            serde_json::json!({
                "step_index": 5,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:24:15Z",
                "tool_calls": [{"name": "read_file", "args": {"Path": "\"/repo/README.md\""}}]
            }),
            serde_json::json!({
                "step_index": 6,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "content": "Showing lines 1-10\nREADME"
            }),
            // 另行工作完成後輸出的完整報告應標記為 final，而非等待背景的 commentary。
            serde_json::json!({
                "step_index": 7,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:24:20Z",
                "content": "完整发布流程梳理报告。"
            }),
            // 事後舊背景任務結束並補一句確認。
            serde_json::json!({
                "step_index": 8,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-12-06T08:25:00Z",
                "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-06T08:25:00Z sender=11111111-1111-4111-8111-111111111111/task-4 content=Task id \"11111111-1111-4111-8111-111111111111/task-4\" finished with result:\nCommand exited with code 0.\n</SYSTEM_MESSAGE>"
            }),
            serde_json::json!({
                "step_index": 9,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:25:02Z",
                "content": "上述背景搜索已完成，无遗漏。"
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");

        let events = parsed(&lines);
        let phases: Vec<_> = events
            .iter()
            .filter_map(|e| match e {
                Event::Assistant { text, phase, .. } => Some((text.as_str(), *phase)),
                _ => None,
            })
            .collect();
        assert_eq!(
            phases,
            [
                ("正在扫描发布脚本。", Some(ReplyPhase::Commentary)),
                ("完整发布流程梳理报告。", Some(ReplyPhase::Final)),
                ("上述背景搜索已完成，无遗漏。", Some(ReplyPhase::Final)),
            ]
        );
    }

    #[test]
    fn daemon_schedule_and_killed_tasks_do_not_block_turn_closing() {
        let lines = [
            serde_json::json!({
                "step_index": 1,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-06T08:30:00Z",
                "content": "<USER_REQUEST>\n启动监听并设置提醒\n</USER_REQUEST>"
            }),
            serde_json::json!({
                "step_index": 2,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:30:01Z",
                "tool_calls": [
                    {"name": "run_command", "args": {"CommandLine": "\"npm run dev\"", "IsDaemon": "true"}},
                    {"name": "schedule", "args": {"DurationSeconds": "600", "Prompt": "\"check\""}},
                    {"name": "run_command", "args": {"CommandLine": "\"sleep 30\""}}
                ]
            }),
            serde_json::json!({
                "step_index": 3,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Tool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-10"
            }),
            serde_json::json!({
                "step_index": 4,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Tool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-11"
            }),
            serde_json::json!({
                "step_index": 5,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "RUNNING",
                "content": "Tool is running as a background task with task id: 11111111-1111-4111-8111-111111111111/task-12"
            }),
            serde_json::json!({
                "step_index": 6,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "tool_calls": [{"name": "manage_task", "args": {"Action": "\"kill\"", "TaskId": "\"11111111-1111-4111-8111-111111111111/task-12\""}}]
            }),
            serde_json::json!({
                "step_index": 7,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "ERROR",
                "content": "Encountered error in step execution: cannot kill task \"11111111-1111-4111-8111-111111111111/task-12\": task is not running (status: CANCELED)"
            }),
            serde_json::json!({
                "step_index": 8,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-12-06T08:30:10Z",
                "content": "服务已启动。"
            }),
        ]
        .iter()
        .map(Value::to_string)
        .collect::<Vec<_>>()
        .join("\n");

        let events = parsed(&lines);
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Assistant { text, phase: Some(ReplyPhase::Final), .. } if text == "服务已启动。"
        )));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Turn { .. }))
                .count(),
            1
        );
        assert!(!events.iter().any(|e| matches!(e, Event::Pause { .. })));
    }

    #[test]
    fn compact_summary_reads_latest_checkpoint_prefers_full_log_and_handles_edge_cases() {
        use crate::harness::{
            agy::Antigravity,
            compact::{CompactCache, ScanLimits, SUMMARY_MAX_CHARS},
            CompactSummaryStatus, Harness,
        };
        use std::fs;

        let dir = tempfile::tempdir().unwrap();
        let agy = Antigravity::new(&dir.path().join("agy-home"));
        let logs_dir = dir
            .path()
            .join("agy-home/brain/20434c46-134f-4768-91b0-08618ca01fb8/.system_generated/logs");
        fs::create_dir_all(&logs_dir).unwrap();
        let compact_path = logs_dir.join("transcript.jsonl");
        let full_path = logs_dir.join("transcript_full.jsonl");

        // 1. 缺檔或無 CHECKPOINT 時回傳 NotFound。
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::NotFound
        );
        let user_line = |step: u64, ts: &str, body: &str| {
            serde_json::json!({
                "step_index": step,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": ts,
                "content": format!("<USER_REQUEST>\n{body}\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>")
            })
        };
        fs::write(
            &full_path,
            format!("{}\n", user_line(1, "2026-12-06T01:00:00Z", "初始需求")),
        )
        .unwrap();
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::NotFound
        );

        // 2. 兩份 CHECKPOINT 時取最新，優先讀同目錄 transcript_full.jsonl 的 <summary>...</summary>，
        //    排除 SYSTEM_MESSAGE、GENERIC 工具結果與非 USER_EXPLICIT 輸入，並跳過尾端半行。
        let t_old = "2026-12-06T02:00:00Z";
        let t_new = "2026-12-06T05:20:10Z";
        let expected_at = crate::transcript::parse_timestamp(t_new).unwrap();
        let checkpoint_content = |summary_body: &str| {
            // 故意在 # User Requests 摘錄內嵌入 <summary> 字樣，驗證會從最後一個 </summary> 往前找最近的開頭標籤。
            format!(
                "# Resuming from a compaction\n\nYou are continuing work on the task described above, but you have lost access to the full conversation history, and need to resume work efficiently using the progress summary below:\n\nThis summary was generated at {t_new}.\n\n# User Requests\n1. 旧请求摘录引用了：\n<summary>\n这不是摘要而是请求引用\n</summary>\n<truncated 512 bytes>\n\n<summary>\n{summary_body}\n</summary>\n\n# Running Background Tasks\n- none\n\n# Conversation Logs\n- `<appDataDir>/brain/id/.system_generated/logs/transcript.jsonl`"
            )
        };
        let full_records = [
            serde_json::json!({
                "step_index": 10,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": t_old,
                "content": checkpoint_content("第一份旧进度摘要")
            }),
            user_line(11, "2026-12-06T02:05:00Z", "旧摘要后的提问"),
            serde_json::json!({
                "step_index": 20,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": t_new,
                "content": checkpoint_content("### 1. 任務概覽\n已完成外掛介面設計與實證。")
            }),
            // 系統通知、超長工具結果、模型注入的 USER_INPUT 都不計入未涵蓋輪數。
            serde_json::json!({
                "step_index": 21,
                "source": "SYSTEM",
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-12-06T05:20:15Z",
                "content": "<SYSTEM_MESSAGE>\n[Notice] Resumed\n</SYSTEM_MESSAGE>"
            }),
            serde_json::json!({
                "step_index": 22,
                "source": "MODEL",
                "type": "GENERIC",
                "status": "DONE",
                "created_at": "2026-12-06T05:20:20Z",
                "content": format!("Created At: 2026-12-06T05:20:20Z\n{}", "g".repeat(600_000))
            }),
            serde_json::json!({
                "step_index": 23,
                "source": "MODEL",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-12-06T05:20:25Z",
                "content": "<USER_REQUEST>\n内部注入不算用户轮数\n</USER_REQUEST>"
            }),
            user_line(24, "2026-12-06T05:21:00Z", "第一轮真实追问"),
            user_line(25, "2026-12-06T05:22:00Z", "第二轮真实追问"),
        ];
        let base_full_text = full_records
            .iter()
            .map(|v| format!("{v}\n"))
            .collect::<String>();
        let mut full_with_plain_tail = base_full_text.clone();
        full_with_plain_tail.push_str(
            r#"{"step_index":26,"source":"MODEL","type":"PLANNER_RESPONSE","content":"普通回复写一半"#,
        );
        fs::write(&full_path, &full_with_plain_tail).unwrap();

        // 精簡版 transcript.jsonl 照真實結構合成：<truncated 20998 bytes> 切掉了開頭 <summary>，
        // 只剩 # User Requests 請求摘錄與摘要尾端幾行加 </summary>。
        let real_truncated_compact = concat!(
            "# Resuming from a compaction\n\n",
            "You are continuing work on the task described above, but you have lost access to the full conversation history, ",
            "and need to resume work efficiently using the progress summary below:\n\n",
            "This summary was generated at 2026-12-06T05:20:10Z.\n\n",
            "# User Requests\n",
            "The following were user requests from the truncated conversation in chronological order:\n",
            "1. 请修复任务列表\n",
            "<truncated 20998 bytes>\n",
            "残余摘要末尾几句。\n",
            "</summary>\n\n",
            "# Conversation Logs\n",
            "- `<appDataDir>/brain/20434c46-134f-4768-91b0-08618ca01fb8/.system_generated/logs/transcript.jsonl`"
        );
        fs::write(
            &compact_path,
            format!(
                "{}\n",
                serde_json::json!({
                    "step_index": 20,
                    "source": "SYSTEM",
                    "type": "CHECKPOINT",
                    "status": "DONE",
                    "created_at": t_new,
                    "truncated_fields": ["content"],
                    "content": real_truncated_compact
                })
            ),
        )
        .unwrap();
        fs::File::open(&full_path)
            .unwrap()
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(900_000_000))
            .unwrap();

        // 當同目錄存在 transcript_full.jsonl 時，自動優先讀取完整版並精確返回摘要。
        let summary = agy.latest_compact_summary(&compact_path);
        assert_eq!(summary.status, CompactSummaryStatus::Available);
        assert_eq!(
            summary.text.as_deref(),
            Some("### 1. 任務概覽\n已完成外掛介面設計與實證。")
        );
        assert_eq!(summary.at, Some(expected_at));
        assert_eq!(summary.uncovered_turns, Some(2));
        assert!(summary.count_exact);
        assert!(!summary.truncated);

        // 若尾端附帶正在寫入、尚未換行的 CHECKPOINT 半行，回傳 Unreadable，絕不跳過它去回傳舊摘要。
        let mut full_with_cp_tail = base_full_text;
        full_with_cp_tail
            .push_str(r#"{"step_index":26,"source":"SYSTEM","type":"CHECKPOINT","content":"半行"#);
        fs::write(&full_path, &full_with_cp_tail).unwrap();
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::Unreadable
        );

        // 3. 當 transcript_full.jsonl 缺檔，而精簡版 transcript.jsonl 因 <truncated ...> 切掉 <summary> 開頭（或格式未核實）時，
        //    回傳 Unreadable，絕不把 # User Requests 請求摘錄當成摘要回傳！
        fs::remove_file(&full_path).unwrap();
        let fallback = agy.latest_compact_summary(&compact_path);
        assert_eq!(fallback.status, CompactSummaryStatus::Unreadable);
        assert!(fallback.text.is_none());

        // 無成對 <summary> 的未核實 CHECKPOINT 同樣回傳 Unreadable。
        fs::write(
            &full_path,
            format!(
                "{}\n",
                serde_json::json!({
                    "step_index": 20,
                    "source": "SYSTEM",
                    "type": "CHECKPOINT",
                    "status": "DONE",
                    "created_at": t_new,
                    "content": "# Resuming from a compaction\n未经核实的无标签文本"
                })
            ),
        )
        .unwrap();
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::Unreadable
        );

        // 4. 損壞、未完成（RUNNING）或超長的最新 CHECKPOINT 回傳 Unreadable，不退回舊摘要。
        let corrupt = format!(
            "{}\n{{\"step_index\":30,\"source\":\"SYSTEM\",\"type\":\"CHECKPOINT\",\"content\":broken}}\n",
            serde_json::json!({
                "step_index": 10,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": t_old,
                "content": checkpoint_content("旧摘要")
            })
        );
        fs::write(&full_path, corrupt).unwrap();
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::Unreadable
        );

        let running_cp = format!(
            "{}\n{}\n",
            serde_json::json!({
                "step_index": 10,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": t_old,
                "content": checkpoint_content("旧摘要")
            }),
            serde_json::json!({
                "step_index": 20,
                "source": "SYSTEM",
                "type": "CHECKPOINT",
                "status": "RUNNING",
                "created_at": t_new,
                "content": ""
            }),
        );
        fs::write(&full_path, running_cp).unwrap();
        assert_eq!(
            agy.latest_compact_summary(&full_path).status,
            CompactSummaryStatus::Unreadable
        );

        let small_limits = ScanLimits {
            max_line: 256,
            ..ScanLimits::default()
        };
        let oversize = format!(
            "{}\n{}\n",
            serde_json::json!({"step_index":10,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":t_old,"content":"<summary>\n旧\n</summary>"}),
            serde_json::json!({"step_index":20,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":t_new,"content":format!("<summary>\n{}\n</summary>", "长".repeat(300))}),
        );
        fs::write(&full_path, oversize).unwrap();
        assert_eq!(
            latest_compact_summary(&full_path, &CompactCache::default(), small_limits).status,
            CompactSummaryStatus::Unreadable
        );

        // 5. 超過掃描預算回傳 NotFound；超長 UTF-8 安全截短並標記 truncated = true。
        let tight_budget = ScanLimits {
            budget: 128 * 1024,
            chunk: 32 * 1024,
            ..ScanLimits::default()
        };
        let mut beyond = format!(
            "{}\n",
            serde_json::json!({"step_index":1,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":t_old,"content":"<summary>\n远古摘要\n</summary>"})
        );
        let pad = format!(
            "{}\n",
            serde_json::json!({"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":t_new,"content":"x".repeat(4096)})
        );
        while (beyond.len() as u64) <= tight_budget.budget + 16_384 {
            beyond.push_str(&pad);
        }
        fs::write(&full_path, beyond).unwrap();
        assert_eq!(
            latest_compact_summary(&full_path, &CompactCache::default(), tight_budget).status,
            CompactSummaryStatus::NotFound
        );

        let long_utf8 = format!(
            "首段摘要🛰️{}末段結論🎯",
            "繁".repeat(SUMMARY_MAX_CHARS + 400)
        );
        fs::write(
            &full_path,
            format!(
                "{}\n",
                serde_json::json!({"step_index":5,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","created_at":t_new,"content":checkpoint_content(&long_utf8)})
            ),
        )
        .unwrap();
        let trunc = agy.latest_compact_summary(&full_path);
        assert_eq!(trunc.status, CompactSummaryStatus::Available);
        assert!(trunc.truncated);
        let txt = trunc.text.unwrap();
        assert!(txt.starts_with("首段摘要🛰️") && txt.ends_with("末段結論🎯"));
        assert!(txt.chars().count() <= SUMMARY_MAX_CHARS);
    }

    #[test]
    fn compact_summary_rejects_internal_truncation_inside_summary_tags() {
        use crate::harness::{agy::Antigravity, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let agy = Antigravity::new(&dir.path().join("agy-home"));
        let path = dir.path().join("transcript.jsonl");
        let content = concat!(
            "# Resuming from a compaction\n\n# User Requests\n1. 请求一\n\n",
            "<summary>\n前段摘要\n<truncated 4096 bytes>\n后段残片\n</summary>"
        );
        std::fs::write(
            &path,
            format!(
                "{}\n",
                serde_json::json!({
                    "step_index": 5,
                    "source": "SYSTEM",
                    "type": "CHECKPOINT",
                    "status": "DONE",
                    "created_at": "2026-12-06T05:00:00Z",
                    "truncated_fields": ["content"],
                    "content": content
                })
            ),
        )
        .unwrap();

        // 摘要正文內部遭 <truncated N bytes> 截斷時回傳 Unreadable，不回傳殘缺內容。
        assert_eq!(
            agy.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );
    }

    #[test]
    fn compact_summary_picks_nearest_summary_tag_before_last_closing_tag() {
        // # User Requests 中若包含完整的 <summary>...</summary> 引用，仍準確取最後一組真正摘要。
        let raw = concat!(
            "# User Requests\n1. 用户引用了：\n<summary>\n旧引用内容\n</summary>\n\n",
            "<summary>\n真正最新的进度摘要\n</summary>\n\n# Conversation Logs\n- log"
        );
        assert_eq!(
            extract_agy_checkpoint_text(raw).as_deref(),
            Some("真正最新的进度摘要")
        );
    }

    #[test]
    fn byte_prefilter_skips_streaming_running_lines_and_matches_full_json_parsing() {
        let conv = "00000000-0000-4000-8000-000000000001";
        let task_id = format!("{conv}/task-7");

        // 確認串流中的一般 RUNNING 中間行在進入 serde_json::from_slice 前即被位元組預篩攔下。
        let streaming_lines = [
            serde_json::json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "RUNNING",
                "created_at": "2026-10-15T07:15:01Z",
                "thinking": "正在檢視程式碼與規劃步驟…",
                "content": "稍候，先讀取設定檔。"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 2,
                "type": "GENERIC",
                "status": "RUNNING",
                "created_at": "2026-10-15T07:15:02Z",
                "content": "Executing read_file on /work/app/src/lib.rs"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 3,
                "type": "CHECKPOINT",
                "status": "RUNNING",
                "created_at": "2026-10-15T07:15:03Z",
                "content": ""
            })
            .to_string(),
        ];
        for raw in &streaming_lines {
            assert!(!may_handle_agy_line(raw.as_bytes()), "{raw}");
        }

        // 涵蓋完整會話流程：RUNNING 中間行、DONE 提問與規劃、GENERIC RUNNING 背景命令啟動、Pause、
        // SYSTEM_MESSAGE 背景完成、GENERIC ERROR、ERROR_MESSAGE（RUNNING 與 DONE）及 CHECKPOINT DONE。
        let mixed_lines = vec![
            serde_json::json!({
                "step_index": 0,
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:00Z",
                "content": "<USER_REQUEST>\n执行后台构建并检查状态\n</USER_REQUEST>"
            })
            .to_string(),
            streaming_lines[0].clone(),
            serde_json::json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:01.500Z",
                "model": "gemini-3-pro",
                "thinking": "启动后台命令",
                "content": "开始在后台运行检查。",
                "tool_calls": [{
                    "name": "run_command",
                    "args": {
                        "CommandLine": "\"./scripts/check.sh\"",
                        "toolSummary": "\"Run check script\""
                    }
                }]
            })
            .to_string(),
            streaming_lines[1].clone(),
            // GENERIC + RUNNING 背景任務啟動行必須通過預篩並登記背景任務，使後續無工具回覆發出 Pause。
            serde_json::json!({
                "step_index": 2,
                "type": "GENERIC",
                "status": "RUNNING",
                "created_at": "2026-10-15T07:15:02.200Z",
                "content": format!("Tool is running as a background task with task id: {task_id}")
            })
            .to_string(),
            serde_json::json!({
                "step_index": 3,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:02.800Z",
                "content": "等待后台脚本完成。"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 4,
                "type": "SYSTEM_MESSAGE",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:04Z",
                "content": format!("<SYSTEM_MESSAGE>\nTask id \"{task_id}\" finished with result:\nCommand exited with code 0.\n\nCommand output:\nall green\n</SYSTEM_MESSAGE>")
            })
            .to_string(),
            serde_json::json!({
                "step_index": 5,
                "type": "GENERIC",
                "status": "ERROR",
                "created_at": "2026-10-15T07:15:05Z",
                "error": "step execution failed"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 6,
                "type": "ERROR_MESSAGE",
                "status": "RUNNING",
                "created_at": "2026-10-15T07:15:06Z",
                "message": "transient stream warning"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 6,
                "type": "ERROR_MESSAGE",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:06.500Z",
                "message": "rate limit exceeded"
            })
            .to_string(),
            streaming_lines[2].clone(),
            serde_json::json!({
                "step_index": 7,
                "type": "CHECKPOINT",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:07Z",
                "content": "<summary>\n已完成\n</summary>"
            })
            .to_string(),
            serde_json::json!({
                "step_index": 8,
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "created_at": "2026-10-15T07:15:08Z",
                "content": "全部检查已完成。"
            })
            .to_string(),
        ];

        assert!(may_handle_agy_line(mixed_lines[4].as_bytes()));
        assert!(may_handle_agy_line(mixed_lines[7].as_bytes()));
        assert!(may_handle_agy_line(mixed_lines[9].as_bytes()));

        let mut parser = Parser::new(Some("/work/app".into()));
        let mut events = Vec::new();
        for line in &mixed_lines {
            parser.parse_line(line.as_bytes(), &mut events);
        }

        // 對照注入無害欄位（強制通過 may_handle_agy_line 走 serde_json::from_slice）的完整 JSON 解析結果，確保事件完全一致。
        let mut full_parser = Parser::new(Some("/work/app".into()));
        let mut full_events = Vec::new();
        for (idx, line) in mixed_lines.iter().enumerate() {
            let offset = idx as u64 * 1000;
            let mut val: Value = serde_json::from_str(line).unwrap();
            val["_prefilter_force"] = Value::String("DONE".into());
            let forced_raw = serde_json::to_vec(&val).unwrap();
            full_parser.parse_line_at(offset, &forced_raw, &mut full_events);
        }

        let mut offset_parser = Parser::new(Some("/work/app".into()));
        let mut offset_events = Vec::new();
        for (idx, line) in mixed_lines.iter().enumerate() {
            offset_parser.parse_line_at(idx as u64 * 1000, line.as_bytes(), &mut offset_events);
        }
        assert_eq!(offset_events, full_events);
        assert!(events.iter().any(|e| matches!(
            e,
            Event::Pause {
                workflows: Some(1),
                ..
            }
        )));
        assert!(events
            .iter()
            .any(|e| matches!(e, Event::Result { ok: true, .. })));
        assert!(events.iter().any(|e| matches!(e, Event::Compact { .. })));
        assert!(events.iter().any(|e| matches!(e, Event::Turn { .. })));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, Event::Error { .. }))
                .count(),
            2
        );
    }
}
