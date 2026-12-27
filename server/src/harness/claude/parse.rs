//! Claude Code 逐字稿（JSONL）的解析：把原生紀錄的一行整理成對話事件（共用的事件格式、依視窗讀的方法、
//! 文字工具見 transcript.rs）。回退（/rewind）丟掉的分支不顯示；另外從紀錄找背景跑著的命令、這一輪是不是
//! 停下來等子代理，以及紀錄裡出現過的工作目錄。

use crate::transcript::*;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    io::{self, BufRead, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};

struct Meta {
    uuid: Option<String>,
    at: Option<u64>,
    /// 這一行的工作目錄（Claude 每一行都帶）。
    cwd: Option<String>,
}

/// 逐行整理事件；記住工具呼叫的名稱，讓之後的結果能依工具呈現。
pub struct Parser {
    full_replies: bool,
    tools: HashMap<String, String>,
    cwd: Option<String>,
    /// 這一輪各則回覆的費用（訊息 ID → 美元）：同一則回覆會寫好幾行，取最後一行。
    costs: TurnCosts,
    speed: TurnSpeed,
    /// CLI 會反覆寫入相同的標題與權限模式，只在改變時送出。
    title: Option<String>,
    mode: Option<String>,
    status: Status,
    sent: Status,
    /// 目前這一行在回退丟掉的分支裡。
    abandoned: bool,
    /// 讀的是子代理自己的紀錄（每一行都是 isSidechain）：不跳過子代理的行。
    sidechain: bool,
    /// 目前這一輪（從你的提問或斜杠命令開始）：補上 SDK 沒寫的「一輪結束」用。
    round: Round,
    /// 讀到的第一個分界。從檔案中間開始讀時，它之前這一輪是否已開始、是否已答完、花費多少都不知道
    /// （見 `read` 的往前補讀）。
    mark: Option<Mark>,
}

/// 一輪的分界：你的提問或斜杠命令開始一輪，或一輪結束。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mark {
    Start,
    End,
}

/// 一輪到目前為止：有沒有開始、提問的時間、最後一筆內容的時間，以及最後的內容是不是回覆的文字。
/// codeg 這類用 SDK 跑的對話不寫一輪結束（turn_duration）：下一則提問來的時候，上一輪最後是回答
/// （不是還在跑工具）就算答完，補一個結束，網頁照樣有收尾列（複製、回到提問、用時、花費）。
/// `paused`：這一輪中途停下來等過子代理（見 [`Event::Pause`]），用時從提問算到真正結束。
#[derive(Debug, Default, Clone, Copy)]
struct Round {
    open: bool,
    asked_at: Option<u64>,
    last_at: Option<u64>,
    answered: bool,
    paused: bool,
}

/// 保守位元組預篩：略過不可能影響 `Parser::observe` 或 `Parser::dispatch` 的純內部紀錄行
///（例如大型 `api-request-blob`、`file-history-snapshot` 等），避免無謂配置 `serde_json::Value` DOM。
fn may_handle_claude_line(raw: &[u8]) -> bool {
    let trimmed = raw.trim_ascii_start();
    if let Some(rest) = trimmed.strip_prefix(br#"{"type":""#) {
        if let Some(end) = memchr::memchr(b'"', rest) {
            let kind = &rest[..end];
            if !kind.contains(&b'\\') {
                if matches!(
                    kind,
                    b"user"
                        | b"assistant"
                        | b"system"
                        | b"api-request"
                        | b"attachment"
                        | b"ai-title"
                        | b"summary"
                        | b"cost-state"
                        | b"permission-mode"
                ) {
                    return true;
                }
                if matches!(
                    kind,
                    b"api-request-blob"
                        | b"api-request-route"
                        | b"api-request-shape"
                        | b"atis-latch"
                        | b"isolation-latch"
                        | b"mode"
                        | b"last-prompt"
                        | b"queue-operation"
                        | b"file-history-delta"
                        | b"file-history-snapshot"
                        | b"relocated"
                        | b"worktree-state"
                        | b"tools-used"
                        | b"call-started"
                ) {
                    return memchr::memmem::find(raw, br#""permissionMode""#).is_some()
                        || memchr::memmem::find(raw, br#""effort""#).is_some();
                }
            }
        }
    }
    [
        br#""user""#.as_slice(),
        br#""assistant""#.as_slice(),
        br#""system""#.as_slice(),
        br#""api-request""#.as_slice(),
        br#""attachment""#.as_slice(),
        br#""ai-title""#.as_slice(),
        br#""summary""#.as_slice(),
        br#""cost-state""#.as_slice(),
        br#""permission-mode""#.as_slice(),
        br#""permissionMode""#.as_slice(),
        br#""effort""#.as_slice(),
    ]
    .iter()
    .any(|needle| memchr::memmem::find(raw, needle).is_some())
}

impl Parser {
    /// `cwd` 是行內沒有工作目錄時，用來縮短檔案路徑的預設目錄。
    pub fn new(cwd: Option<String>) -> Self {
        Self {
            full_replies: false,
            tools: HashMap::new(),
            cwd,
            costs: TurnCosts::default(),
            speed: TurnSpeed::default(),
            title: None,
            mode: None,
            status: Status::default(),
            sent: Status::default(),
            abandoned: false,
            sidechain: false,
            round: Round::default(),
            mark: None,
        }
    }

    /// 讀子代理自己的紀錄（`<會話>/subagents/agent-<id>.jsonl`）。
    pub fn subagent(cwd: Option<String>) -> Self {
        Self {
            sidechain: true,
            ..Self::new(cwd)
        }
    }

    pub fn line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        if raw.len() > LINE_LIMIT || !may_handle_claude_line(raw) {
            return;
        }
        if let Ok(value) = serde_json::from_slice::<Value>(raw) {
            self.value(&value, out);
        }
    }

    pub fn value(&mut self, line: &Value, out: &mut Vec<Event>) {
        if !self.sidechain && line["isSidechain"].as_bool() == Some(true) {
            return;
        }
        // 回退丟掉的分支：對話內容不顯示，也不影響狀態（上下文、模型）。
        if self.abandoned
            && matches!(
                line["type"].as_str(),
                Some("user" | "assistant" | "system" | "attachment" | "progress")
            )
        {
            return;
        }
        let meta = Meta {
            uuid: line["uuid"].as_str().map(String::from),
            at: line["timestamp"].as_str().and_then(parse_timestamp),
            cwd: line["cwd"]
                .as_str()
                .filter(|cwd| !cwd.is_empty())
                .map(String::from),
        };
        self.observe(line);
        let start = out.len();
        self.dispatch(line, &meta, out);
        self.track(start, out);
    }

    /// 依這一行新增的事件記下這一輪走到哪裡；新的一輪開始時，上一輪答完了卻沒寫結束就補上。
    fn track(&mut self, start: usize, out: &mut Vec<Event>) {
        let mut index = start;
        while index < out.len() {
            match &out[index] {
                Event::User { at, .. } | Event::Command { at, .. } => {
                    let at = *at;
                    self.mark.get_or_insert(Mark::Start);
                    // 停下來等子代理時你又問了：上一輪收在這裡（不然它的花費會被丟掉）。
                    if self.round.open && (self.round.answered || self.round.paused) {
                        let ms = match (self.round.asked_at, self.round.last_at) {
                            (Some(asked), Some(last)) => last.saturating_sub(asked),
                            _ => 0,
                        };
                        let (cost, tokens) = self.costs.take();
                        let turn = Event::Turn {
                            at: self.round.last_at,
                            ms,
                            messages: None,
                            cost,
                            tps: self.speed.take(),
                            tokens,
                        };
                        out.insert(index, turn);
                        index += 1;
                    }
                    // 新的一輪從你的訊息開始：上一輪沒寫到用時的花費與速度不帶過來。
                    self.costs.clear();
                    self.speed.clear();
                    self.round = Round {
                        open: true,
                        asked_at: at,
                        last_at: at,
                        answered: false,
                        paused: false,
                    };
                }
                Event::Pause { at, .. } => {
                    self.round.paused = true;
                    self.round.last_at = at.or(self.round.last_at);
                }
                Event::Assistant { at, phase, .. } => {
                    if *phase != Some(ReplyPhase::Commentary) {
                        self.round.answered = true;
                    }
                    self.round.last_at = at.or(self.round.last_at);
                }
                Event::Thinking { at, .. } | Event::Tool { at, .. } | Event::Result { at, .. } => {
                    self.round.answered = false;
                    self.round.last_at = at.or(self.round.last_at);
                }
                Event::Turn { .. } => {
                    self.round.open = false;
                    self.mark.get_or_insert(Mark::End);
                }
                _ => {}
            }
            index += 1;
        }
    }

    fn dispatch(&mut self, line: &Value, meta: &Meta, out: &mut Vec<Event>) {
        match line["type"].as_str() {
            Some("user") => self.user(line, meta, out),
            Some("assistant") => self.assistant(line, meta, out),
            Some("system") => {
                let before = out.len();
                system(line, meta, out);
                // 一輪結束：帶上這一輪的花費與速度，下一輪重新累計。中途停下來等過子代理的那一輪，
                // CLI 記的用時只是最後一段，改成從提問算到這裡。
                if let Some(Event::Turn {
                    at,
                    ms,
                    cost,
                    tps,
                    tokens,
                    ..
                }) = out[before..].last_mut()
                {
                    (*cost, *tokens) = self.costs.take();
                    *tps = self.speed.take();
                    if self.round.paused {
                        if let (Some(asked), Some(end)) = (self.round.asked_at, *at) {
                            *ms = (*ms).max(end.saturating_sub(asked));
                        }
                    }
                }
            }
            // 送出 API 請求的時間（Claude Code 2.1.300 起）：回覆以 requestRef 指回來，算輸出速度。
            Some("api-request") => {
                if let (Some(id), Some(at)) = (line["id"].as_str(), meta.at) {
                    self.speed.sent(id, at);
                }
            }
            Some("attachment") => attachment(line, meta, out),
            Some("ai-title") => self.title(&line["aiTitle"], out),
            Some("summary") => self.title(&line["summary"], out),
            Some("cost-state") => out.push(Event::Cost {
                usd: line["totalCostUSD"].as_f64(),
                added: number(&line["totalLinesAdded"]),
                removed: number(&line["totalLinesRemoved"]),
                ms: number(&line["totalDuration"]),
            }),
            Some("permission-mode") => {
                if let Some(value) = line["permissionMode"].as_str() {
                    if self.mode.as_deref() != Some(value) {
                        self.mode = Some(value.into());
                        out.push(Event::Mode {
                            value: value.into(),
                        });
                    }
                }
            }
            _ => {}
        }
        if self.status != self.sent
            || (self.status.context_tokens.is_some()
                && line["type"] == "system"
                && line["subtype"] == "compact_boundary")
        {
            self.sent = self.status.clone();
            out.push(Event::Status(self.status.clone()));
        }
    }

    /// 從每一行收集 CLI 目前的設定：審批模式與思考強度寫在多數行上，模型與用量在回覆裡，
    /// 模型的完整名稱（含 1M 上下文）在 model 附件裡。
    fn observe(&mut self, line: &Value) {
        let text = |value: &Value| {
            value
                .as_str()
                .map(str::trim)
                .filter(|text| !text.is_empty() && text.len() <= 80)
                .map(String::from)
        };
        if let Some(mode) = text(&line["permissionMode"]) {
            self.status.permission_mode = Some(mode);
        }
        if let Some(effort) = text(&line["effort"]) {
            self.status.effort = Some(effort);
        }
        match line["type"].as_str() {
            Some("assistant") => {
                let message = &line["message"];
                let Some(model) = text(&message["model"]).filter(|model| model != "<synthetic>")
                else {
                    return;
                };
                if self.status.model.as_deref() != Some(&model) {
                    // 換了模型，舊的完整名稱不再適用。
                    if self
                        .status
                        .model
                        .as_ref()
                        .is_some_and(|current| !model.starts_with(current.trim_end_matches("[1m]")))
                    {
                        self.status.model_name = None;
                        self.status.context_window = None;
                    }
                    self.status.model = Some(model);
                }
                let usage = &message["usage"];
                if let Some(speed) = text(&usage["speed"]) {
                    self.status.speed = Some(speed);
                }
                let parts = ContextUsage {
                    input: number(&usage["input_tokens"]).unwrap_or(0),
                    cache_read: number(&usage["cache_read_input_tokens"]).unwrap_or(0),
                    cache_write: number(&usage["cache_creation_input_tokens"]).unwrap_or(0),
                    output: number(&usage["output_tokens"]).unwrap_or(0),
                };
                let tokens = parts.input + parts.cache_read + parts.cache_write;
                if tokens > 0 {
                    self.status.context_tokens = Some(tokens);
                    self.status.context_usage = Some(parts);
                }
            }
            Some("system") if line["subtype"] == "compact_boundary" => {
                self.status.context_tokens =
                    number(&line["compactMetadata"]["postTokens"]).filter(|tokens| *tokens > 0);
                self.status.context_usage = None;
            }
            Some("permission-mode") => {
                if let Some(mode) = text(&line["permissionMode"]) {
                    self.status.permission_mode = Some(mode);
                }
            }
            Some("attachment") if line["attachment"]["type"].as_str() == Some("model") => {
                let identity = &line["attachment"]["identity"];
                if let Some(id) = text(&identity["modelId"]) {
                    self.status.context_window = Some(super::models::inferred_window(&[
                        &id,
                        identity["marketingName"].as_str().unwrap_or_default(),
                    ]));
                    self.status.model = Some(id);
                }
                if let Some(name) = text(&identity["marketingName"]) {
                    self.status.model_name = Some(name);
                }
            }
            _ => {}
        }
    }

    fn title(&mut self, value: &Value, out: &mut Vec<Event>) {
        let Some(text) = value
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(|text| keep_head(text, TITLE_TEXT))
        else {
            return;
        };
        if self.title.as_ref() != Some(&text) {
            self.title = Some(text.clone());
            out.push(Event::Title { text });
        }
    }

    fn user(&mut self, line: &Value, meta: &Meta, out: &mut Vec<Event>) {
        // 內部注入的內容（技能展開、壓縮摘要等）不是使用者輸入。
        if line["isMeta"].as_bool() == Some(true)
            || line["isCompactSummary"].as_bool() == Some(true)
        {
            return;
        }
        let mut texts = Vec::new();
        let mut images = 0u32;
        match &line["message"]["content"] {
            Value::String(text) => user_text(text, meta, &mut texts, out),
            Value::Array(blocks) => {
                for block in blocks {
                    match block["type"].as_str() {
                        Some("text") => {
                            if let Some(text) = block["text"].as_str() {
                                user_text(text, meta, &mut texts, out);
                            }
                        }
                        Some("image") => images += 1,
                        Some("tool_result") => self.result(block, line, meta, out),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
        let text = texts.join("\n\n");
        // 從 Tap-Code 上傳、用 @路徑引用的圖：在對話裡顯示成縮圖（排在貼上的圖後面，讀法見
        // images.rs），路徑不留在文字裡（跟 Codex 的會話一樣）。
        let uploads = crate::uploads::image_paths(&text).len() as u32;
        let text = if uploads > 0 {
            crate::uploads::strip_images(&text).trim().to_string()
        } else {
            text
        };
        let images = images + uploads;
        if !text.is_empty() || images > 0 {
            out.push(Event::User {
                uuid: meta.uuid.clone(),
                at: meta.at,
                text: keep_head(&text, PROMPT_TEXT),
                images: (images > 0).then_some(images),
                origin: None,
            });
        }
    }

    fn assistant(&mut self, line: &Value, meta: &Meta, out: &mut Vec<Event>) {
        let message = &line["message"];
        if let Some(model) = message["model"]
            .as_str()
            .filter(|model| *model != "<synthetic>")
        {
            let key = message["id"]
                .as_str()
                .or_else(|| line["requestId"].as_str())
                .unwrap_or_default();
            self.costs.put(
                key,
                model,
                crate::harness::claude::usage::tokens(&message["usage"]),
                crate::pricing::claude_message(model, &message["usage"]),
            );
            if let (Some(request), Some(at)) = (line["requestRef"].as_str(), meta.at) {
                let output = message["usage"]["output_tokens"].as_u64().unwrap_or(0);
                self.speed.reply(request, at, output);
            }
        }
        // CLI 自己合成的訊息（例如本機指令後的「No response requested.」）不是模型回覆；
        // 保留 API 錯誤、觸發限額（rate_limit）與驗證失敗等錯誤提示，改以錯誤事件呈現。
        if message["model"].as_str() == Some("<synthetic>") {
            let text = match &message["content"] {
                Value::String(text) => text.clone(),
                Value::Array(blocks) => blocks
                    .iter()
                    .filter_map(|block| block["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n"),
                _ => String::new(),
            };
            let text = strip_ansi(&text);
            let text = text.trim();
            let is_api_error = line["isApiErrorMessage"].as_bool() == Some(true)
                || line["error"]
                    .as_str()
                    .is_some_and(|kind| !kind.trim().is_empty());
            if !text.is_empty() && (is_api_error || text.starts_with("API Error")) {
                out.push(Event::Error {
                    at: meta.at,
                    text: keep_head(text, ERROR_TEXT),
                    retry_in_ms: None,
                    attempt: None,
                    max: None,
                });
            }
            return;
        }
        let model = message["model"]
            .as_str()
            .filter(|model| !model.is_empty())
            .map(String::from);
        let fast = message["usage"]["speed"].as_str() == Some("fast");
        let stop_is_tool = message["stop_reason"].as_str() == Some("tool_use");
        let blocks = match &message["content"] {
            Value::Array(blocks) => blocks,
            Value::String(text) => {
                let phase = stop_is_tool.then_some(ReplyPhase::Commentary);
                assistant_text(text, model, fast, phase, meta, self.full_replies, out);
                return;
            }
            _ => return,
        };
        let has_tool = blocks.iter().any(|block| {
            block["type"].as_str() == Some("tool_use")
                && block["name"].as_str() != Some("SubagentHandback")
        });
        let text_phase = (stop_is_tool || has_tool).then_some(ReplyPhase::Commentary);
        for block in blocks {
            match block["type"].as_str() {
                Some("text") => assistant_text(
                    block["text"].as_str().unwrap_or_default(),
                    model.clone(),
                    fast,
                    text_phase,
                    meta,
                    self.full_replies,
                    out,
                ),
                Some("thinking") => out.push(Event::Thinking {
                    uuid: meta.uuid.clone(),
                    at: meta.at,
                    text: block["thinking"]
                        .as_str()
                        .map(str::trim)
                        .filter(|text| !text.is_empty())
                        .map(|text| keep_head(text, THINKING_TEXT)),
                    ms: number(&line["thinkingDurationMs"]),
                    title: None,
                }),
                Some("redacted_thinking") => out.push(Event::Thinking {
                    uuid: meta.uuid.clone(),
                    at: meta.at,
                    text: None,
                    ms: number(&line["thinkingDurationMs"]),
                    title: None,
                }),
                Some("tool_use") => self.tool_use(block, line, meta, out),
                // 模型中途回退：要用的模型不可用，CLI 換成另一個。網頁寫一條「模型从 X 切换到 Y」。
                Some("fallback") => {
                    if let (Some(from), Some(to)) = (
                        block["from"]["model"].as_str(),
                        block["to"]["model"].as_str(),
                    ) {
                        out.push(Event::Fallback {
                            at: meta.at,
                            from: from.to_string(),
                            to: to.to_string(),
                        });
                    }
                }
                _ => {}
            }
        }
    }

    fn tool_use(&mut self, block: &Value, line: &Value, meta: &Meta, out: &mut Vec<Event>) {
        let id = block["id"].as_str().unwrap_or_default();
        let name = block["name"].as_str().unwrap_or_default();
        let input = &block["input"];
        if !id.is_empty() {
            self.tools.insert(id.into(), name.into());
        }
        match name {
            // 子代理交回結果：當成它最後的回覆（Markdown），工具結果只是「收到」，不顯示。
            "SubagentHandback" => {
                if let Some(text) = input["message"].as_str() {
                    assistant_text(
                        text,
                        None,
                        false,
                        Some(ReplyPhase::Final),
                        meta,
                        self.full_replies,
                        out,
                    );
                }
            }
            // 任務清單只以任務事件呈現；建立的 ID 要等結果才知道。
            "TaskCreate" | "TaskList" => {}
            "TaskUpdate" => {
                if let Some(task) = id_text(&input["taskId"]) {
                    out.push(Event::Task {
                        at: meta.at,
                        op: "update",
                        id: task,
                        status: text_field(input, "status"),
                        subject: text_field(input, "subject"),
                    });
                }
            }
            "TodoWrite" => {
                if let Some(todos) = input["todos"].as_array() {
                    let items = todos
                        .iter()
                        .enumerate()
                        .map(|(index, todo)| TaskItem {
                            id: index.to_string(),
                            subject: todo["content"]
                                .as_str()
                                .or_else(|| todo["subject"].as_str())
                                .or_else(|| todo["title"].as_str())
                                .unwrap_or_default()
                                .into(),
                            status: text_field(todo, "status"),
                        })
                        .collect();
                    out.push(Event::Tasks { at: meta.at, items });
                }
            }
            "ExitPlanMode" => {
                let cwd = line["cwd"].as_str().or(self.cwd.as_deref());
                let (summary, detail) = describe(name, input, cwd);
                out.push(Event::Tool {
                    uuid: meta.uuid.clone(),
                    at: meta.at,
                    cwd: cwd.map(String::from),
                    id: id.into(),
                    name: name.into(),
                    summary,
                    detail,
                    description: description_of(name, input),
                    reads: None,
                });
                // 計畫內容若有明確步驟清單，同步轉為任務清單供頂部自動目標與工作小卡追蹤。
                if let Some(plan) = input["plan"].as_str() {
                    let items = plan_steps_from_markdown(plan);
                    if items.len() >= 2 {
                        out.push(Event::Tasks { at: meta.at, items });
                    }
                }
            }
            _ => {
                let cwd = line["cwd"].as_str().or(self.cwd.as_deref());
                let (summary, detail) = describe(name, input, cwd);
                out.push(Event::Tool {
                    uuid: meta.uuid.clone(),
                    at: meta.at,
                    cwd: cwd.map(String::from),
                    id: id.into(),
                    name: name.into(),
                    summary,
                    detail,
                    description: description_of(name, input),
                    reads: None,
                });
            }
        }
    }

    fn result(&mut self, block: &Value, line: &Value, meta: &Meta, out: &mut Vec<Event>) {
        let id = block["tool_use_id"].as_str().unwrap_or_default();
        let ok = block["is_error"].as_bool() != Some(true);
        let data = &line["toolUseResult"];
        let content = &block["content"];
        // 工具呼叫可能在更早的視窗；看不到名稱時依結構推斷。
        let name = self
            .tools
            .get(id)
            .map(String::as_str)
            .or_else(|| infer_tool(data));
        match name {
            Some("SubagentHandback") => return,
            Some("TaskCreate") => {
                let task = &data["task"];
                if let (true, Some(task_id)) = (ok, id_text(&task["id"])) {
                    out.push(Event::Task {
                        at: meta.at,
                        op: "create",
                        id: task_id,
                        status: None,
                        subject: text_field(task, "subject"),
                    });
                }
                return;
            }
            Some("TaskList") => {
                if let Some(tasks) = data["tasks"].as_array() {
                    let items = tasks
                        .iter()
                        .filter_map(|task| {
                            Some(TaskItem {
                                id: id_text(&task["id"])?,
                                subject: task["subject"].as_str().unwrap_or_default().into(),
                                status: text_field(task, "status"),
                            })
                        })
                        .collect();
                    out.push(Event::Tasks { at: meta.at, items });
                }
                return;
            }
            Some("TaskUpdate" | "TodoWrite") => return,
            _ => {}
        }
        let mut text = None;
        let mut patch = None;
        if !ok {
            text = Some(keep_head(&content_text(content), RESULT_TEXT));
        } else {
            match name {
                Some("Read") => {}
                Some("Bash") => {
                    let output = if data.is_object() {
                        strip_ansi(&join_output(
                            data["stdout"].as_str().unwrap_or_default(),
                            data["stderr"].as_str().unwrap_or_default(),
                        ))
                    } else {
                        content_text(content)
                    };
                    text = Some(keep_tail(output.trim(), BASH_TAIL));
                }
                Some("Edit" | "Write" | "MultiEdit") => match structured_patch(data) {
                    Some(found) => patch = Some(found),
                    None => text = Some(keep_head(&content_text(content), RESULT_TEXT)),
                },
                _ => text = Some(keep_head(&content_text(content), RESULT_TEXT)),
            }
        }
        out.push(Event::Result {
            uuid: meta.uuid.clone(),
            at: meta.at,
            id: id.into(),
            ok,
            text: text.filter(|text| !text.is_empty()),
            diff: patch
                .as_ref()
                .filter(|patch| !patch.hunks.is_empty())
                .map(|patch| patch.hunks.clone()),
            added: patch.as_ref().map(|patch| patch.added),
            removed: patch.as_ref().map(|patch| patch.removed),
            truncated: patch.as_ref().filter(|patch| patch.truncated).map(|_| true),
            image: has_image(content).then_some(true),
            images: Some(embedded_images(content)).filter(|count| *count > 0),
        });
    }
}

impl LineParser for Parser {
    fn retain_full_replies(&mut self) {
        self.full_replies = true;
    }

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        self.line(raw, out);
    }
}

/// 跳過回退（/rewind）丟掉的分支：只跳過對話內容，標題、模式這類設定照讀。順便記下這次讀到的第一個
/// 分界在哪一行（見 `settle`）。
struct Branches<'a> {
    parser: Parser,
    abandoned: &'a [(u64, u64)],
    first: Option<First>,
}

/// 這次讀取的第一個分界：是什麼、下一行從哪裡開始、讀完那一行時已經有幾則事件。
#[derive(Debug, Clone, Copy)]
struct First {
    mark: Mark,
    end: u64,
    cut: usize,
}

impl<'a> Branches<'a> {
    fn new(cwd: Option<&str>, abandoned: &'a [(u64, u64)]) -> Self {
        Self {
            parser: Parser::new(cwd.map(String::from)),
            abandoned,
            first: None,
        }
    }
}

impl LineParser for Branches<'_> {
    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        self.parser.line(raw, out);
    }

    fn parse_line_at(&mut self, offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        self.parser.abandoned = self
            .abandoned
            .iter()
            .any(|&(start, end)| start <= offset && offset < end);
        let seen = self.parser.mark.is_some();
        self.parser.line(raw, out);
        if let Some(mark) = self.parser.mark.filter(|_| !seen) {
            self.first = Some(First {
                mark,
                end: offset + raw.len() as u64 + 1,
                cut: out.len(),
            });
        }
    }
}

/// 往前補讀一輪時最多讀這麼多（那一輪的尾巴；提問那一行另外讀，用時才從提問算起）。
const LOOKBACK: u64 = 4 * 1024 * 1024;

/// 依視窗讀取 Claude Code 逐字稿；只解析以換行結尾的完整行，最後一行若仍在寫入則留待下次。
/// 回退丟掉的分支不顯示（和 CLI 一致）；前端手上的內容裡有剛被丟掉的部分時（回退後的
/// 第一則提問剛寫進來），改回最新視窗並要求重置。
pub fn read(path: &Path, window: Window, limits: &Limits, cwd: Option<&str>) -> io::Result<Page> {
    let abandoned = crate::rewinds::scan(path, &crate::harness::claude::rewinds::line)?;
    let stale = matches!(window, Window::After(from)
        if abandoned.iter().any(|&(start, end)| start < from && from <= end));
    let window = if stale { Window::Tail } else { window };
    let mut parser = Branches::new(cwd, &abandoned);
    let mut page = read_with(path, window, limits, &mut parser)?;
    page.reset |= stale;
    if let Some(first) = parser.first {
        let after = matches!(window, Window::After(_)) && !page.reset;
        settle(path, &mut page, first, after, limits, cwd, &abandoned)?;
    }
    page.rounds_before = Some(crate::rewinds::rounds_before(path, page.start, &abandoned));
    Ok(page)
}

/// 從檔案中間開始讀時，第一個分界之前的那一輪只讀到後半段：
/// - 分界是新的提問：上一輪已答完卻沒寫結束（SDK 跑的對話、停下來等子代理時又問），要在提問前面補一個
///   結束，需要知道那一輪是否已開始、是否已答完。照游標往後讀、往前分頁、整段讀都在含有這則提問的那一次補上，
///   三種讀法得到同樣的結束（往前分頁的那一頁不必另外看下一行）。
/// - 分界是一輪結束、又是接著頁面手上的內容往後讀：收尾列的花費、速度與用時要算整輪。初始視窗、往前分頁
///   照舊只算視窗裡的，不為每次打開多讀。
///
/// 這兩種情況往前補讀那一輪（見 `round_at`），照補讀之後的狀態重新解析視窗開頭到分界那一行，接上原本
/// 分界之後的事件：分界之後，這一輪的狀態兩邊一樣。上一輪已經結束時不必重新解析。
fn settle(
    path: &Path,
    page: &mut Page,
    first: First,
    after: bool,
    limits: &Limits,
    cwd: Option<&str>,
    abandoned: &[(u64, u64)],
) -> io::Result<()> {
    if page.start == 0 || (first.mark == Mark::End && !after) {
        return Ok(());
    }
    let mut file = File::open(path)?;
    let mut state = round_at(&mut file, path, page.start, limits.line, cwd, abandoned)?;
    if first.mark == Mark::Start && !state.parser.round.open {
        return Ok(());
    }
    let mut events = Vec::new();
    let mut offsets = Vec::new();
    crate::transcript::parse_range_located(
        &mut file,
        page.start,
        first.end,
        limits.line,
        &mut state,
        &mut events,
        &mut offsets,
    )?;
    let rest = page.events.split_off(first.cut);
    page.events = events;
    page.events.extend(rest);
    if page.offsets.len() >= first.cut {
        let rest_offsets = page.offsets.split_off(first.cut);
        page.offsets = offsets;
        page.offsets.extend(rest_offsets);
    }
    Ok(())
}

/// 讀到 `start` 為止這一輪的狀態。先往回找上一輪寫下的結束（多半就在 `start` 前面幾行，只讀它之後的）；
/// 沒有（沒寫結束、停下來等子代理）才從這一輪的提問讀起，最多讀尾巴的 `LOOKBACK`。
fn round_at<'a>(
    file: &mut File,
    path: &Path,
    start: u64,
    limit: usize,
    cwd: Option<&str>,
    abandoned: &'a [(u64, u64)],
) -> io::Result<Branches<'a>> {
    let round = crate::rewinds::last_round_start(path, start, abandoned).unwrap_or(0);
    let low = if start - round <= LOOKBACK {
        round
    } else {
        window_start(file, start - LOOKBACK, start)?
    };
    if let Some(end) = last_line_with(file, low, start, b"\"turn_duration\"")? {
        let mut state = Branches::new(cwd, abandoned);
        prime_range(file, end, start, limit, &mut state)?;
        // 那一行是一輪結束（或之後又開始新的一輪）：狀態從那裡算起就完整。停下來等子代理的不算。
        if state.first.is_some() {
            return Ok(state);
        }
    }
    let mut state = Branches::new(cwd, abandoned);
    if round < low {
        // 這一輪太長、只讀尾巴：提問那一行另外讀，這一輪才算已開始、用時從提問算起。
        if let Some(newline) = next_newline(file, round, low)? {
            prime_range(file, round, newline + 1, limit, &mut state)?;
        }
    }
    prime_range(file, low, start, limit, &mut state)?;
    Ok(state)
}

/// 還原 Claude Code 2.1.321／2.1.347 起對貼上文字加上的 `<pasted_content id="XXXX">\n…\n</pasted_content id="XXXX">` 包裝，
/// 並回傳是否剝除了至少一段成對包裝（供呼叫端避免把貼上的命令／通知字樣誤判成系統事件）。
///
/// 規則以真實 2.1.347 隔離錄製核實：
/// - CLI 固定將每段貼上內容獨立成行包在 4 位小寫十六進位 ID 的起訖標籤內，同一會話的各段共用相同 ID；
///   不在字串開頭的段落前方必為 `\n\n`（單換行引用的樣本不誤剝）；
/// - 預先單次線性掃描全部行首結尾標籤位置，每個開頭只檢查第一個緊接於換行後的同 ID 結尾候選（同行後接字則判為不成對，
///   絕不跨段往後配對），整體時間複雜度為線性；
/// - 僅刪除包裝標籤與其換行，保留原本的分隔換行，僅去除純貼上時 CLI 補在最前方的空行與結尾標籤於字串尾補上的單一換行；
/// - 實錄確認 CLI 對打字段（含無貼上的純打字）與貼上段均套用標籤反斜線跳脫，故對整則文字還原跳脫；因 CLI 對原文
///   `<pasted_content>` 與 `<\pasted_content>` 寫出相同的 `<\pasted_content>`（無法自紀錄區分），這裡取還原為
///   `<pasted_content>`，並於 `teams::attempts::digest` 同步正規化以確保派工確認不受影響；
/// - 回傳的第二欄 `starts_with_block` 僅在去除前導空白後第一個成對段落就位於開頭時為 `true`：呼叫端據此決定是否
///   跳過斜線命令、本機命令與背景任務通知判斷，避免命令參數或通知內文含貼上樣本時被誤判為使用者提問。
pub(crate) fn unwrap_pasted_content_checked(raw: &str) -> (std::borrow::Cow<'_, str>, bool) {
    use std::borrow::Cow;
    const OPEN_PREFIX: &str = "<pasted_content id=\"";
    const CLOSE_PREFIX: &str = "</pasted_content id=\"";
    if !raw.contains(OPEN_PREFIX) || !raw.contains(CLOSE_PREFIX) {
        return (crate::transcript::unescape_pasted_content_tag(raw), false);
    }
    let bytes = raw.as_bytes();
    let is_hex4 = |slice: &[u8]| {
        slice.len() == 4 && slice.iter().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    };

    // 單次線性掃描收集全部位於行首（緊接在 \n 之後）的結尾標籤位置，依 4 碼 ID 分組。
    let mut closes: HashMap<&str, Vec<usize>> = HashMap::new();
    let mut scan = 0usize;
    while let Some(rel) = raw[scan..].find(CLOSE_PREFIX) {
        let pos = scan + rel;
        let id_start = pos + CLOSE_PREFIX.len();
        let id_end = id_start + 4;
        if id_end + 2 > raw.len() {
            break;
        }
        if pos > 0
            && bytes[pos - 1] == b'\n'
            && is_hex4(&bytes[id_start..id_end])
            && raw[id_end..].starts_with("\">")
        {
            closes.entry(&raw[id_start..id_end]).or_default().push(pos);
        }
        scan = id_start;
    }
    if closes.is_empty() {
        return (crate::transcript::unescape_pasted_content_tag(raw), false);
    }

    let mut out = String::new();
    let mut has_block = false;
    let mut starts_with_block = false;
    let mut cursor = 0usize;
    let mut search = 0usize;

    while let Some(rel) = raw[search..].find(OPEN_PREFIX) {
        let open_pos = search + rel;
        // 實錄中每段貼上均獨立於空行之後（\n\n）；不在開頭時要求前方為雙換行（保留 CRLF 分支僅防舊紀錄或非 CLI 寫入）。
        let valid_open_boundary = open_pos == 0
            || (open_pos >= 2 && &bytes[open_pos - 2..open_pos] == b"\n\n")
            || (open_pos >= 4 && &bytes[open_pos - 4..open_pos] == b"\r\n\r\n");
        if !valid_open_boundary {
            search = open_pos + OPEN_PREFIX.len();
            continue;
        }
        let id_start = open_pos + OPEN_PREFIX.len();
        let id_end = id_start + 4;
        if id_end + 3 > raw.len() {
            break;
        }
        if !is_hex4(&bytes[id_start..id_end]) {
            search = id_start;
            continue;
        }
        // 實錄中 CLI 已將貼上內容的 CRLF 轉為 \n，以下 CRLF 分支僅防舊紀錄或非 CLI 寫入。
        let open_nl = if raw[id_end..].starts_with("\">\r\n") {
            4
        } else if raw[id_end..].starts_with("\">\n") {
            3
        } else {
            search = id_start;
            continue;
        };
        let id = &raw[id_start..id_end];
        let body_start = id_end + open_nl;

        // 只看第一個位於 body_start 之前一行換行之後的結尾候選；若該候選後方同行仍有字，視為不成對不往後跨段。
        let Some(positions) = closes.get(id) else {
            search = id_start;
            continue;
        };
        let idx = positions.partition_point(|&pos| pos < body_start - 1);
        let Some(&close_tag_pos) = positions.get(idx) else {
            search = id_start;
            continue;
        };
        let close_tag_end = close_tag_pos + CLOSE_PREFIX.len() + 4 + 2;
        let at_line_end = close_tag_end == raw.len()
            || bytes[close_tag_end] == b'\n'
            || (close_tag_end + 1 < raw.len()
                && bytes[close_tag_end] == b'\r'
                && bytes[close_tag_end + 1] == b'\n');
        if !at_line_end {
            search = id_start;
            continue;
        }

        if !has_block {
            out.reserve(raw.len());
            has_block = true;
            // 僅當第一段成功配對的包裝位於修剪前導空白後的起點時，才認定整則由使用者貼上起頭。
            starts_with_block = raw[..open_pos].trim().is_empty();
        }

        // 打字段同樣套用跳脫還原（2.1.347 實錄確認 CLI 對打字段與貼上段均跳脫）；
        // 純貼上時 CLI 會在開頭多加一組空行（\n\n），僅於首段且前方全為空行時剝除。
        let prefix = &raw[cursor..open_pos];
        if !(cursor == 0 && matches!(prefix, "\n\n" | "\r\n\r\n")) {
            out.push_str(crate::transcript::unescape_pasted_content_tag(prefix).as_ref());
        }

        // 剝除結尾標籤前那一個換行（CRLF 分支僅防舊紀錄或非 CLI 寫入），並還原貼上段內文跳脫。
        let body_end = if close_tag_pos >= 2
            && bytes[close_tag_pos - 2] == b'\r'
            && bytes[close_tag_pos - 1] == b'\n'
        {
            close_tag_pos - 2
        } else {
            close_tag_pos.saturating_sub(1)
        };
        if body_start <= body_end {
            let body = &raw[body_start..body_end];
            out.push_str(crate::transcript::unescape_pasted_content_tag(body).as_ref());
        }

        // 結尾標籤之後：
        // - 字串尾只有單一換行（CLI 固定在 </pasted_content id="XXXX"> 後補的 \n）：一併略過；
        // - 緊接著三連換行加下一段開頭（真實 2.1.347 兩段相鄰貼上的 \n + \n\n）：略過結尾標籤自帶的那一個換行，保留雙換行；
        // - 其餘完全照原文保留（CRLF 分支僅防舊紀錄或非 CLI 寫入）。
        let tail = &raw[close_tag_end..];
        let next = if tail == "\n" {
            close_tag_end + 1
        } else if tail == "\r\n" {
            close_tag_end + 2
        } else if tail.starts_with("\n\n\n") && tail[3..].starts_with(OPEN_PREFIX) {
            close_tag_end + 1
        } else if tail.starts_with("\r\n\r\n\r\n") && tail[6..].starts_with(OPEN_PREFIX) {
            close_tag_end + 2
        } else {
            close_tag_end
        };
        cursor = next;
        search = next;
    }

    if !has_block {
        return (crate::transcript::unescape_pasted_content_tag(raw), false);
    }
    if cursor < raw.len() {
        out.push_str(crate::transcript::unescape_pasted_content_tag(&raw[cursor..]).as_ref());
    }
    (Cow::Owned(out), starts_with_block)
}

#[cfg(test)]
pub(crate) fn unwrap_pasted_content(raw: &str) -> std::borrow::Cow<'_, str> {
    unwrap_pasted_content_checked(raw).0
}

/// 使用者文字：辨識斜線指令、本機指令輸出、`!` 命令與背景任務通知，其餘才是真正的提示詞。
/// 僅當去除提醒並修剪後的文字以成對 `<pasted_content>` 開頭時，跳過指令與通知分類並原樣視為提問。
fn user_text(raw: &str, meta: &Meta, texts: &mut Vec<String>, out: &mut Vec<Event>) {
    let cleaned = strip_reminders(raw);
    let (stripped, starts_with_block) = unwrap_pasted_content_checked(&cleaned);
    let text = stripped.trim_start().to_string();
    if text.is_empty() {
        return;
    }
    if starts_with_block {
        texts.push(text);
        return;
    }
    if slash_command(&text, meta, out) {
        return;
    }
    if text.starts_with("<local-command-caveat>") {
        return;
    }
    if text.starts_with("<local-command-stdout>") || text.starts_with("<local-command-stderr>") {
        let output = join_output(
            inner(&text, "local-command-stdout").unwrap_or_default(),
            inner(&text, "local-command-stderr").unwrap_or_default(),
        );
        command_output(&output, meta, out);
        return;
    }
    if text.starts_with("<bash-input>") {
        out.push(Event::Command {
            uuid: meta.uuid.clone(),
            at: meta.at,
            name: "!".into(),
            args: inner(&text, "bash-input")
                .map(str::trim)
                .filter(|command| !command.is_empty())
                .map(|command| keep_head(command, COMMAND_OUTPUT)),
        });
        return;
    }
    if text.starts_with("<bash-stdout>") || text.starts_with("<bash-stderr>") {
        let output = join_output(
            inner(&text, "bash-stdout").unwrap_or_default(),
            inner(&text, "bash-stderr").unwrap_or_default(),
        );
        command_output(&output, meta, out);
        return;
    }
    if text.starts_with("<task-notification>") {
        out.push(Event::Notice {
            at: meta.at,
            text: task_notification(&text),
            tool: notice_tool(&text),
        });
        return;
    }
    // CLI 自己寫入的中斷標記，不是使用者輸入的文字。
    if text.starts_with("[Request interrupted by user") {
        out.push(Event::Notice {
            at: meta.at,
            text: keep_head(&text, NOTICE_TEXT),
            tool: None,
        });
        return;
    }
    texts.push(text);
}

/// `<command-name>/x</command-name><command-message>…<command-args>…` 這組標籤（順序與縮排不拘）
/// 轉成一則斜線指令事件；不是這種格式時回傳 false。
fn slash_command(text: &str, meta: &Meta, out: &mut Vec<Event>) -> bool {
    if !(text.starts_with("<command-") || text.starts_with("<local-command-caveat>")) {
        return false;
    }
    let Some(name) = inner(text, "command-name")
        .map(str::trim)
        .filter(|name| !name.is_empty())
    else {
        return false;
    };
    out.push(Event::Command {
        uuid: meta.uuid.clone(),
        at: meta.at,
        name: keep_head(name, SUMMARY_TEXT),
        args: inner(text, "command-args")
            .map(str::trim)
            .filter(|args| !args.is_empty())
            .map(|args| keep_head(args, COMMAND_OUTPUT)),
    });
    true
}

fn assistant_text(
    text: &str,
    model: Option<String>,
    fast: bool,
    phase: Option<ReplyPhase>,
    meta: &Meta,
    full_replies: bool,
    out: &mut Vec<Event>,
) {
    let text = if full_replies { text } else { text.trim() };
    if !text.trim().is_empty() {
        out.push(Event::Assistant {
            uuid: meta.uuid.clone(),
            at: meta.at,
            cwd: meta.cwd.clone(),
            text: if full_replies {
                text.to_string()
            } else {
                keep_head(text, ASSISTANT_TEXT)
            },
            model,
            fast,
            phase,
        });
    }
}

fn command_output(output: &str, meta: &Meta, out: &mut Vec<Event>) {
    let text = strip_ansi(output);
    let text = text.trim();
    if !text.is_empty() {
        out.push(Event::CommandOutput {
            uuid: meta.uuid.clone(),
            at: meta.at,
            text: keep_head(text, COMMAND_OUTPUT),
            ansi: styled_output(output, COMMAND_OUTPUT),
        });
    }
}

fn system(line: &Value, meta: &Meta, out: &mut Vec<Event>) {
    let at = meta.at;
    match line["subtype"].as_str() {
        Some("turn_duration") => {
            let pending = |key: &str| number(&line[key]).filter(|count| *count > 0);
            let (agents, workflows) = (
                pending("pendingBackgroundAgentCount"),
                pending("pendingWorkflowCount"),
            );
            if agents.is_some() || workflows.is_some() {
                out.push(Event::Pause {
                    at,
                    agents,
                    workflows,
                });
            } else if let Some(ms) = number(&line["durationMs"]) {
                out.push(Event::Turn {
                    at,
                    ms,
                    messages: number(&line["messageCount"]),
                    cost: None,
                    tps: None,
                    tokens: None,
                });
            }
        }
        Some("compact_boundary") => out.push(Event::Compact { at }),
        Some("api_error") => out.push(Event::Error {
            at,
            text: keep_head(strip_ansi(&error_text(&line["error"])).trim(), ERROR_TEXT),
            retry_in_ms: number(&line["retryInMs"]),
            attempt: number(&line["retryAttempt"]),
            max: number(&line["maxRetries"]),
        }),
        Some("away_summary") => {
            let text = strip_ansi(line["content"].as_str().unwrap_or_default());
            // 2.1.300 起每則回顧結尾都附上關掉的方法，網頁另外寫在說明裡。
            let text = text
                .trim()
                .strip_suffix("(disable recaps in /config)")
                .unwrap_or(text.trim())
                .trim();
            if !text.is_empty() {
                out.push(Event::Recap {
                    at,
                    text: keep_head(text, NOTICE_TEXT),
                });
            }
        }
        Some("informational" | "model_refusal_fallback") => {
            let text = strip_ansi(line["content"].as_str().unwrap_or_default());
            let text = text.trim();
            if !text.is_empty() {
                out.push(Event::Notice {
                    at,
                    text: keep_head(text, NOTICE_TEXT),
                    tool: None,
                });
            }
        }
        // 2.1.321 定時任務（/loop、CronCreate）觸發紀錄：content 為終端顯示的簡短通知，
        // 提示詞（prompt）由後續訊息呈現，此處不重複輸出全文。
        Some("scheduled_task_fire") => {
            let content = strip_ansi(line["content"].as_str().unwrap_or_default());
            let text = content.trim();
            let fallback;
            let shown = if !text.is_empty() {
                text
            } else if let Some(cron) = line["cron"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                fallback = format!("定时任务已触发（{cron}）");
                &fallback
            } else {
                "定时任务已触发"
            };
            out.push(Event::Notice {
                at,
                text: keep_head(shown, NOTICE_TEXT),
                tool: None,
            });
        }
        // 模型拒絕回答、也沒有改用其他模型（2.1.310 起）：這一輪沒有回覆，當成錯誤顯示。`content` 是空的，
        // 原因寫在 `apiRefusalExplanation`。
        Some("model_refusal_no_fallback") => {
            let reason = ["apiRefusalExplanation", "content"]
                .iter()
                .filter_map(|key| line[*key].as_str())
                .map(|text| strip_ansi(text).trim().to_string())
                .find(|text| !text.is_empty());
            let text = match reason {
                Some(reason) => format!("模型拒绝回答：{reason}"),
                None => "模型拒绝回答，未切换到其他模型".to_string(),
            };
            out.push(Event::Error {
                at,
                text: keep_head(&text, ERROR_TEXT),
                retry_in_ms: None,
                attempt: None,
                max: None,
            });
        }
        Some("local_command") => {
            let content = line["content"].as_str().unwrap_or_default();
            // 2.1 起斜線指令本身也記成 local_command，內容是 <command-name> 等標籤。
            if slash_command(content.trim_start(), meta, out) {
                return;
            }
            if content.contains("<local-command-std") {
                let output = join_output(
                    inner(content, "local-command-stdout").unwrap_or_default(),
                    inner(content, "local-command-stderr").unwrap_or_default(),
                );
                command_output(&output, meta, out);
            } else {
                command_output(content, meta, out);
            }
        }
        _ => {}
    }
}

/// 使用者在 Claude 忙碌時送出的訊息；背景任務通知也走這條路，改以通知呈現。
fn attachment(line: &Value, meta: &Meta, out: &mut Vec<Event>) {
    let attachment = &line["attachment"];
    if attachment["type"].as_str() != Some("queued_command")
        || line["isMeta"].as_bool() == Some(true)
        || attachment["isMeta"].as_bool() == Some(true)
    {
        return;
    }
    let (raw, pasted) = match &attachment["prompt"] {
        Value::String(text) => (text.clone(), 0),
        Value::Array(blocks) => (
            blocks
                .iter()
                .filter(|block| block["type"] == "text")
                .filter_map(|block| block["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n\n"),
            blocks
                .iter()
                .filter(|block| block["type"] == "image")
                .count() as u32,
        ),
        _ => return,
    };
    let cleaned = strip_reminders(&raw);
    let (unwrapped, starts_with_block) = unwrap_pasted_content_checked(&cleaned);
    let text = unwrapped.into_owned();
    if (text.is_empty() && pasted == 0)
        || (!starts_with_block && slash_command(text.trim_start(), meta, out))
    {
        return;
    }
    if attachment["commandMode"].as_str() == Some("task-notification")
        || (!starts_with_block && text.starts_with("<task-notification>"))
    {
        out.push(Event::Notice {
            at: meta.at,
            text: task_notification(&text),
            tool: notice_tool(&text),
        });
    } else {
        // 從 Tap-Code 上傳、用 @路徑引用的圖：跟你的訊息一樣顯示成縮圖（images.rs 從 attachment.prompt 讀），
        // 路徑不留在文字裡。以前插入的訊息只剩一串 @路徑。
        let uploads = crate::uploads::image_paths(&text).len() as u32;
        let text = if uploads > 0 {
            crate::uploads::strip_images(&text).trim().to_string()
        } else {
            text
        };
        let images = pasted + uploads;
        out.push(Event::Queued {
            uuid: meta.uuid.clone(),
            at: meta.at,
            text: keep_head(&text, PROMPT_TEXT),
            images: (images > 0).then_some(images),
            origin: None,
        });
    }
}

fn error_text(error: &Value) -> String {
    match error {
        Value::String(text) => text.clone(),
        Value::Object(_) => [
            &error["message"],
            &error["error"]["message"],
            &error["error"]["error"]["message"],
            &error["formatted"],
        ]
        .into_iter()
        .filter_map(Value::as_str)
        .map(str::trim)
        .find(|text| !text.is_empty())
        .map(String::from)
        .or_else(|| number(&error["status"]).map(|status| format!("HTTP {status}")))
        .unwrap_or_default(),
        _ => String::new(),
    }
}

/// 結束通知對應的工具呼叫（`<tool-use-id>`）：背景命令與子代理的通知都帶，網頁照它找回開它的那一步。
fn notice_tool(text: &str) -> Option<String> {
    inner(text, "tool-use-id")
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .map(str::to_string)
}

/// 背景任務通知只留下人看得懂的部分（摘要、事件、備註、結果）。
fn task_notification(text: &str) -> String {
    let parts = ["summary", "event", "note", "result"]
        .into_iter()
        .filter_map(|tag| inner(text, tag))
        .map(str::trim)
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>();
    let text = if parts.is_empty() {
        strip_tags(text)
    } else {
        parts.join("\n")
    };
    keep_head(&strip_ansi(&text), NOTICE_TEXT)
}

/// 這一步在做什麼，CLI 自己寫的一句話（Claude Code 的 Bash 帶 `description`；終端裡寫它，不寫命令）。
/// 子代理的說明已經是摘要了，不重複。
fn description_of(name: &str, input: &Value) -> Option<String> {
    if name != "Bash" {
        return None;
    }
    let text = input["description"].as_str()?.trim();
    (!text.is_empty()).then(|| keep_head(&first_line(text), STEP_CHARS))
}

/// 工具摘要只放關鍵參數本身（路徑、命令、樣式），文字描述交給前端。
fn describe(name: &str, input: &Value, cwd: Option<&str>) -> (String, Option<String>) {
    let field = |key: &str| input[key].as_str().unwrap_or_default();
    let detail = |text: &str, max: usize| {
        let text = text.trim();
        (!text.is_empty()).then(|| keep_head(text, max))
    };
    let (summary, detail) = match name {
        "Read" | "Edit" | "Write" | "MultiEdit" => (relative(field("file_path"), cwd), None),
        "NotebookEdit" | "NotebookRead" => {
            let path = Some(field("notebook_path"))
                .filter(|path| !path.is_empty())
                .unwrap_or_else(|| field("file_path"));
            (relative(path, cwd), None)
        }
        "Bash" => (
            first_line(field("command")),
            detail(field("command"), BASH_DETAIL),
        ),
        "Grep" | "Glob" => {
            let path = field("path");
            let summary = if path.is_empty() {
                field("pattern").to_string()
            } else {
                format!("{} · {}", field("pattern"), relative(path, cwd))
            };
            (summary, None)
        }
        "WebFetch" => (field("url").into(), None),
        "WebSearch" => (field("query").into(), None),
        "Agent" | "Task" => (
            field("description").into(),
            detail(field("prompt"), AGENT_DETAIL),
        ),
        "Skill" => (
            ["skill", "name", "command"]
                .into_iter()
                .map(field)
                .find(|value| !value.is_empty())
                .unwrap_or_default()
                .into(),
            None,
        ),
        "ExitPlanMode" => (String::new(), detail(field("plan"), PLAN_DETAIL)),
        _ => match name.strip_prefix("mcp__") {
            Some(rest) => (
                match rest.split_once("__") {
                    Some((server, tool)) => format!("{server} · {tool}"),
                    None => rest.into(),
                },
                None,
            ),
            None => (first_short_string(input), None),
        },
    };
    (keep_head(summary.trim(), SUMMARY_TEXT), detail)
}

/// 看不到對應的工具呼叫時，依結果結構推斷工具種類。
fn infer_tool(data: &Value) -> Option<&'static str> {
    let object = data.as_object()?;
    let has = |key: &str| object.contains_key(key);
    if has("stdout") && has("stderr") {
        return Some("Bash");
    }
    if has("structuredPatch") {
        return Some(if has("content") && data["type"].is_string() {
            "Write"
        } else {
            "Edit"
        });
    }
    if has("file") && has("type") {
        return Some("Read");
    }
    if has("newTodos") || has("oldTodos") {
        return Some("TodoWrite");
    }
    if has("taskId") && has("updatedFields") {
        return Some("TaskUpdate");
    }
    if data["tasks"].is_array() {
        return Some("TaskList");
    }
    let task = &data["task"];
    if task.is_object()
        && task.get("id").is_some()
        && task.get("subject").is_some()
        && task.get("status").is_none()
        && task.get("description").is_none()
    {
        return Some("TaskCreate");
    }
    None
}

/// 檔案變更的差異；最多保留 300 行，增刪行數則以完整差異計算。
fn structured_patch(data: &Value) -> Option<Patch> {
    let hunks = data["structuredPatch"].as_array();
    if data["type"].as_str() == Some("create") && hunks.is_none_or(|hunks| hunks.is_empty()) {
        return data["content"].as_str().map(created);
    }
    let mut patch = Patch {
        hunks: Vec::new(),
        added: 0,
        removed: 0,
        truncated: false,
    };
    let mut budget = DIFF_LINES;
    for hunk in hunks? {
        let lines = hunk["lines"]
            .as_array()
            .map(|lines| lines.iter().filter_map(Value::as_str).collect::<Vec<_>>())
            .unwrap_or_default();
        patch.added += lines.iter().filter(|line| line.starts_with('+')).count() as u64;
        patch.removed += lines.iter().filter(|line| line.starts_with('-')).count() as u64;
        if lines.len() > budget {
            patch.truncated = true;
        }
        let kept = lines.len().min(budget);
        budget -= kept;
        if kept == 0 && !lines.is_empty() {
            continue;
        }
        patch.hunks.push(Hunk {
            old_start: number(&hunk["oldStart"]).unwrap_or(0),
            old_lines: number(&hunk["oldLines"]).unwrap_or(0),
            new_start: number(&hunk["newStart"]).unwrap_or(0),
            new_lines: number(&hunk["newLines"]).unwrap_or(0),
            lines: lines[..kept]
                .iter()
                .map(|line| keep_head(line, DIFF_LINE_CHARS))
                .collect(),
        });
    }
    Some(patch)
}

fn content_text(content: &Value) -> String {
    let raw = match content {
        Value::String(text) => strip_reminders(text),
        Value::Array(parts) => strip_reminders(
            &parts
                .iter()
                .filter(|part| part["type"] == "text")
                .filter_map(|part| part["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        _ => String::new(),
    };
    strip_ansi(&raw).trim().to_string()
}

/// 內嵌（base64）圖片的張數；只有這些能從紀錄裡取出來顯示。
pub(crate) fn embedded_images(content: &Value) -> u32 {
    content.as_array().map_or(0, |parts| {
        parts
            .iter()
            .filter(|part| part["type"] == "image" && part["source"]["type"] == "base64")
            .count() as u32
    })
}

fn has_image(content: &Value) -> bool {
    content
        .as_array()
        .is_some_and(|parts| parts.iter().any(|part| part["type"] == "image"))
}

fn id_text(value: &Value) -> Option<String> {
    match value {
        Value::String(text) if !text.trim().is_empty() => Some(text.trim().into()),
        Value::Number(number) => Some(number.to_string()),
        _ => None,
    }
}

fn inner<'a>(text: &'a str, tag: &str) -> Option<&'a str> {
    let open = format!("<{tag}>");
    let start = text.find(&open)? + open.len();
    let rest = &text[start..];
    Some(
        rest.find(&format!("</{tag}>"))
            .map_or(rest, |end| &rest[..end]),
    )
}

/// 去除形如 `<tag>`、`</tag>` 的標記，保留其中文字並略去空行。
fn strip_tags(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(index) = rest.find('<') {
        out.push_str(&rest[..index]);
        let after = &rest[index + 1..];
        let name = after.strip_prefix('/').unwrap_or(after);
        let tag = name.find('>').filter(|&end| {
            end > 0
                && name[..end].chars().all(|character| {
                    character.is_ascii_alphanumeric() || matches!(character, '-' | '_')
                })
        });
        match tag {
            Some(end) => rest = &name[end + 1..],
            None => {
                out.push('<');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

/// 背景命令的命令只留這麼多字。
const BACKGROUND_CHARS: usize = 160;

/// 對話紀錄裡開了、還沒結束的背景命令（從早到晚）：開始的那一步（Bash 帶 `run_in_background`、結果
/// 裡有 `backgroundTaskId`），扣掉收到結束通知的（`<task-notification>` 帶這個任務的結束狀態）與
/// 被 KillShell 之類結束的。只讀最後 1 MB；更早開的看不到。CLI 重新啟動後，舊的程序開的背景命令
/// 沒有結束通知，要再照程序看還在不在（見 `Manager::observe_step`）。
pub fn backgrounds(path: &Path) -> Vec<Background> {
    const TAIL: u64 = 1024 * 1024;
    let Some((start, bytes)) = read_tail_bytes(path, TAIL) else {
        return Vec::new();
    };
    let mut lines = bytes.split(|byte| *byte == b'\n');
    // 從檔案中間讀起時，第一行可能只有後半段。
    if start > 0 {
        lines.next();
    }
    // 開始的那一步（工具呼叫 ID → 命令）、它對到的背景任務 ID，與結束了的任務。
    let mut started: Vec<(String, Background)> = Vec::new();
    let mut tasks: HashMap<String, String> = HashMap::new();
    let mut ended: Vec<String> = Vec::new();
    for raw in lines {
        // 結束通知可能在佇列操作、附件或使用者訊息裡：先用位元組預篩，命中時才轉字串找任務 ID 與狀態。
        if memchr::memmem::find(raw, b"task-notification").is_some() {
            let text = String::from_utf8_lossy(raw);
            for (task, status) in notifications(&text) {
                if !matches!(status.as_str(), "running" | "started" | "pending") {
                    ended.push(task);
                }
            }
        }
        let may_start = memchr::memmem::find(raw, b"run_in_background").is_some();
        let may_kill = memchr::memmem::find(raw, b"KillShell").is_some()
            || memchr::memmem::find(raw, b"KillBash").is_some()
            || memchr::memmem::find(raw, b"TaskStop").is_some();
        let may_result = !started.is_empty()
            && memchr::memmem::find(raw, b"tool_result").is_some()
            && started.iter().any(|(id, _)| {
                !id.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
                    || memchr::memmem::find(raw, id.as_bytes()).is_some()
            });
        if !(may_start || may_kill || may_result) {
            continue;
        }
        let Ok(line) = serde_json::from_slice::<Value>(raw) else {
            continue;
        };
        if line["isSidechain"].as_bool() == Some(true) {
            continue;
        }
        // 只看對話本身的訊息：Claude Code 另外寫的訊息副本（2.1.310 的 `api-request-blob`，沒有時間）
        // 不算，不然同一個背景命令算兩次、副本那一條從 1970 年算起（「498081h」）。
        if !matches!(line["type"].as_str(), Some("user" | "assistant")) {
            continue;
        }
        let Some(blocks) = line["message"]["content"].as_array() else {
            continue;
        };
        for block in blocks {
            match block["type"].as_str() {
                Some("tool_use") => {
                    let input = &block["input"];
                    let name = block["name"].as_str().unwrap_or_default();
                    let id = block["id"].as_str().unwrap_or_default();
                    // 同一個工具呼叫只算一次。
                    let known = started.iter().any(|(call, _)| call == id);
                    if name == "Bash"
                        && input["run_in_background"].as_bool() == Some(true)
                        && !known
                    {
                        let command = input["command"]
                            .as_str()
                            .and_then(|command| {
                                command.lines().find(|line| !line.trim().is_empty())
                            })
                            .unwrap_or_default()
                            .trim();
                        if id.is_empty() || command.is_empty() {
                            continue;
                        }
                        let description = input["description"]
                            .as_str()
                            .map(str::trim)
                            .filter(|text| !text.is_empty())
                            .map(|text| keep_head(text, BACKGROUND_CHARS));
                        started.push((
                            id.to_string(),
                            Background {
                                command: keep_head(command, BACKGROUND_CHARS),
                                description,
                                started_at: line["timestamp"]
                                    .as_str()
                                    .and_then(parse_timestamp)
                                    .unwrap_or(0),
                                output: None,
                            },
                        ));
                    }
                    // 被結束的背景命令（KillShell、舊版的 KillBash、TaskStop）。
                    if matches!(name, "KillShell" | "KillBash" | "TaskStop") {
                        for key in ["shell_id", "task_id", "bash_id"] {
                            if let Some(id) = input[key].as_str() {
                                ended.push(id.to_string());
                            }
                        }
                    }
                }
                Some("tool_result") => {
                    let Some(call) = block["tool_use_id"].as_str() else {
                        continue;
                    };
                    let Some(index) = started.iter().position(|(id, _)| id == call) else {
                        continue;
                    };
                    let task = line["toolUseResult"]["backgroundTaskId"]
                        .as_str()
                        .map(String::from)
                        .or_else(|| background_id(&block["content"]));
                    match task {
                        Some(task) => {
                            tasks.insert(call.to_string(), task);
                            started[index].1.output = output_file(&block["content"]);
                        }
                        // 沒有開成背景命令（被拒絕、出錯）：不算。
                        None => {
                            started.remove(index);
                        }
                    }
                }
                _ => {}
            }
        }
    }
    started
        .into_iter()
        .filter_map(|(call, background)| {
            let task = tasks.get(&call)?;
            (!ended.contains(task)).then_some(background)
        })
        .collect()
}

/// 一段文字裡的背景任務通知：每個任務的 ID 與狀態（JSON 裡換行寫成 `\n` 也照樣找得到）。
pub(super) fn notifications(text: &str) -> Vec<(String, String)> {
    text.split("<task-notification>")
        .skip(1)
        .filter_map(|part| {
            let part = part.split("</task-notification>").next().unwrap_or(part);
            let task = inner(part, "task-id")?.trim().to_string();
            let status = inner(part, "status")?.trim().to_ascii_lowercase();
            (!task.is_empty()).then_some((task, status))
        })
        .collect()
}

/// 工具結果的文字。
pub(super) fn result_text(content: &Value) -> Option<String> {
    match content {
        Value::String(text) => Some(text.clone()),
        Value::Array(blocks) => Some(
            blocks
                .iter()
                .filter_map(|block| block["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        _ => None,
    }
}

/// 結果文字裡「Label: 值」的值（到空白為止，去掉句尾的句點）。
fn labelled(content: &Value, label: &str) -> Option<String> {
    let text = result_text(content)?;
    let rest = &text[text.find(label)? + label.len()..];
    let value = rest.split_whitespace().next()?.trim_end_matches('.');
    (!value.is_empty()).then(|| value.to_string())
}

/// 背景命令的任務 ID（舊版的結果沒有 `backgroundTaskId` 時從文字找）。
fn background_id(content: &Value) -> Option<String> {
    labelled(content, "running in background with ID: ")
}

/// 背景命令的結果裡寫的輸出檔（「Output is being written to: <路徑>.」）。
fn output_file(content: &Value) -> Option<PathBuf> {
    let text = result_text(content)?;
    let (_, rest) = text.split_once("written to: ")?;
    // Windows 的使用者目錄可能包含空白，改以 CLI 的完成通知分隔檔案路徑。
    let line = rest.lines().next()?;
    let path = line
        .split_once(". You will be notified when it completes.")
        .map_or(line, |(path, _)| path)
        .trim()
        .trim_end_matches('.')
        .trim_matches(['"', '\'']);
    if crate::winpath::is_absolute(path) {
        return Some(PathBuf::from(path));
    }
    let path = labelled(content, "written to: ")?;
    path.starts_with('/').then(|| PathBuf::from(path))
}

/// 讀取逐字稿檔尾最多 `limit` 位元組，回傳起始位移與內容；`start > 0` 時首行可能從中間截斷。
pub(super) fn read_tail_bytes(path: &Path, limit: u64) -> Option<(u64, Vec<u8>)> {
    let mut file = File::open(path).ok()?;
    let start = file.metadata().ok()?.len().saturating_sub(limit);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    file.take(limit).read_to_end(&mut bytes).ok()?;
    Some((start, bytes))
}

/// CLI 是不是停下來等子代理：紀錄裡最後一個 turn_duration 帶著 pendingBackgroundAgentCount 或
/// pendingWorkflowCount，而且之後沒有新的提問或回覆（子代理回報時 CLI 會接著寫）。從檔尾往前看，
/// 碰到提問、回覆或一輪的結束就停；只讀最後 1 MB。
pub fn paused(path: &Path) -> Option<Paused> {
    const TAIL: u64 = 1024 * 1024;
    let (start, bytes) = read_tail_bytes(path, TAIL)?;
    let mut lines = bytes.split(|byte| *byte == b'\n');
    // 從檔案中間讀起時，第一行可能只有後半段。
    if start > 0 {
        lines.next();
    }
    for raw in lines.rev() {
        let Ok(line) = serde_json::from_slice::<Value>(raw) else {
            continue;
        };
        if line["isSidechain"].as_bool() == Some(true) {
            continue;
        }
        match line["type"].as_str() {
            Some("user" | "assistant") => return None,
            Some("system") if line["subtype"] == "turn_duration" => {
                let count = |key: &str| number(&line[key]).unwrap_or(0);
                let paused = Paused {
                    agents: count("pendingBackgroundAgentCount"),
                    workflows: count("pendingWorkflowCount"),
                };
                return (paused.agents + paused.workflows > 0).then_some(paused);
            }
            _ => {}
        }
    }
    None
}

/// 紀錄裡 CLI 最近待過的工作目錄（不重複，最近的在前，最多 16 個；只看最後 16 MB）。只取每行
/// `"cwd":"…"` 那一段，不解析整行（工具結果的行可能很大）。
pub fn cwds(path: &Path) -> Vec<PathBuf> {
    const KEY: &[u8] = b"\"cwd\":\"";
    let Some(reader) = tail_reader(path) else {
        return Vec::new();
    };
    let mut found: Vec<PathBuf> = Vec::new();
    for line in reader.split(b'\n').map_while(Result::ok) {
        let Some(start) = line.windows(KEY.len()).position(|window| window == KEY) else {
            continue;
        };
        // 從開頭的引號讀到下一個沒有跳脫的引號，交給 JSON 解析字串。
        let open = start + KEY.len() - 1;
        let mut end = open + 1;
        while end < line.len() && (line[end] != b'"' || line[end - 1] == b'\\') {
            end += 1;
        }
        let Ok(cwd) = serde_json::from_slice::<String>(&line[open..=end.min(line.len() - 1)])
        else {
            continue;
        };
        if cwd.is_empty() {
            continue;
        }
        let cwd = PathBuf::from(cwd);
        found.retain(|seen| *seen != cwd);
        found.push(cwd);
    }
    found.into_iter().rev().take(16).collect()
}

/// 紀錄裡 `uuid` 那一行寫下時 CLI 的工作目錄（每一行都帶 `cwd`）。現在的事件已經帶著工作目錄，
/// 這是給舊事件的退路：只看最後 16 MB；先比對字串，符合的才解析 JSON。
pub fn cwd_of(path: &Path, uuid: &str) -> Option<PathBuf> {
    if uuid.is_empty() {
        return None;
    }
    let needle = format!("\"uuid\":\"{uuid}\"");
    let reader = tail_reader(path)?;
    reader
        .split(b'\n')
        .map_while(Result::ok)
        .filter(|line| {
            line.windows(needle.len())
                .any(|window| window == needle.as_bytes())
        })
        .filter_map(|line| serde_json::from_slice::<Value>(&line).ok())
        .find(|value| value["uuid"].as_str() == Some(uuid))
        .and_then(|value| {
            value["cwd"]
                .as_str()
                .filter(|cwd| !cwd.is_empty())
                .map(PathBuf::from)
        })
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ClaudeTurnRole {
    Prompt,
    Working,
    Settle,
    Neutral,
}

struct ClaudeSuffixNode {
    in_tree: bool,
    uuid: Option<String>,
    parent: Option<String>,
    role: ClaudeTurnRole,
}

fn looks_like_claude_compact_summary(bytes: &[u8]) -> bool {
    if memchr::memmem::find(bytes, br#""isCompactSummary""#).is_none() {
        return false;
    }
    if memchr::memmem::find(bytes, br#""isCompactSummary":false"#).is_some()
        || memchr::memmem::find(bytes, br#""isCompactSummary": false"#).is_some()
        || memchr::memmem::find(bytes, br#""isSidechain":true"#).is_some()
        || memchr::memmem::find(bytes, br#""isSidechain": true"#).is_some()
    {
        return false;
    }
    true
}

fn looks_like_claude_compact_marker(bytes: &[u8]) -> bool {
    looks_like_claude_compact_summary(bytes)
        || memchr::memmem::find(bytes, br#""compact_boundary""#).is_some()
}

const CLAUDE_SUMMARY_PREAMBLE: &str =
    "This session is being continued from a previous conversation that ran out of context.";
const CLAUDE_SUMMARY_SECOND_SENTENCE: &str =
    "The summary below covers the earlier portion of the conversation.";
const CLAUDE_TAIL_PRESERVED_LONG: &str = "The messages after this summary are the most recent messages from before compaction, kept verbatim. The summary was written without seeing them, so something it says has not happened yet may already have happened in them.";
const CLAUDE_TAIL_PRESERVED_SHORT: &str =
    "The messages after this summary are the most recent messages from before compaction, kept verbatim.";
const CLAUDE_TAIL_CONTINUE_LONG: &str = "Continue the conversation from where it left off without asking the user any further questions. Resume directly — do not acknowledge the summary, do not recap what was happening, do not preface with \"I'll continue\" or similar. Pick up the last task as if the break never happened.";
const CLAUDE_TAIL_CONTINUE_SHORT: &str =
    "Continue the conversation from where it left off without asking the user any further questions.";
const CLAUDE_TAIL_CONTINUE_PLEASE: &str =
    "Please continue the conversation from where we left off without asking the user any further questions.";

/// 完全比對並剝除 Claude Code 壓縮摘要前後的 CLI 固定樣板（開場白、工具列表、紀錄路徑提示與自動續接指示）。
/// 格式不符時保留原文（後續由 `available_summary` 保底遮蔽紀錄路徑與原生對話 UUID）。
fn strip_claude_boilerplate(raw: &str) -> String {
    let mut text = raw.trim();

    if let Some(after_preamble) = text.strip_prefix(CLAUDE_SUMMARY_PREAMBLE) {
        let mut window_end = text.len().min(8192);
        while window_end > 0 && !text.is_char_boundary(window_end) {
            window_end -= 1;
        }
        let search_window = &text[..window_end];
        if let Some(idx) = search_window.find("\nSummary:") {
            let after_header = &text[idx + "\nSummary:".len()..];
            if after_header.is_empty()
                || after_header.starts_with('\n')
                || after_header.starts_with('\r')
                || after_header.starts_with(' ')
            {
                text = after_header.trim_start();
            }
        } else {
            let mut rest = after_preamble.trim_start();
            if let Some(r2) = rest.strip_prefix(CLAUDE_SUMMARY_SECOND_SENTENCE) {
                rest = r2.trim_start();
            }
            if let Some(r3) = rest.strip_prefix("<tools-used-before-summary>") {
                if let Some((_, after_tools)) = r3.split_once("</tools-used-before-summary>") {
                    rest = after_tools.trim_start();
                }
            }
            if let Some(r4) = rest.strip_prefix("Summary:") {
                rest = r4.trim_start();
            }
            text = rest;
        }
    }

    // 從尾端逐段完全比對剝除 CLI 附加的續接與逐字稿路徑段落，不誤切摘要中間可能引用的文字。
    loop {
        let trimmed = text.trim_end();
        if let Some(head) = trimmed
            .strip_suffix(CLAUDE_TAIL_PRESERVED_LONG)
            .or_else(|| trimmed.strip_suffix(CLAUDE_TAIL_PRESERVED_SHORT))
            .or_else(|| trimmed.strip_suffix(CLAUDE_TAIL_CONTINUE_LONG))
            .or_else(|| trimmed.strip_suffix(CLAUDE_TAIL_CONTINUE_SHORT))
            .or_else(|| trimmed.strip_suffix(CLAUDE_TAIL_CONTINUE_PLEASE))
        {
            text = head.trim_end();
            continue;
        }
        let (before_last, last_line) = match trimmed.rsplit_once('\n') {
            Some((b, l)) => (b, l.trim()),
            None => ("", trimmed),
        };
        let is_transcript_footer = (last_line
            .starts_with("If you need specific details from before compaction")
            && last_line.contains("read the full transcript at:"))
            || last_line.starts_with("To read the full transcript, see:");
        if is_transcript_footer {
            text = before_last.trim_end();
            continue;
        }
        text = trimmed;
        break;
    }

    text.trim().to_string()
}

fn extract_claude_compact_text(line: &Value) -> Option<String> {
    let raw = match &line["message"]["content"] {
        Value::String(text) => {
            let trimmed = text.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())?
        }
        Value::Array(blocks) => {
            let parts: Vec<&str> = blocks
                .iter()
                .filter(|b| b["type"].as_str() == Some("text"))
                .filter_map(|b| b["text"].as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .collect();
            (!parts.is_empty()).then(|| parts.join("\n\n"))?
        }
        _ => return None,
    };
    let cleaned = strip_claude_boilerplate(&raw);
    (!cleaned.is_empty()).then_some(cleaned)
}

fn is_claude_user_interrupt(content: &Value) -> bool {
    let check_str = |raw: &str| {
        crate::transcript::strip_reminders(raw)
            .trim_start()
            .starts_with("[Request interrupted by user")
    };
    match content {
        Value::String(text) => check_str(text),
        Value::Array(blocks) => blocks
            .iter()
            .filter(|b| b["type"].as_str() == Some("text"))
            .filter_map(|b| b["text"].as_str())
            .any(check_str),
        _ => false,
    }
}

fn classify_claude_suffix_line(line: &Value) -> Option<ClaudeSuffixNode> {
    if line["isSidechain"].as_bool() == Some(true) {
        return None;
    }
    let kind = line["type"].as_str().unwrap_or_default();
    let uuid = line["uuid"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(String::from);
    let parent = line["parentUuid"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(String::from);
    // 所有帶非空 uuid 或 parentUuid 的行（含 attachment、system、progress 等）皆參與 parentUuid 樹鏈。
    let in_tree = uuid.is_some() || parent.is_some();

    let role = match kind {
        "user" => {
            let content = &line["message"]["content"];
            let has_tool_result = content.as_array().is_some_and(|blocks| {
                blocks
                    .iter()
                    .any(|b| b["type"].as_str() == Some("tool_result"))
            }) || !line["toolUseResult"].is_null();
            if has_tool_result {
                ClaudeTurnRole::Working
            } else if ["isMeta", "isCompactSummary", "isVisibleInTranscriptOnly"]
                .iter()
                .any(|key| line[*key].as_bool() == Some(true))
            {
                ClaudeTurnRole::Neutral
            } else {
                let real = match content {
                    Value::String(text) => !text.is_empty(),
                    Value::Array(blocks) => {
                        blocks.iter().all(|b| b["type"] != "tool_result")
                            && blocks
                                .iter()
                                .any(|b| matches!(b["type"].as_str(), Some("text" | "image")))
                    }
                    _ => false,
                };
                if !real {
                    ClaudeTurnRole::Neutral
                } else {
                    match super::rewinds::shown(content) {
                        super::rewinds::Shown::Prompt => ClaudeTurnRole::Prompt,
                        super::rewinds::Shown::Command => ClaudeTurnRole::Settle,
                        // 使用者中斷標記（`[Request interrupted by user…]`）結束本輪工作狀態，
                        // 否則其後緊接的新提問會因 `working` 未清除而被誤當作插話而少算一輪。
                        super::rewinds::Shown::Aside => {
                            if is_claude_user_interrupt(content) {
                                ClaudeTurnRole::Settle
                            } else {
                                ClaudeTurnRole::Neutral
                            }
                        }
                    }
                }
            }
        }
        "assistant" => {
            let is_work = line["message"]["content"].as_array().is_some_and(|blocks| {
                blocks.iter().any(|b| {
                    matches!(
                        b["type"].as_str(),
                        Some("tool_use" | "thinking" | "redacted_thinking")
                    )
                })
            });
            if is_work {
                ClaudeTurnRole::Working
            } else {
                ClaudeTurnRole::Settle
            }
        }
        "system" if line["subtype"].as_str() == Some("local_command") => ClaudeTurnRole::Settle,
        _ => ClaudeTurnRole::Neutral,
    };

    Some(ClaudeSuffixNode {
        in_tree,
        uuid,
        parent,
        role,
    })
}

enum BranchCheck {
    /// 紀錄未使用 `parentUuid` 樹鏈，或後綴無鏈結節點，全部主對話行視為同一線性分支。
    Linear,
    /// 當前活躍分支鏈路連通至該壓縮摘要（或其緊鄰的 `compact_boundary`）。
    OnActiveBranch(std::collections::HashSet<String>),
    /// 找不到父節點或鏈路中斷：不誤判為被捨棄分支、不回傳較舊摘要，但只保留從葉節點往回走到斷點為止的活躍節點，
    /// 使不精確計數絕不混入其他被捨棄分支並嚴格保持為下限。
    BrokenChain(std::collections::HashSet<String>),
    /// 無法以樹鏈追蹤活躍分支且後綴存在不精確行，無法保證可靠下限（`uncovered_turns = None`）。
    UnboundedInexact,
}

fn check_claude_branch(
    suffix: &[ClaudeSuffixNode],
    summary_uuid: Option<&str>,
    boundary_uuid: Option<&str>,
    inexact_after: bool,
) -> BranchCheck {
    let has_parents = suffix.iter().any(|n| n.in_tree && n.parent.is_some());
    if !has_parents {
        return if inexact_after {
            BranchCheck::UnboundedInexact
        } else {
            BranchCheck::Linear
        };
    }
    let Some(sum_id) = summary_uuid else {
        return if inexact_after {
            BranchCheck::UnboundedInexact
        } else {
            BranchCheck::Linear
        };
    };
    let mut parent_map: HashMap<&str, Option<&str>> = HashMap::new();
    let mut referenced: std::collections::HashSet<&str> = std::collections::HashSet::new();
    for node in suffix.iter().rev().filter(|n| n.in_tree) {
        if let Some(p) = node.parent.as_deref() {
            referenced.insert(p);
        }
        if let Some(id) = node.uuid.as_deref() {
            parent_map.entry(id).or_insert(node.parent.as_deref());
        }
    }
    // 從檔尾最新一筆帶 uuid 的節點沿 parentUuid 往回追蹤當前活躍分支。
    let Some(leaf_id) = suffix.iter().rev().filter(|n| n.in_tree).find_map(|n| {
        let id = n.uuid.as_deref()?;
        (n.parent.is_some() || referenced.contains(id)).then_some(id)
    }) else {
        return if inexact_after {
            BranchCheck::UnboundedInexact
        } else {
            BranchCheck::Linear
        };
    };

    let matches_anchor =
        |id: &str| id == sum_id || boundary_uuid.is_some_and(|b_id| !b_id.is_empty() && id == b_id);

    let mut active = std::collections::HashSet::new();
    let mut cursor = Some(leaf_id);
    let mut reached_summary = false;
    let mut steps = 0usize;
    while let Some(curr) = cursor {
        if matches_anchor(curr) {
            reached_summary = true;
            break;
        }
        if !active.insert(curr.to_string()) || steps > suffix.len() + 2 {
            break;
        }
        steps += 1;
        match parent_map.get(curr) {
            Some(Some(parent)) => {
                if matches_anchor(parent) {
                    reached_summary = true;
                    break;
                }
                cursor = Some(*parent);
            }
            Some(None) | None => {
                return BranchCheck::BrokenChain(active);
            }
        }
    }
    if reached_summary {
        BranchCheck::OnActiveBranch(active)
    } else {
        BranchCheck::BrokenChain(active)
    }
}

fn has_type_marker(head: &[u8], tail: &[u8], kind: &str) -> bool {
    let compact = format!(r#""type":"{kind}""#);
    let spaced = format!(r#""type": "{kind}""#);
    memchr::memmem::find(head, compact.as_bytes()).is_some()
        || memchr::memmem::find(head, spaced.as_bytes()).is_some()
        || memchr::memmem::find(tail, compact.as_bytes()).is_some()
        || memchr::memmem::find(tail, spaced.as_bytes()).is_some()
}

/// 針對超過 512 KiB 的 Claude 紀錄行（常見於大型 `tool_result`），利用串流提取的 `uuid`／`parentUuid`
/// 與行首尾類型標記還原鏈結節點，避免整條活躍分支斷鏈。
fn classify_claude_oversize_node(
    head: &[u8],
    tail: &[u8],
    uuid: Option<&str>,
    parent_uuid: Option<&str>,
    has_tool_result: bool,
    ends_with_brace: bool,
) -> Option<ClaudeSuffixNode> {
    if !ends_with_brace {
        return None;
    }
    let uuid = uuid.filter(|s| !s.is_empty())?;
    let role = if has_type_marker(head, tail, "user") && has_tool_result {
        ClaudeTurnRole::Working
    } else if has_type_marker(head, tail, "assistant") {
        let is_work = [
            br#""tool_use""#.as_slice(),
            br#""thinking""#.as_slice(),
            br#""redacted_thinking""#.as_slice(),
        ]
        .iter()
        .any(|p| {
            memchr::memmem::find(head, p).is_some() || memchr::memmem::find(tail, p).is_some()
        });
        if is_work {
            ClaudeTurnRole::Working
        } else {
            ClaudeTurnRole::Settle
        }
    } else if has_type_marker(head, tail, "attachment") || has_type_marker(head, tail, "progress") {
        ClaudeTurnRole::Neutral
    } else if has_type_marker(head, tail, "system")
        && memchr::memmem::find(head, br#""local_command""#).is_none()
        && memchr::memmem::find(tail, br#""local_command""#).is_none()
    {
        ClaudeTurnRole::Neutral
    } else {
        return None;
    };

    Some(ClaudeSuffixNode {
        in_tree: true,
        uuid: Some(uuid.to_string()),
        parent: parent_uuid.filter(|s| !s.is_empty()).map(String::from),
        role,
    })
}

fn is_benign_claude_oversize(
    head: &[u8],
    tail: &[u8],
    has_uuid_key: bool,
    ends_with_brace: bool,
) -> bool {
    if !ends_with_brace || has_uuid_key {
        return false;
    }
    [
        br#""type":"api-request"#.as_slice(),
        br#""type": "api-request"#.as_slice(),
        br#""type":"file-history"#.as_slice(),
        br#""type": "file-history"#.as_slice(),
        br#""type":"queue-operation"#.as_slice(),
        br#""type": "queue-operation"#.as_slice(),
        br#""type":"last-prompt"#.as_slice(),
        br#""type": "last-prompt"#.as_slice(),
    ]
    .iter()
    .any(|p| memchr::memmem::find(head, p).is_some() || memchr::memmem::find(tail, p).is_some())
}

fn line_needs_claude_node_parse(raw: &[u8]) -> bool {
    memchr::memmem::find(raw, br#""uuid""#).is_some()
        || memchr::memmem::find(raw, br#""parentUuid""#).is_some()
        || memchr::memmem::find(raw, br#""type":"user""#).is_some()
        || memchr::memmem::find(raw, br#""type": "user""#).is_some()
        || memchr::memmem::find(raw, br#""type":"assistant""#).is_some()
        || memchr::memmem::find(raw, br#""type": "assistant""#).is_some()
        || memchr::memmem::find(raw, br#""local_command""#).is_some()
}

/// 離線讀取 Claude Code 紀錄中最近一次 `isCompactSummary == true` 的壓縮摘要與後續未涵蓋輪數。
pub fn latest_compact_summary(
    path: &Path,
    cache: &crate::harness::compact::CompactCache,
    limits: crate::harness::compact::ScanLimits,
) -> crate::harness::CompactSummary {
    use crate::harness::{
        compact::{
            available_summary_opt, scan_backward_lines, scan_forward_range, ForwardLine,
            ScanControl, ScannedLine,
        },
        CompactSummary,
    };

    struct CandidateSummary {
        end: u64,
        uuid: Option<String>,
        text: String,
        at: Option<u64>,
        boundary_uuid: Option<String>,
        preserved_uuids: std::collections::HashSet<String>,
    }

    cache.read_or_compute(path, limits, looks_like_claude_compact_marker, |ctx| {
        if ctx.rewritten {
            crate::rewinds::forget(&[path.to_path_buf()]);
        }

        let mut found: Option<CandidateSummary> = None;
        let mut seen_orphan_boundary = false;

        // 第一階段：從檔尾以位元組標記快速往回尋找最新壓縮摘要（與緊鄰的前一行 compact_boundary）。
        let early = scan_backward_lines(
            ctx.file,
            ctx.min_offset,
            ctx.end_cursor,
            limits,
            looks_like_claude_compact_marker,
            |_file, scanned| match scanned {
                ScannedLine::Oversize { has_marker, .. } => {
                    if has_marker {
                        if found.is_some() {
                            // 已找到摘要，超長的前一行不是一般短小的 compact_boundary，直接結束前探。
                            return Ok(ScanControl::Stop(CompactSummary::not_found()));
                        }
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    }
                    Ok(ScanControl::Continue)
                }
                ScannedLine::Complete { end, raw, .. } => {
                    // 若已定位最新摘要，只再多看緊鄰的前一行是否為其對應的 compact_boundary。
                    if let Some(cand) = &mut found {
                        if memchr::memmem::find(raw, br#""compact_boundary""#).is_some() {
                            if let Ok(b_line) = serde_json::from_slice::<Value>(raw) {
                                if b_line["type"].as_str() == Some("system")
                                    && b_line["subtype"].as_str() == Some("compact_boundary")
                                {
                                    cand.boundary_uuid = b_line["uuid"]
                                        .as_str()
                                        .filter(|s| !s.is_empty())
                                        .map(String::from);
                                    if let Some(arr) = b_line["compactMetadata"]
                                        ["preservedMessages"]["allUuids"]
                                        .as_array()
                                    {
                                        for item in arr {
                                            if let Some(u) = item.as_str().filter(|s| !s.is_empty())
                                            {
                                                cand.preserved_uuids.insert(u.to_string());
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        return Ok(ScanControl::Stop(CompactSummary::not_found()));
                    }

                    if !looks_like_claude_compact_marker(raw) {
                        return Ok(ScanControl::Continue);
                    }
                    let Ok(line) = serde_json::from_slice::<Value>(raw) else {
                        return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                    };
                    if line["isSidechain"].as_bool() == Some(true) {
                        return Ok(ScanControl::Continue);
                    }

                    if line["type"].as_str() == Some("system")
                        && line["subtype"].as_str() == Some("compact_boundary")
                    {
                        // 檔尾最後一行剛寫下 compact_boundary、摘要尚未寫入時，視為壓縮寫入中。
                        if end == ctx.end_cursor {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        }
                        seen_orphan_boundary = true;
                        return Ok(ScanControl::Continue);
                    }

                    if line["isCompactSummary"].as_bool() == Some(true) {
                        // 若後面已有較新的 compact_boundary 卻缺失摘要，絕不退回舊摘要。
                        if seen_orphan_boundary {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        }
                        let Some(text) = extract_claude_compact_text(&line) else {
                            return Ok(ScanControl::Stop(CompactSummary::unreadable()));
                        };
                        let at = match line.get("timestamp") {
                            None | Some(Value::Null) => None,
                            Some(v) => match v.as_str().and_then(parse_timestamp) {
                                Some(ms) => Some(ms),
                                None => return Ok(ScanControl::Stop(CompactSummary::unreadable())),
                            },
                        };
                        found = Some(CandidateSummary {
                            end,
                            uuid: line["uuid"]
                                .as_str()
                                .filter(|s| !s.is_empty())
                                .map(String::from),
                            text,
                            at,
                            boundary_uuid: None,
                            preserved_uuids: std::collections::HashSet::new(),
                        });
                        // 再往前看一行以讀取緊鄰的 compact_boundary，隨後立刻停止反向掃描。
                        return Ok(ScanControl::Continue);
                    }
                    Ok(ScanControl::Continue)
                }
            },
        )?;

        if found.is_none() {
            return Ok(early.unwrap_or_else(CompactSummary::not_found));
        }
        let cand = found.unwrap();

        // 第二階段：針對已定位摘要之後的後綴（cand.end .. ctx.end_cursor）正向建立完整 uuid 鏈並計算輪數。
        let mut suffix_nodes: Vec<ClaudeSuffixNode> = Vec::new();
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
                        has_uuid_key,
                        uuid,
                        parent_uuid,
                        has_tool_result,
                        is_sidechain,
                        ends_with_brace,
                        ..
                    } => {
                        if is_sidechain {
                            return true;
                        }
                        if is_benign_claude_oversize(head, tail, has_uuid_key, ends_with_brace) {
                            return true;
                        }
                        if let Some(node) = classify_claude_oversize_node(
                            head,
                            tail,
                            uuid,
                            parent_uuid,
                            has_tool_result,
                            ends_with_brace,
                        ) {
                            suffix_nodes.push(node);
                        } else {
                            inexact_after = true;
                        }
                    }
                    ForwardLine::Complete { raw, .. } => {
                        if !line_needs_claude_node_parse(raw) {
                            if serde_json::from_slice::<serde::de::IgnoredAny>(raw).is_err() {
                                inexact_after = true;
                            }
                            return true;
                        }
                        let Ok(line) = serde_json::from_slice::<Value>(raw) else {
                            inexact_after = true;
                            return true;
                        };
                        if let Some(node) = classify_claude_suffix_line(&line) {
                            suffix_nodes.push(node);
                        }
                    }
                }
                true
            },
        )?;

        let branch = check_claude_branch(
            &suffix_nodes,
            cand.uuid.as_deref(),
            cand.boundary_uuid.as_deref(),
            inexact_after,
        );
        let (uncovered_turns, exact) = match branch {
            BranchCheck::UnboundedInexact => (None, false),
            BranchCheck::Linear => {
                let mut turns = 0u64;
                let mut working = false;
                for node in &suffix_nodes {
                    if let Some(id) = node.uuid.as_deref() {
                        if cand.preserved_uuids.contains(id) {
                            continue;
                        }
                    }
                    match node.role {
                        ClaudeTurnRole::Prompt => {
                            if !working {
                                turns += 1;
                            }
                            working = false;
                        }
                        ClaudeTurnRole::Working => working = true,
                        ClaudeTurnRole::Settle => working = false,
                        ClaudeTurnRole::Neutral => {}
                    }
                }
                (Some(turns), !inexact_after)
            }
            BranchCheck::OnActiveBranch(active) => {
                let mut turns = 0u64;
                let mut working = false;
                for node in &suffix_nodes {
                    let Some(id) = node.uuid.as_deref() else {
                        continue;
                    };
                    if cand.preserved_uuids.contains(id) || (node.in_tree && !active.contains(id)) {
                        continue;
                    }
                    match node.role {
                        ClaudeTurnRole::Prompt => {
                            if !working {
                                turns += 1;
                            }
                            working = false;
                        }
                        ClaudeTurnRole::Working => working = true,
                        ClaudeTurnRole::Settle => working = false,
                        ClaudeTurnRole::Neutral => {}
                    }
                }
                if !inexact_after {
                    (Some(turns), true)
                } else {
                    // 活躍鏈雖已連通摘要，但存在無法判別的額外超長／損壞行，回報可靠下限或未知。
                    ((turns > 0).then_some(turns), false)
                }
            }
            BranchCheck::BrokenChain(active) => {
                // 斷鏈時僅沿目前活躍分支走到斷點為止的節點計算，不混入其他被捨棄分支；
                // 並以 working=true 起算，避免把斷點切掉前半輪後的插話誤計為新輪，確保結果嚴格為下限。
                let mut turns = 0u64;
                let mut working = true;
                for node in &suffix_nodes {
                    let Some(id) = node.uuid.as_deref() else {
                        continue;
                    };
                    if cand.preserved_uuids.contains(id) || !active.contains(id) {
                        continue;
                    }
                    match node.role {
                        ClaudeTurnRole::Prompt => {
                            if !working {
                                turns += 1;
                            }
                            working = false;
                        }
                        ClaudeTurnRole::Working => working = true,
                        ClaudeTurnRole::Settle => working = false,
                        ClaudeTurnRole::Neutral => {}
                    }
                }
                ((turns > 0).then_some(turns), false)
            }
        };

        Ok(available_summary_opt(
            &cand.text,
            cand.at,
            uncovered_turns,
            exact,
            false,
            limits.max_chars,
        ))
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn background_output_accepts_windows_absolute_paths() {
        for path in [
            r"C:\tmp\log.out",
            r"C:\Users\Jane Doe\log.out",
            r"\\server\share\log.out",
            r"\\?\C:\tmp\log.out",
            "/tmp/log.out",
        ] {
            let content = serde_json::json!(format!("Output is being written to: {path}."));
            assert_eq!(output_file(&content), Some(PathBuf::from(path)));
        }
        assert_eq!(
            output_file(&serde_json::json!(r"written to: C:relative.out")),
            None
        );
    }

    #[test]
    fn background_output_excludes_the_completion_notice() {
        for path in [
            r"C:\Users\Demo\AppData\Local\Temp\claude\app\tasks\b1.output",
            r"C:\Users\Jane Doe\AppData\Local\Temp\claude\app\tasks\b1.output",
            "/tmp/claude-0/app/tasks/b1.output",
        ] {
            let content = serde_json::json!(format!(
                "Command running in background with ID: b1. Output is being written to: {path}. You will be notified when it completes."
            ));
            assert_eq!(output_file(&content), Some(PathBuf::from(path)));
        }
    }

    #[test]
    fn team_projection_retains_full_replies_without_changing_default_limits() {
        let text = format!("  开始\n{}\n保留末尾  ", "界".repeat(200_001));
        let raw = serde_json::json!({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":text}]}}).to_string();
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
    use serde_json::json;
    use std::fs;

    const T: &str = "2026-10-15T07:15:26.280Z";

    const AT: u64 = 1_792_048_526_280;

    fn all_events(lines: &[Value]) -> Value {
        let mut parser = Parser::new(Some("/work/app".into()));
        let mut out = Vec::new();
        for line in lines {
            parser.line(line.to_string().as_bytes(), &mut out);
        }
        serde_json::to_value(out).unwrap()
    }

    #[test]
    fn records_written_by_2_1_321_keep_subagent_conversation_and_usage() {
        let lines: Vec<Value> = include_str!("testdata/2.1.321.jsonl")
            .lines()
            .map(|raw| serde_json::from_str(raw).unwrap())
            .collect();
        let parse = |lines: &[Value]| {
            let mut parser = Parser::subagent(Some("/work/app".into()));
            let mut out = Vec::new();
            for line in lines {
                parser.value(line, &mut out);
            }
            serde_json::to_value(out).unwrap()
        };
        let shown = parse(&lines);
        for kind in ["user", "assistant", "thinking", "status", "notice"] {
            assert!(
                shown
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|event| event["kind"] == kind),
                "{kind}"
            );
        }
        let conversation: Vec<Value> = lines
            .iter()
            .filter(|line| matches!(line["type"].as_str(), Some("user" | "assistant" | "system")))
            .cloned()
            .collect();
        assert_eq!(shown, parse(&conversation));
        let usage = crate::harness::claude::usage::tokens(&lines[1]["message"]["usage"]);
        assert_eq!(
            (usage.input, usage.cache_write, usage.output),
            (2, 27511, 290)
        );
    }

    /// 其他測試不關心狀態事件，先濾掉。
    /// 事件（不含狀態）；工作目錄另外測（cli_directory_rides_along_with_replies_and_tools），這裡拿掉。
    fn events(lines: &[Value]) -> Value {
        let all = all_events(lines);
        Value::Array(
            all.as_array()
                .unwrap()
                .iter()
                .filter(|event| event["kind"] != "status")
                .cloned()
                .map(|mut event| {
                    if let Some(object) = event.as_object_mut() {
                        object.remove("cwd");
                    }
                    event
                })
                .collect(),
        )
    }

    #[test]
    fn cli_directory_rides_along_with_replies_and_tools() {
        let mut reply = assistant(json!([
            {"type":"text","text":"看 [App](src/App.tsx)"},
            {"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/work/app/web/src/App.tsx"}}
        ]));
        reply["cwd"] = json!("/work/app/web");
        let all = all_events(&[reply]);
        let kinds: Vec<(String, Value)> = all
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] != "status")
            .map(|event| {
                (
                    event["kind"].as_str().unwrap().to_string(),
                    event["cwd"].clone(),
                )
            })
            .collect();
        assert_eq!(
            kinds,
            [
                ("assistant".to_string(), json!("/work/app/web")),
                ("tool".to_string(), json!("/work/app/web"))
            ]
        );
    }

    #[test]
    fn compact_boundary_replaces_context_with_post_tokens_until_the_next_usage() {
        let mut reply = assistant(json!([{"type":"text","text":"ok"}]));
        reply["message"]["model"] = json!("claude-opus-5-5");
        reply["message"]["usage"] = json!({"input_tokens":691103});
        let compact = json!({
            "type":"system", "subtype":"compact_boundary", "content":"Conversation compacted",
            "level":"info", "timestamp":"2026-12-02T16:29:35.224Z", "version":"2.1.321",
            "compactMetadata":{"trigger":"auto","preTokens":693347,"durationMs":79157,
                "postTokens":9487,"cumulativeDroppedTokens":683860}
        });
        let legacy = system(
            "compact_boundary",
            json!({"compactMetadata":{"preTokens":9487}}),
        );
        let events = all_events(&[reply.clone(), compact, legacy, reply]);
        let statuses: Vec<_> = events
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] == "status")
            .collect();
        assert_eq!(statuses.len(), 4);
        assert_eq!(statuses[0]["contextTokens"], 691103);
        assert_eq!(statuses[1]["contextTokens"], 9487);
        assert_eq!(statuses[1]["model"], "claude-opus-5-5");
        assert!(statuses[1].get("contextUsage").is_none());
        assert!(statuses[2].get("contextTokens").is_none());
        assert!(statuses[2].get("contextUsage").is_none());
        assert_eq!(statuses[3]["contextTokens"], 691103);
        assert_eq!(statuses[3]["contextUsage"]["input"], 691103);
    }

    #[test]
    fn status_follows_model_effort_mode_speed_and_context() {
        let mut prompt = user(json!("hi"));
        prompt["permissionMode"] = json!("acceptEdits");
        prompt["effort"] = json!("max");
        let model = json!({"type":"attachment","uuid":"m1","timestamp":T,"attachment":{"type":"model","identity":{"modelId":"claude-opus-5[1m]","marketingName":"Opus 5 (1M context)"}}});
        let mut reply = assistant(json!([{"type":"text","text":"ok"}]));
        reply["message"]["model"] = json!("claude-opus-5");
        reply["message"]["usage"] = json!({"input_tokens":10,"cache_creation_input_tokens":200,"cache_read_input_tokens":3000,"output_tokens":50,"speed":"fast"});
        let events = all_events(&[prompt, model, reply.clone(), reply]);
        // 快速模式的回覆自己也標出來（摺疊列、工作中那一列要寫 Fast）。
        assert!(events
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] == "assistant")
            .all(|event| event["fast"] == true));
        let statuses: Vec<Value> = events
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] == "status")
            .cloned()
            .collect();
        assert_eq!(
            statuses.last().unwrap(),
            &json!({"kind":"status","model":"claude-opus-5","modelName":"Opus 5 (1M context)","effort":"max","permissionMode":"acceptEdits","speed":"fast","contextTokens":3210,"contextUsage":{"input":10,"cacheRead":3000,"cacheWrite":200,"output":50},"contextWindow":1000000})
        );
        // 沒有變化的重複行不再送出。
        assert_eq!(statuses.len(), 3);
    }

    fn user(content: Value) -> Value {
        json!({"type":"user","uuid":"u1","timestamp":T,"cwd":"/work/app","message":{"role":"user","content":content}})
    }

    fn assistant(content: Value) -> Value {
        json!({"type":"assistant","uuid":"a1","timestamp":T,"cwd":"/work/app","message":{"model":"claude-test","content":content}})
    }

    fn tool(id: &str, name: &str, input: Value) -> Value {
        assistant(json!([{"type":"tool_use","id":id,"name":name,"input":input}]))
    }

    fn result(id: &str, content: Value, error: Option<bool>, data: Value) -> Value {
        let mut block = json!({"type":"tool_result","tool_use_id":id,"content":content});
        if let Some(error) = error {
            block["is_error"] = json!(error);
        }
        json!({"type":"user","uuid":"r1","timestamp":T,"cwd":"/work/app","message":{"content":[block]},"toolUseResult":data})
    }

    fn system(subtype: &str, fields: Value) -> Value {
        let mut line =
            json!({"type":"system","subtype":subtype,"uuid":"s1","timestamp":T,"isMeta":true});
        for (key, value) in fields.as_object().unwrap() {
            line[key] = value.clone();
        }
        line
    }

    /// 一串紀錄行解析出來的最新一步。
    fn step_of(lines: &[Value]) -> Option<Step> {
        let mut parser = Parser::new(Some("/work/app".into()));
        let mut out = Vec::new();
        for line in lines {
            parser.line(line.to_string().as_bytes(), &mut out);
        }
        latest_step(&out)
    }

    #[test]
    fn latest_step_is_the_running_tool_then_the_reply() {
        let prompt = user(json!("跑一下测试"));
        let running = tool("t1", "Bash", json!({"command":"npm test\necho done"}));
        // 你剛說完：新的一輪還沒動作。
        assert_eq!(step_of(&[prompt.clone()]), None);
        // 命令還在跑：寫命令的第一行，還沒有結果。
        assert_eq!(
            step_of(&[prompt.clone(), running.clone()]),
            Some(Step {
                tool: Some("Bash".into()),
                text: "npm test".into(),
                open: true
            })
        );
        // 有了結果：還是那一步，只是做完了。
        let finished = result("t1", json!("ok"), None, json!({"stdout":"ok"}));
        let done = step_of(&[prompt.clone(), running.clone(), finished.clone()]).unwrap();
        assert_eq!((done.text.as_str(), done.open), ("npm test", false));
        // 改檔案寫相對於工作目錄的路徑。
        let edit = tool(
            "t2",
            "Edit",
            json!({"file_path":"/work/app/src/App.tsx","old_string":"a","new_string":"b"}),
        );
        let editing = step_of(&[prompt.clone(), running.clone(), finished.clone(), edit]).unwrap();
        assert_eq!(
            (editing.tool.as_deref(), editing.text.as_str()),
            (Some("Edit"), "src/App.tsx")
        );
        // 說的話：只留第一行，拿掉 Markdown 的記號。
        let reply = assistant(
            json!([{"type":"text","text":"\n## **修好了**：`npm test` 都过了\n\n细节……"}]),
        );
        assert_eq!(
            step_of(&[prompt.clone(), running, finished, reply.clone()]),
            Some(Step {
                tool: None,
                text: "修好了：npm test 都过了".into(),
                open: false
            })
        );
        // 命令帶著 CLI 自己寫的說明：寫說明（跟終端一樣），不寫命令。
        let described = tool(
            "t3",
            "Bash",
            json!({"command":"cd web && npx vitest run 2>&1 | tail -3","description":"跑前端测试\n第二行不要"}),
        );
        assert_eq!(
            step_of(&[prompt.clone(), described]).unwrap().text,
            "跑前端测试"
        );
        // 又說了一句：新的一輪。
        assert_eq!(step_of(&[reply, user(json!("再看看"))]), None);
        // 很長的話截成 80 個字。
        let long = assistant(json!([{"type":"text","text":"长".repeat(200)}]));
        assert_eq!(step_of(&[long]).unwrap().text.chars().count(), 81);
    }

    #[test]
    fn latest_step_writes_the_thinking_title_and_later_descriptions() {
        let thinking = |title: Option<&str>| Event::Thinking {
            uuid: None,
            at: None,
            text: title.map(|title| format!("**{title}**")),
            ms: None,
            title: title.map(String::from),
        };
        let tool = |id: &str| Event::Tool {
            uuid: None,
            at: None,
            cwd: None,
            id: id.into(),
            name: "Bash".into(),
            summary: "cargo test".into(),
            detail: None,
            description: None,
            reads: None,
        };
        let result = |id: &str| Event::Result {
            uuid: None,
            at: None,
            id: id.into(),
            ok: true,
            text: None,
            diff: None,
            added: None,
            removed: None,
            truncated: None,
            image: None,
            images: None,
        };
        let describe = |id: &str| Event::Describe {
            id: id.into(),
            text: "读取 app.js".into(),
            reads: Some(vec!["web/app.js".into()]),
        };
        let step = |tool: &str, text: &str, open: bool| {
            Some(Step {
                tool: Some(tool.into()),
                text: text.into(),
                open,
            })
        };
        // 想好下一步（Codex 思考的標題）：寫它，跟 Codex 終端的狀態列一樣；沒有標題的思考不改。
        let title = thinking(Some("Running tests"));
        assert_eq!(
            latest_step(&[title.clone(), thinking(None)]),
            step("Thinking", "Running tests", false)
        );
        // 命令在跑寫命令；之後補上的說明換掉它（跑完了也換），別的命令的說明不算。
        assert_eq!(
            latest_step(&[title, tool("e1")]),
            step("Bash", "cargo test", true)
        );
        assert_eq!(
            latest_step(&[tool("e1"), describe("e1")]),
            step("Bash", "读取 app.js", true)
        );
        assert_eq!(
            latest_step(&[tool("e1"), result("e1"), describe("e1")]),
            step("Bash", "读取 app.js", false)
        );
        assert_eq!(
            latest_step(&[tool("e1"), tool("e2"), describe("e1")]),
            step("Bash", "cargo test", true)
        );
        // 命令還在跑時又想了一段：照舊寫命令；跑完了再想才寫新的標題。
        assert_eq!(
            latest_step(&[tool("e1"), thinking(Some("Next"))]),
            step("Bash", "cargo test", true)
        );
        assert_eq!(
            latest_step(&[tool("e1"), result("e1"), thinking(Some("Next"))]),
            step("Thinking", "Next", false)
        );
    }

    #[test]
    fn latest_step_reads_only_the_tail_of_the_transcript() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("c.jsonl");
        // 前面一大段舊的對話（超過 256 KB），最後才是現在這一步。
        let filler = user(json!("x".repeat(1000))).to_string();
        let mut text = String::new();
        while text.len() < 300 * 1024 {
            text.push_str(&filler);
            text.push('\n');
        }
        text.push_str(&format!(
            "{}\n",
            tool(
                "t9",
                "Grep",
                json!({"pattern":"TODO","path":"/work/app/src"})
            )
        ));
        fs::write(&path, text).unwrap();
        let mut parser = Parser::new(Some("/work/app".into()));
        let step = latest_step_in(&path, &mut parser).unwrap();
        assert_eq!(
            (step.tool.as_deref(), step.open),
            (Some("Grep"), true),
            "{step:?}"
        );
        assert!(step.text.contains("TODO"), "{step:?}");
        // 沒有這個檔：沒有。
        assert_eq!(
            latest_step_in(&directory.path().join("none.jsonl"), &mut parser),
            None
        );
    }

    #[test]
    fn local_command_slash_tags_and_synthetic_replies() {
        let synthetic = |text: &str| json!({"type":"assistant","uuid":"a9","timestamp":T,"message":{"model":"<synthetic>","content":[{"type":"text","text":text}]}});
        assert_eq!(
            events(&[
                system(
                    "local_command",
                    json!({"content":"<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args></command-args>"})
                ),
                system(
                    "local_command",
                    json!({"content":"<local-command-stdout>Kept model as `Opus 5 (1M context)`</local-command-stdout>"})
                ),
                synthetic("No response requested."),
                synthetic("API Error: 529 overloaded"),
                user(
                    json!([{"type":"text","text":"\n<command-message>effort</command-message>\n<command-name>/effort</command-name>\n<command-args>max</command-args>"}])
                ),
            ]),
            json!([
                {"kind":"command","uuid":"s1","at":AT,"name":"/model"},
                {"kind":"commandOutput","uuid":"s1","at":AT,"text":"Kept model as `Opus 5 (1M context)`"},
                {"kind":"error","at":AT,"text":"API Error: 529 overloaded"},
                {"kind":"command","uuid":"u1","at":AT,"name":"/effort","args":"max"},
            ])
        );
    }

    #[test]
    fn user_prompts_drop_reminders_internal_lines_and_markers() {
        let mut meta = user(json!("内部展开"));
        meta["isMeta"] = json!(true);
        let mut side = user(json!("子代理"));
        side["isSidechain"] = json!(true);
        let mut compact = user(json!("This session is being continued"));
        compact["isCompactSummary"] = json!(true);
        assert_eq!(
            events(&[
                user(json!(
                    "<system-reminder>ignore</system-reminder>\n修复登录问题"
                )),
                user(json!([
                    {"type":"text","text":"<system-reminder>only</system-reminder>"},
                    {"type":"text","text":"看这张图"},
                    {"type":"image","source":{"type":"base64","data":"AAAA"}},
                    {"type":"image","source":{"type":"base64","data":"BBBB"}}
                ])),
                user(json!("<system-reminder>nothing else</system-reminder>")),
                user(json!([{"type":"text","text":"[Request interrupted by user]"}])),
                meta,
                side,
                compact,
            ]),
            json!([
                {"kind":"user","uuid":"u1","at":AT,"text":"修复登录问题"},
                {"kind":"user","uuid":"u1","at":AT,"text":"看这张图","images":2},
                {"kind":"notice","at":AT,"text":"[Request interrupted by user]"},
            ])
        );
    }

    #[test]
    fn slash_commands_bash_mode_and_local_output() {
        let mut caveat = user(json!(
            "<local-command-caveat>Caveat: generated locally</local-command-caveat>"
        ));
        caveat["isMeta"] = json!(false);
        let long = format!(
            "<local-command-stdout>{}</local-command-stdout>",
            "x".repeat(5000)
        );
        assert_eq!(
            events(&[
                user(json!("<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>opus</command-args>")),
                user(json!("<command-message>clear</command-message>\n<command-name>/clear</command-name>\n<command-args></command-args>")),
                caveat,
                user(json!("<local-command-stdout>\u{1b}[1mSet model to opus\u{1b}[22m</local-command-stdout>")),
                user(json!("<local-command-stdout></local-command-stdout>")),
                user(json!("<bash-input>ls -la</bash-input>")),
                user(json!("<bash-stdout>file.txt\n</bash-stdout><bash-stderr>warn</bash-stderr>")),
                system("local_command", json!({"content": long})),
            ]),
            json!([
                {"kind":"command","uuid":"u1","at":AT,"name":"/model","args":"opus"},
                {"kind":"command","uuid":"u1","at":AT,"name":"/clear"},
                {"kind":"commandOutput","uuid":"u1","at":AT,"text":"Set model to opus","ansi":"\u{1b}[1mSet model to opus"},
                {"kind":"command","uuid":"u1","at":AT,"name":"!","args":"ls -la"},
                {"kind":"commandOutput","uuid":"u1","at":AT,"text":"file.txt\nwarn"},
                {"kind":"commandOutput","uuid":"s1","at":AT,"text":format!("{}…", "x".repeat(4000))},
            ])
        );
    }

    #[test]
    fn context_output_keeps_colors_next_to_plain_text() {
        // Claude Code 2.1.300 的 /context：命令與輸出各是一行 system local_command，輸出是 Ink
        // 畫好的 256 色格子；第一行縮排一格，格子行沒有縮排。
        let output = " \u{1b}[1mContext Usage\u{1b}[22m\n\u{1b}[38;5;244m⛀ \u{1b}[38;5;140m⛁ ⛁ \u{1b}[39m  \u{1b}[38;5;246m\u{1b}[3mEstimated usage by category\u{1b}[23m\u{1b}[39m\n\u{1b}[38;5;246m⛶ ⛝ \u{1b}[39m  \u{1b}[38;5;140m⛁\u{1b}[39m Messages: \u{1b}[38;5;246m45.4k tokens (22.7%)\u{1b}[39m\n";
        assert_eq!(
            events(&[
                system(
                    "local_command",
                    json!({"content":"<command-name>/context</command-name>\n            <command-message>context</command-message>\n            <command-args></command-args>"})
                ),
                system(
                    "local_command",
                    json!({"content": format!("<local-command-stdout>{output}</local-command-stdout>")})
                ),
            ]),
            json!([
                {"kind":"command","uuid":"s1","at":AT,"name":"/context"},
                {
                    "kind":"commandOutput","uuid":"s1","at":AT,
                    "text":"Context Usage\n⛀ ⛁ ⛁   Estimated usage by category\n⛶ ⛝   ⛁ Messages: 45.4k tokens (22.7%)",
                    "ansi":" \u{1b}[1mContext Usage\u{1b}[22m\n\u{1b}[38;5;244m⛀ \u{1b}[38;5;140m⛁ ⛁ \u{1b}[39m  \u{1b}[38;5;246m\u{1b}[3mEstimated usage by category\u{1b}[23m\u{1b}[39m\n\u{1b}[38;5;246m⛶ ⛝ \u{1b}[39m  \u{1b}[38;5;140m⛁\u{1b}[39m Messages: \u{1b}[38;5;246m45.4k tokens (22.7%)"
                },
            ])
        );
        // `!` 命令的輸出（bash-stdout）一樣保留顏色；沒有顏色的照舊只有純文字。
        assert_eq!(
            events(&[
                user(json!(
                    "<bash-stdout>\u{1b}[32m✓\u{1b}[0m 18 passed</bash-stdout>"
                )),
                user(json!("<bash-stdout>plain\u{1b}[0m</bash-stdout>")),
            ]),
            json!([
                {"kind":"commandOutput","uuid":"u1","at":AT,"text":"✓ 18 passed","ansi":"\u{1b}[32m✓\u{1b}[0m 18 passed"},
                {"kind":"commandOutput","uuid":"u1","at":AT,"text":"plain"},
            ])
        );
    }

    #[test]
    fn assistant_text_thinking_and_tool_summaries() {
        let mut synthetic = assistant(json!([{"type":"text","text":"No response requested."}]));
        synthetic["message"]["model"] = json!("<synthetic>");
        let tool = |id: &str, name: &str, summary: &str| json!({"kind":"tool","uuid":"a1","at":AT,"id":id,"name":name,"summary":summary});
        let with_detail = |id: &str, name: &str, summary: &str, detail: &str| {
            let mut event = tool(id, name, summary);
            event["detail"] = json!(detail);
            event
        };
        // Bash 帶著 CLI 自己寫的說明（終端裡寫它）。
        let mut bash = with_detail("t2", "Bash", "cargo test \\", "cargo test \\\n  --all");
        bash["description"] = json!("Run tests");
        assert_eq!(
            events(&[
                assistant(json!([
                    {"type":"thinking","thinking":"先看看测试","signature":"s"},
                    {"type":"thinking","thinking":"","signature":"s"},
                    {"type":"text","text":"\n完成了\n"},
                    {"type":"text","text":"  "},
                    {"type":"fallback","from":"a","to":"b"},
                    {"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/work/app/src/main.rs","offset":1}},
                    {"type":"tool_use","id":"t2","name":"Bash","input":{"command":"\ncargo test \\\n  --all","description":"Run tests"}},
                    {"type":"tool_use","id":"t3","name":"Grep","input":{"pattern":"fn main","path":"/work/app/src"}},
                    {"type":"tool_use","id":"t4","name":"Glob","input":{"pattern":"**/*.rs"}},
                    {"type":"tool_use","id":"t5","name":"WebFetch","input":{"url":"https://example.com","prompt":"read"}},
                    {"type":"tool_use","id":"t6","name":"WebSearch","input":{"query":"rust axum"}},
                    {"type":"tool_use","id":"t7","name":"Agent","input":{"description":"Explore code","prompt":"Find the parser","subagent_type":"Explore"}},
                    {"type":"tool_use","id":"t8","name":"Skill","input":{"skill":"review","args":"--fast"}},
                    {"type":"tool_use","id":"t9","name":"ExitPlanMode","input":{"plan":"1. 写测试","planFilePath":"/tmp/plan.md"}},
                    {"type":"tool_use","id":"t10","name":"mcp__codeg-mcp__ask_user_question","input":{"questions":[]}},
                    {"type":"tool_use","id":"t11","name":"Monitor","input":{"body":"two\nlines","command":"tail -f log","persistent":true}},
                    {"type":"tool_use","id":"t12","name":"Edit","input":{"file_path":"/etc/hosts","old_string":"a","new_string":"b"}},
                    {"type":"tool_use","id":"t13","name":"ToolSearch","input":{"max_results":5}}
                ])),
                synthetic,
            ]),
            json!([
                {"kind":"thinking","uuid":"a1","at":AT,"text":"先看看测试"},
                {"kind":"thinking","uuid":"a1","at":AT},
                {"kind":"assistant","uuid":"a1","at":AT,"text":"完成了","model":"claude-test","phase":"commentary"},
                tool("t1", "Read", "src/main.rs"),
                bash,
                tool("t3", "Grep", "fn main · src"),
                tool("t4", "Glob", "**/*.rs"),
                tool("t5", "WebFetch", "https://example.com"),
                tool("t6", "WebSearch", "rust axum"),
                with_detail("t7", "Agent", "Explore code", "Find the parser"),
                tool("t8", "Skill", "review"),
                with_detail("t9", "ExitPlanMode", "", "1. 写测试"),
                tool("t10", "mcp__codeg-mcp__ask_user_question", "codeg-mcp · ask_user_question"),
                tool("t11", "Monitor", "tail -f log"),
                tool("t12", "Edit", "/etc/hosts"),
                tool("t13", "ToolSearch", ""),
            ])
        );
    }

    #[test]
    fn thinking_keeps_its_duration() {
        let mut line = assistant(json!([{"type":"thinking","thinking":"","signature":"s"}]));
        line["thinkingDurationMs"] = json!(2500);
        assert_eq!(
            events(&[line]),
            json!([{"kind":"thinking","uuid":"a1","at":AT,"ms":2500}])
        );
    }

    #[test]
    fn a_model_fallback_becomes_an_event() {
        // 要用的模型不可用時換成另一個：assistant 訊息裡的 fallback 區塊（2.1.310）。
        let line = assistant(
            json!([{"type":"fallback","from":{"model":"claude-opus-5-5"},"to":{"model":"claude-opus-4-8"}}]),
        );
        assert_eq!(
            events(&[line]),
            json!([{"kind":"fallback","at":AT,"from":"claude-opus-5-5","to":"claude-opus-4-8"}])
        );
    }

    #[test]
    fn turn_carries_the_cost_of_its_replies() {
        let reply = |id: &str, output: u64| {
            let mut line = assistant(json!([{"type":"text","text":"好"}]));
            line["message"]["id"] = json!(id);
            line["message"]["model"] = json!("claude-sonnet-5-5");
            line["message"]["usage"] =
                json!({"input_tokens":1000,"output_tokens":output,"cache_read_input_tokens":0});
            line
        };
        let turn = json!({"type":"system","subtype":"turn_duration","durationMs":4000,"uuid":"t","timestamp":"2026-10-15T00:00:00Z"});
        // 同一則回覆串流寫了兩行（取最後一行），另一則回覆另外計。
        let all = events(&[reply("m1", 10), reply("m1", 100), reply("m2", 50), turn]);
        let cost = all.as_array().unwrap().last().unwrap()["cost"].as_f64();
        // (1000×2 + 100×10) / 1e6 + (1000×2 + 50×10) / 1e6
        assert_eq!(cost, Some(0.0055));
    }

    /// 一則有花費的回覆，時間是 `at`。
    fn priced_reply(id: &str, at: &str) -> Value {
        let mut line = assistant(json!([{"type":"text","text":"好"}]));
        line["message"]["id"] = json!(id);
        line["message"]["model"] = json!("claude-sonnet-5-5");
        line["message"]["usage"] =
            json!({"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":0});
        line["timestamp"] = json!(at);
        line
    }

    fn turn_duration(at: &str, fields: Value) -> Value {
        let mut line = json!({"type":"system","subtype":"turn_duration","uuid":"t","timestamp":at});
        for (key, value) in fields.as_object().unwrap() {
            line[key] = value.clone();
        }
        line
    }

    #[test]
    fn a_turn_paused_for_background_agents_ends_when_they_report() {
        // Claude Code 2.1.308 實際寫的樣子：停下來時還有 3 個子代理在跑（pendingBackgroundAgentCount），
        // 子代理回報（task-notification）後 CLI 自己接著做，沒有 pending 的那一筆才是真正做完。
        let mut prompt = user(json!("分析一下这个项目"));
        prompt["timestamp"] = json!("2026-10-23T00:53:53Z");
        let mut notification = user(json!(
            "<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n<summary>Agent \"Map\" finished</summary>\n</task-notification>"
        ));
        notification["timestamp"] = json!("2026-10-23T01:01:48Z");
        let all = events(&[
            prompt,
            priced_reply("m1", "2026-10-23T01:00:10Z"),
            turn_duration(
                "2026-10-23T01:00:16Z",
                json!({"durationMs":383_444,"messageCount":190,"pendingBackgroundAgentCount":3,"pendingWorkflowCount":0}),
            ),
            notification,
            priced_reply("m2", "2026-10-23T01:10:30Z"),
            turn_duration(
                "2026-10-23T01:10:34Z",
                json!({"durationMs":77_000,"messageCount":281}),
            ),
        ]);
        let kinds: Vec<&str> = all
            .as_array()
            .unwrap()
            .iter()
            .map(|event| event["kind"].as_str().unwrap())
            .collect();
        assert_eq!(
            kinds,
            ["user", "assistant", "pause", "notice", "assistant", "turn"]
        );
        let pause = &all[2];
        assert_eq!(pause["agents"], 3);
        assert!(pause.get("workflows").is_none());
        // 停下來那一段不結算：真正做完的那一輪帶上兩段的花費，用時從提問算到做完（16 分 41 秒）。
        let turn = &all[5];
        assert_eq!(turn["cost"].as_f64(), Some(0.0042));
        assert_eq!(turn["ms"], 1_001_000);
    }

    #[test]
    fn background_commands_run_until_they_report_or_get_stopped() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.jsonl");
        let write = |lines: &[Value]| {
            let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
            std::fs::write(&path, text).unwrap();
        };
        let start = |id: &str, command: &str, description: &str| {
            let mut line = tool(
                id,
                "Bash",
                json!({"command":command,"description":description,"run_in_background":true}),
            );
            line["timestamp"] = json!("2026-10-25T09:00:00Z");
            line
        };
        let running = |id: &str, task: &str| {
            result(
                id,
                json!(format!("Command running in background with ID: {task}. Output is being written to: /tmp/claude-0/app/tasks/{task}.output. You will be notified when it completes.")),
                None,
                json!({"backgroundTaskId":task,"stdout":"","stderr":""}),
            )
        };
        let mut lines = vec![
            start("t1", "npm run dev\n# 開發伺服器", "开发服务器"),
            running("t1", "b1"),
            start("t2", "npm test", "跑测试"),
            running("t2", "b2"),
            // 一般（前景）的命令不算。
            tool("t3", "Bash", json!({"command":"ls"})),
            result("t3", json!("a\nb"), None, json!({"stdout":"a\nb"})),
        ];
        write(&lines);
        let found = backgrounds(&path);
        assert_eq!(
            found
                .iter()
                .map(|task| task.command.as_str())
                .collect::<Vec<_>>(),
            ["npm run dev", "npm test"]
        );
        assert_eq!(found[0].description.as_deref(), Some("开发服务器"));
        assert_eq!(
            found[0].started_at,
            parse_timestamp("2026-10-25T09:00:00Z").unwrap()
        );
        assert_eq!(
            found[0].output.as_deref(),
            Some(Path::new("/tmp/claude-0/app/tasks/b1.output"))
        );
        // 頁面拿到的欄位（輸出檔不送）。
        assert_eq!(
            serde_json::to_value(&found[0]).unwrap(),
            json!({"command":"npm run dev","description":"开发服务器","startedAt":found[0].started_at})
        );
        // 跑完的通知（佇列裡的那一筆）：b2 結束；監看的事件沒有狀態，不算。
        lines.push(json!({"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>b2</task-id>\n<status>completed</status>\n<summary>Background command \"跑测试\" completed (exit code 0)</summary>\n</task-notification>"}));
        lines.push(user(json!("<task-notification>\n<task-id>b1</task-id>\n<summary>Monitor event</summary>\n</task-notification>")));
        write(&lines);
        assert_eq!(
            backgrounds(&path)
                .iter()
                .map(|task| task.command.as_str())
                .collect::<Vec<_>>(),
            ["npm run dev"]
        );
        // 舊版的結果沒有 backgroundTaskId：從文字找；被 KillShell 結束的不算；被拒絕的不算。
        lines.push(start("t4", "tail -f log", "看日志"));
        lines.push(result(
            "t4",
            json!("Command running in background with ID: b4. Output is being written to: /tmp/x/b4.output"),
            None,
            json!({}),
        ));
        lines.push(start("t5", "sleep 100", ""));
        lines.push(running("t5", "b5"));
        lines.push(tool("k1", "KillShell", json!({"shell_id":"b5"})));
        lines.push(start("t6", "rm -rf /", "危险"));
        lines.push(result(
            "t6",
            json!("Permission denied"),
            Some(true),
            json!(null),
        ));
        write(&lines);
        let found = backgrounds(&path);
        assert_eq!(
            found
                .iter()
                .map(|task| task.command.as_str())
                .collect::<Vec<_>>(),
            ["npm run dev", "tail -f log"]
        );
        assert_eq!(
            found[1].output.as_deref(),
            Some(Path::new("/tmp/x/b4.output"))
        );
        assert!(backgrounds(&directory.path().join("missing.jsonl")).is_empty());
    }

    #[test]
    fn message_copies_do_not_count_as_another_background_command() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.jsonl");
        let mut start = tool(
            "t1",
            "Bash",
            json!({"command":"tap-code update","description":"执行部署更新","run_in_background":true}),
        );
        start["timestamp"] = json!("2026-10-27T09:16:27Z");
        let running = result(
            "t1",
            json!("Command running in background with ID: b1. Output is being written to: /tmp/x/b1.output"),
            None,
            json!({"backgroundTaskId":"b1"}),
        );
        // Claude Code 2.1.310 另外寫的訊息副本：沒有時間、沒有 uuid，內容跟原本那一行一樣。
        let blob = |line: &Value| json!({"type":"api-request-blob","sessionId":"s","hash":"h","message":line["message"]});
        let lines = [start.clone(), blob(&start), running.clone(), blob(&running)];
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(&path, text).unwrap();
        let found = backgrounds(&path);
        assert_eq!(found.len(), 1);
        assert_eq!(
            found[0].started_at,
            parse_timestamp("2026-10-27T09:16:27Z").unwrap()
        );
    }

    #[test]
    fn the_tail_tells_whether_the_cli_is_waiting_for_subagents() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.jsonl");
        let write = |lines: &[Value]| {
            let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
            std::fs::write(&path, text).unwrap();
        };
        let pause = turn_duration(
            "2026-10-23T06:55:53Z",
            json!({"durationMs":2_000,"pendingBackgroundAgentCount":1,"pendingWorkflowCount":0}),
        );
        // 2.1.308 停下來之後還會寫這些（一輪的提示、模式、離開時的摘要）：都不算接著做。
        let after = [
            json!({"type":"last-prompt","lastPrompt":"x","sessionId":"s"}),
            json!({"type":"permission-mode","permissionMode":"auto","sessionId":"s"}),
            json!({"type":"system","subtype":"away_summary","content":"…","timestamp":"2026-10-23T06:59:00Z"}),
        ];
        let mut lines = vec![
            user(json!("开始")),
            priced_reply("m1", "2026-10-23T06:55:50Z"),
            pause,
        ];
        lines.extend(after.iter().cloned());
        write(&lines);
        assert_eq!(
            paused(&path),
            Some(Paused {
                agents: 1,
                workflows: 0
            })
        );
        // 子代理的紀錄行（isSidechain）不算。
        let mut sidechain = assistant(json!([{"type":"text","text":"子代理在做"}]));
        sidechain["isSidechain"] = json!(true);
        lines.push(sidechain);
        write(&lines);
        assert!(paused(&path).is_some());
        // 子代理回報、CLI 接著做：不再是停著。
        lines.push(user(json!(
            "<task-notification>\n<status>completed</status>\n</task-notification>"
        )));
        write(&lines);
        assert_eq!(paused(&path), None);
        // 接著做完、沒有 pending：做完了。
        lines.push(turn_duration(
            "2026-10-23T06:57:53Z",
            json!({"durationMs":1_000}),
        ));
        write(&lines);
        assert_eq!(paused(&path), None);
        // 只剩背景的 Workflow 也算停著。
        lines.push(turn_duration(
            "2026-10-23T07:00:00Z",
            json!({"durationMs":1_000,"pendingWorkflowCount":2}),
        ));
        write(&lines);
        assert_eq!(paused(&path).map(|paused| paused.workflows), Some(2));
        assert_eq!(paused(&directory.path().join("missing.jsonl")), None);
    }

    #[test]
    fn a_turn_read_in_pieces_still_counts_the_whole_round() {
        // 頁面跟著讀新寫進來的一段（Window::After）：一輪結束的那一段只有最後的回覆，前面的回覆、
        // 提問與停下來等子代理都在之前的讀取裡。收尾列照樣帶上整輪的花費與從提問算起的用時。
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("session.jsonl");
        let append = |lines: &[Value]| {
            let mut file = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
                .unwrap();
            for line in lines {
                use std::io::Write as _;
                writeln!(file, "{line}").unwrap();
            }
        };
        let mut prompt = user(json!("分析一下"));
        prompt["timestamp"] = json!("2026-10-23T00:53:53Z");
        append(&[
            prompt,
            priced_reply("m1", "2026-10-23T01:00:10Z"),
            turn_duration(
                "2026-10-23T01:00:16Z",
                json!({"durationMs":383_444,"pendingBackgroundAgentCount":3}),
            ),
        ]);
        let first = read(&path, Window::Tail, &Limits::default(), None).unwrap();
        let mut notification = user(json!(
            "<task-notification>\n<status>completed</status>\n</task-notification>"
        ));
        notification["timestamp"] = json!("2026-10-23T01:01:48Z");
        append(&[
            notification,
            priced_reply("m2", "2026-10-23T01:10:30Z"),
            turn_duration("2026-10-23T01:10:34Z", json!({"durationMs":77_000})),
        ]);
        let next = read(&path, Window::After(first.cursor), &Limits::default(), None).unwrap();
        let turn = serde_json::to_value(&next.events)
            .unwrap()
            .as_array()
            .unwrap()
            .iter()
            .find(|event| event["kind"] == "turn")
            .cloned()
            .unwrap();
        assert_eq!(turn["cost"].as_f64(), Some(0.0042));
        assert_eq!(turn["ms"], 1_001_000);
        // 預讀的那一段不再送一次。
        assert_eq!(
            serde_json::to_value(&next.events)
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            3
        );
    }

    /// 各種結束法的幾輪，每一行的時間都不同（第幾秒）：沒寫結束的兩輪（SDK 跑的，第二輪是「配图说明一下」）、
    /// 寫下結束的、停下來等子代理之後又問的、工作中插話的、接著斜杠命令的，最後一輪尚未結束。
    fn rounds_of_every_kind() -> Vec<Value> {
        let at = |mut line: Value, second: u64| {
            line["timestamp"] = json!(format!(
                "2026-10-15T01:{:02}:{:02}Z",
                second / 60,
                second % 60
            ));
            line
        };
        let ask = |text: &str, second| at(user(json!(text)), second);
        let reply = |id: &str, second| at(priced_reply(id, T), second);
        let snapshot = json!({"type":"file-history-snapshot","messageId":"x","snapshot":{}});
        vec![
            snapshot.clone(),
            ask("第一问", 1),
            at(tool("t1", "Bash", json!({"command":"ls"})), 5),
            at(result("t1", json!("ok"), None, json!({})), 6),
            reply("m1", 30),
            ask("配图说明一下", 60),
            reply("m2", 90),
            reply("m3", 95),
            ask("写好结束的一轮", 120),
            reply("m4", 150),
            turn_duration(
                "2026-10-15T01:02:31Z",
                json!({"durationMs":31_000,"messageCount":4}),
            ),
            snapshot,
            ask("跑子代理", 180),
            reply("m5", 200),
            turn_duration(
                "2026-10-15T01:03:21Z",
                json!({"durationMs":21_000,"pendingBackgroundAgentCount":1}),
            ),
            at(
                user(json!(
                    "<task-notification>\n<status>completed</status>\n</task-notification>"
                )),
                230,
            ),
            reply("m6", 240),
            ask("再问一次", 260),
            at(tool("t2", "Bash", json!({"command":"cargo test"})), 265),
            at(
                user(
                    json!([{"type":"tool_result","tool_use_id":"t2","content":"ok"},{"type":"text","text":"顺便检查日志"}]),
                ),
                270,
            ),
            reply("m7", 300),
            ask("<command-name>/cost</command-name>", 320),
            ask(
                "<local-command-stdout>Total cost: $0.01</local-command-stdout>",
                321,
            ),
            ask("最后一问", 340),
            reply("m8", 360),
        ]
    }

    /// 比對用：你的提問、斜杠命令與一輪結束。`loose` 時寫下結束的那一輪（帶 messageCount）只比時間與則數：
    /// 初始視窗、往前分頁從一輪中間開始讀時，它的花費照舊只算視窗裡的。
    fn rounds(events: &[Event], loose: bool) -> Vec<Value> {
        events
            .iter()
            .filter(|event| {
                matches!(
                    event,
                    Event::User { .. } | Event::Command { .. } | Event::Turn { .. }
                )
            })
            .map(|event| {
                let value = serde_json::to_value(event).unwrap();
                match event {
                    Event::Turn {
                        messages: Some(_), ..
                    } if loose => {
                        json!({"kind":"turn","at":value["at"],"messages":value["messages"]})
                    }
                    _ => value,
                }
            })
            .collect()
    }

    #[test]
    fn every_way_of_reading_gives_the_same_rounds_and_ends() {
        let lines: Vec<String> = rounds_of_every_kind()
            .iter()
            .map(|line| format!("{line}\n"))
            .collect();
        let directory = tempfile::tempdir().unwrap();
        let roomy = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let whole_path = directory.path().join("whole.jsonl");
        fs::write(&whole_path, lines.concat()).unwrap();
        let whole = read(&whole_path, Window::Tail, &roomy, None).unwrap();
        assert_eq!(whole.start, 0);
        let expected = rounds(&whole.events, false);
        let kinds: Vec<&str> = expected
            .iter()
            .map(|event| event["kind"].as_str().unwrap())
            .collect();
        // 沒寫結束的兩輪、等子代理之後又問的一輪、接著斜杠命令的一輪都補上結束；工作中插的話與命令之後
        // 沒有回覆的那一輪不補。
        assert_eq!(
            kinds,
            [
                "user", "turn", "user", "turn", "user", "turn", "user", "turn", "user", "user",
                "turn", "command", "user"
            ]
        );
        assert_eq!(expected[1]["ms"], 29_000);
        assert_eq!(expected[3]["ms"], 35_000);
        assert_eq!(expected[3]["cost"].as_f64(), Some(0.0042));
        assert_eq!(expected[7]["ms"], 60_000);

        // 照游標往後讀：CLI 一次寫一行、兩行、三行，頁面每次接著讀新寫進來的一段。
        for step in 1..=3 {
            let path = directory.path().join(format!("after-{step}.jsonl"));
            fs::write(&path, "").unwrap();
            let mut events = Vec::new();
            let mut cursor = None;
            for chunk in lines.chunks(step) {
                let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
                std::io::Write::write_all(&mut file, chunk.concat().as_bytes()).unwrap();
                let window = cursor.map_or(Window::Tail, Window::After);
                let page = read(&path, window, &roomy, None).unwrap();
                assert!(!page.reset);
                events.extend(page.events);
                cursor = Some(page.cursor);
            }
            assert_eq!(rounds(&events, false), expected, "一次寫 {step} 行");
        }

        // 往前分頁：最新的一段之後一頁一頁往前接。視窗大小照每一行的行首試一遍，分頁的地方落在每一種位置
        // （剛好在提問那一行、一輪中間、一輪結束之後）。
        let size = lines.concat().len() as u64;
        let mut offset = 0u64;
        let mut sizes = Vec::new();
        for line in &lines {
            offset += line.len() as u64;
            sizes.push(size - offset + 1);
            sizes.push(line.len() as u64);
        }
        let loose = rounds(&whole.events, true);
        for window in sizes.into_iter().filter(|&window| window > 0) {
            let limits = Limits { window, ..roomy };
            let mut page = read(&whole_path, Window::Tail, &limits, None).unwrap();
            let mut pages = vec![page.events.clone()];
            while page.start > 0 {
                page = read(&whole_path, Window::Before(page.start), &limits, None).unwrap();
                pages.push(page.events.clone());
            }
            let events: Vec<Event> = pages.into_iter().rev().flatten().collect();
            assert_eq!(rounds(&events, true), loose, "視窗 {window} 位元組");
        }
    }

    #[test]
    fn a_long_round_is_read_back_only_from_its_tail_and_its_prompt() {
        // 上一輪比往前補讀的上限還長（工具結果有 5 MiB）：只讀它的尾巴，提問那一行另外讀，補上的結束跟
        // 整段讀的一樣（用時從提問算起；花費只算尾巴裡的回覆，這一輪的回覆都在尾巴裡）。
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("long.jsonl");
        let mut prompt = user(json!("截一张大图"));
        prompt["timestamp"] = json!("2026-10-15T01:00:00Z");
        let mut shot = result("t1", json!("x".repeat(5 * 1024 * 1024)), None, json!({}));
        shot["timestamp"] = json!("2026-10-15T01:00:10Z");
        let mut next = user(json!("再截一张"));
        next["timestamp"] = json!("2026-10-15T01:01:00Z");
        let first: String = [prompt, shot, priced_reply("m1", "2026-10-15T01:00:40Z")]
            .iter()
            .map(|line| format!("{line}\n"))
            .collect();
        let roomy = Limits {
            window: 16 << 20,
            catch_up: 16 << 20,
            line: 8 << 20,
        };
        fs::write(&path, format!("{first}{next}\n")).unwrap();
        let whole = read(&path, Window::Tail, &roomy, None).unwrap();
        let after = read(&path, Window::After(first.len() as u64), &roomy, None).unwrap();
        assert!(first.len() as u64 > LOOKBACK);
        let turn = |events: &[Event]| {
            rounds(events, false)
                .into_iter()
                .find(|event| event["kind"] == "turn")
        };
        let ended = turn(&after.events).unwrap();
        assert_eq!(ended["ms"], 40_000);
        assert_eq!(ended["cost"].as_f64(), Some(0.0021));
        assert_eq!(Some(ended), turn(&whole.events));
    }

    #[test]
    fn asking_again_while_a_workflow_runs_closes_the_paused_turn() {
        let mut first = user(json!("先跑一遍"));
        first["timestamp"] = json!("2026-10-23T02:00:00Z");
        let mut second = user(json!("顺便看看这个"));
        second["timestamp"] = json!("2026-10-23T02:05:00Z");
        let all = events(&[
            first,
            priced_reply("m1", "2026-10-23T02:01:00Z"),
            turn_duration(
                "2026-10-23T02:01:05Z",
                json!({"durationMs":65_000,"pendingWorkflowCount":1}),
            ),
            second,
        ]);
        let kinds: Vec<&str> = all
            .as_array()
            .unwrap()
            .iter()
            .map(|event| event["kind"].as_str().unwrap())
            .collect();
        // 你接著問了：等 Workflow 的那一輪收在這裡，花費沒有被丟掉。
        assert_eq!(kinds, ["user", "assistant", "pause", "turn", "user"]);
        assert_eq!(all[2]["workflows"], 1);
        assert_eq!(all[3]["cost"].as_f64(), Some(0.0021));
    }

    #[test]
    fn uploaded_images_in_a_prompt_become_thumbnails() {
        // 輸入卡送出的字：@路徑在前面；路徑不留在文字裡，算成縮圖（排在貼上的圖後面）。
        assert_eq!(
            events(&[
                user(json!("@.tap-code/uploads/shot-ab12cd.png \n这里间距不对")),
                user(json!([
                    {"type":"text","text":"对照 @.tap-code/uploads/a-1.jpeg @.tap-code/uploads/notes-2.txt"},
                    {"type":"image","source":{"type":"base64","data":"AAAA"}}
                ])),
                user(json!("@.tap-code/uploads/only-3.webp")),
            ]),
            json!([
                {"kind":"user","uuid":"u1","at":AT,"text":"这里间距不对","images":1},
                {"kind":"user","uuid":"u1","at":AT,"text":"对照 @.tap-code/uploads/notes-2.txt","images":2},
                {"kind":"user","uuid":"u1","at":AT,"text":"","images":1},
            ])
        );
    }

    #[test]
    fn turn_carries_the_tokens_of_its_replies() {
        let reply = |id: &str, model: &str, usage: Value| {
            let mut line = assistant(json!([{"type":"text","text":"好"}]));
            line["message"]["id"] = json!(id);
            line["message"]["model"] = json!(model);
            line["message"]["usage"] = usage;
            line
        };
        let turn = json!({"type":"system","subtype":"turn_duration","durationMs":4000,"uuid":"t","timestamp":"2026-10-15T00:00:00Z"});
        let first = json!({"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":3000,"cache_creation_input_tokens":200});
        let last = json!({"input_tokens":1000,"output_tokens":100,"cache_read_input_tokens":3000,"cache_creation_input_tokens":200});
        let other = json!({"input_tokens":10,"output_tokens":50,"cache_read_input_tokens":5000});
        // 同一則回覆串流寫了兩行（取最後一行），另一則回覆另外計；費用依類別拆開再加總。
        let all = events(&[
            reply("m1", "claude-sonnet-5-5", first),
            reply("m1", "claude-sonnet-5-5", last.clone()),
            reply("m2", "claude-sonnet-5-5", other),
            turn.clone(),
        ]);
        let ended = all.as_array().unwrap().last().unwrap();
        assert_eq!(ended["cost"].as_f64(), Some(0.00482));
        assert_eq!(
            ended["tokens"],
            json!({
                "input":1010,"output":150,"cacheRead":8000,"cacheWrite":200,"replies":2,
                "costs":{"input":0.00202,"output":0.0015,"cacheRead":0.0008,"cacheWrite":0.0005}
            })
        );
        // 有回覆查不到價格：token 照給，費用與拆開的費用都省略。
        let all = events(&[
            reply("m1", "claude-sonnet-5-5", last),
            reply(
                "m3",
                "mystery-model",
                json!({"input_tokens":5,"output_tokens":5}),
            ),
            turn,
        ]);
        let ended = all.as_array().unwrap().last().unwrap();
        assert_eq!(ended["cost"], Value::Null);
        assert_eq!(
            ended["tokens"],
            json!({"input":1005,"output":105,"cacheRead":3000,"cacheWrite":200,"replies":2})
        );
    }

    #[test]
    fn cli_directories_and_the_one_of_a_line_come_from_the_transcript() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("t.jsonl");
        let lines = [
            json!({"type":"user","uuid":"u1","cwd":"/p","message":{"content":"hi"}}),
            json!({"type":"assistant","uuid":"a1","cwd":"/p/web","message":{"content":[]}}),
            json!({"type":"assistant","uuid":"a2","cwd":"/p","message":{"content":[]}}),
        ];
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(&path, text).unwrap();
        assert_eq!(cwd_of(&path, "a1"), Some(PathBuf::from("/p/web")));
        assert_eq!(cwd_of(&path, "nope"), None);
        // 最近的在前、不重複。
        assert_eq!(cwds(&path), [PathBuf::from("/p"), PathBuf::from("/p/web")]);
    }

    #[test]
    fn turn_carries_the_output_speed_of_its_requests() {
        let request = |id: &str, time: &str| json!({"type":"api-request","id":id,"timestamp":time,"sessionId":"s"});
        let reply = |id: &str, request: &str, time: &str, output: u64| {
            let mut line = assistant(json!([{"type":"text","text":"好"}]));
            line["message"]["id"] = json!(id);
            line["message"]["model"] = json!("claude-sonnet-5-5");
            line["message"]["usage"] = json!({"input_tokens":10,"output_tokens":output});
            line["requestRef"] = json!(request);
            line["timestamp"] = json!(time);
            line
        };
        let turn = json!({"type":"system","subtype":"turn_duration","durationMs":9000,"uuid":"t","timestamp":"2026-10-15T00:00:09Z"});
        let all = events(&[
            // 第一個請求 2 秒、串流的兩段取最後的輸出 300；第二個 4 秒輸出 500；太短的不算。
            request("r1", "2026-10-15T00:00:00Z"),
            reply("m1", "r1", "2026-10-15T00:00:01Z", 100),
            reply("m1", "r1", "2026-10-15T00:00:02Z", 300),
            request("r2", "2026-10-15T00:00:03Z"),
            reply("m2", "r2", "2026-10-15T00:00:07Z", 500),
            request("r3", "2026-10-15T00:00:08Z"),
            reply("m3", "r3", "2026-10-15T00:00:08.200Z", 20),
            turn,
        ]);
        let tps = all.as_array().unwrap().last().unwrap()["tps"].as_f64();
        // (300 + 500) / (2 + 4) 秒
        assert_eq!(tps, Some(133.0));
    }

    #[test]
    fn rounds_without_a_written_end_get_one_when_the_next_prompt_arrives() {
        let at = |mut line: Value, time: &str| {
            line["timestamp"] = json!(time);
            line
        };
        let mut reply = assistant(json!([{"type":"text","text":"答好了"}]));
        reply["message"]["id"] = json!("m1");
        reply["message"]["model"] = json!("claude-sonnet-5-5");
        reply["message"]["usage"] =
            json!({"input_tokens":1000,"output_tokens":100,"cache_read_input_tokens":0});
        // codeg 這類 SDK 跑的對話：答完了沒有 turn_duration，下一則提問來時補上這一輪的結束。
        let all = events(&[
            at(user(json!("第一问")), "2026-10-15T00:00:00Z"),
            at(reply, "2026-10-15T00:00:30Z"),
            at(user(json!("第二问")), "2026-10-15T00:01:00Z"),
        ]);
        let kinds = all
            .as_array()
            .unwrap()
            .iter()
            .map(|event| event["kind"].as_str().unwrap_or_default().to_string())
            .collect::<Vec<_>>();
        assert_eq!(kinds, ["user", "assistant", "turn", "user"]);
        assert_eq!(all[2]["ms"], 30_000);
        assert!(all[2]["cost"].as_f64().is_some());
        // 工具還在跑時送進來的話（SDK 放在工具結果後面）不算答完，不補。
        let tool = assistant(
            json!([{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]),
        );
        let steer = user(
            json!([{"type":"tool_result","tool_use_id":"t1","content":"ok"},{"type":"text","text":"顺便看一下"}]),
        );
        let all = events(&[user(json!("跑一下")), tool, steer]);
        assert!(all
            .as_array()
            .unwrap()
            .iter()
            .all(|event| event["kind"] != "turn"));
        // 有寫結束的不重複補。
        let written = json!({"type":"system","subtype":"turn_duration","durationMs":4000,"uuid":"t","timestamp":"2026-10-15T00:00:40Z"});
        let all = events(&[
            user(json!("问")),
            assistant(json!([{"type":"text","text":"好"}])),
            written,
            user(json!("再问")),
        ]);
        let turns = all
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] == "turn");
        assert_eq!(turns.count(), 1);
    }

    #[test]
    fn tool_results_are_shaped_per_tool() {
        let hunk = |old_start: u64, lines: Vec<String>| json!({"oldStart":old_start,"oldLines":100,"newStart":old_start,"newLines":100,"lines":lines});
        let first = (0..100)
            .map(|index| format!("-old{index}"))
            .chain((0..100).map(|index| format!("+new{index}")))
            .collect::<Vec<_>>();
        let second = (0..50)
            .map(|index| format!(" ctx{index}"))
            .chain((0..100).map(|index| format!("+add{index}")))
            .chain((0..50).map(|index| format!("-del{index}")))
            .collect::<Vec<_>>();
        let failure = format!("Exit code 1\n{}", "e".repeat(2000));
        let produced = events(&[
            tool("b1", "Bash", json!({"command":"cargo build"})),
            result(
                "b1",
                json!("ignored"),
                Some(false),
                json!({"stdout":"x".repeat(3500),"stderr":"\u{1b}[31mwarn\u{1b}[0m\n","interrupted":false}),
            ),
            result(
                "b2",
                json!(failure),
                Some(true),
                json!("Error: Exit code 1"),
            ),
            tool("e1", "Edit", json!({"file_path":"/work/app/a.rs"})),
            result(
                "e1",
                json!("The file has been updated."),
                None,
                json!({"filePath":"/work/app/a.rs","structuredPatch":[hunk(1, first.clone()), hunk(300, second.clone())]}),
            ),
            tool("w1", "Write", json!({"file_path":"/work/app/new.txt"})),
            result(
                "w1",
                json!("File created"),
                None,
                json!({"type":"create","filePath":"/work/app/new.txt","content":"第一行\r\n第二行\n","structuredPatch":[]}),
            ),
            tool("r2", "Read", json!({"file_path":"/work/app/logo.png"})),
            result(
                "r2",
                json!([{"type":"image","source":{"type":"base64","data":"AAAA"}}]),
                None,
                json!({"type":"image","file":{"base64":"AAAA"}}),
            ),
            result(
                "r3",
                json!("1\tfn main() {}\n<system-reminder>check</system-reminder>"),
                None,
                json!({"type":"text","file":{"filePath":"/work/app/src/main.rs","content":"fn main() {}"}}),
            ),
            tool("s1", "WebSearch", json!({"query":"q"})),
            result(
                "s1",
                json!([{"type":"text","text":"Found 3 results\n<system-reminder>x</system-reminder>"}]),
                None,
                json!({"query":"q","results":[]}),
            ),
            result(
                "u9",
                json!("output"),
                None,
                json!({"stdout":"\u{1b}[1mbuilt\u{1b}[0m","stderr":"","interrupted":false}),
            ),
        ]);
        let results = produced
            .as_array()
            .unwrap()
            .iter()
            .filter(|event| event["kind"] == "result")
            .collect::<Vec<_>>();
        assert_eq!(
            *results[0],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"b1","ok":true,"text":format!("…{}\nwarn", "x".repeat(2995))})
        );
        assert_eq!(
            *results[1],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"b2","ok":false,"text":format!("{}…", &failure[..1500])})
        );
        assert_eq!(
            *results[2],
            json!({
                "kind":"result","uuid":"r1","at":AT,"id":"e1","ok":true,
                "diff":[hunk(1, first), hunk(300, second[..100].to_vec())],
                "added":200,"removed":150,"truncated":true
            })
        );
        assert_eq!(
            *results[3],
            json!({
                "kind":"result","uuid":"r1","at":AT,"id":"w1","ok":true,
                "diff":[{"oldStart":0,"oldLines":0,"newStart":1,"newLines":2,"lines":["+第一行","+第二行"]}],
                "added":2,"removed":0
            })
        );
        assert_eq!(
            *results[4],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"r2","ok":true,"image":true,"images":1})
        );
        assert_eq!(
            *results[5],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"r3","ok":true})
        );
        assert_eq!(
            *results[6],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"s1","ok":true,"text":"Found 3 results"})
        );
        assert_eq!(
            *results[7],
            json!({"kind":"result","uuid":"r1","at":AT,"id":"u9","ok":true,"text":"built"})
        );
        assert_eq!(results.len(), 8);

        // 新建檔案超過 300 行時只保留開頭，增加行數仍以全文計算。
        let content = (0..450)
            .map(|index| format!("line{index}\n"))
            .collect::<String>();
        let big = events(&[result(
            "w2",
            json!("File created"),
            None,
            json!({"type":"create","content":content,"structuredPatch":[]}),
        )]);
        assert_eq!(big[0]["diff"][0]["lines"].as_array().unwrap().len(), 300);
        assert_eq!(big[0]["diff"][0]["newLines"], 450);
        assert_eq!(big[0]["added"], 450);
        assert_eq!(big[0]["truncated"], true);
    }

    #[test]
    fn task_tools_become_task_events_only() {
        assert_eq!(
            events(&[
                tool(
                    "t1",
                    "TaskCreate",
                    json!({"subject":"写测试","description":"补齐"})
                ),
                result(
                    "t1",
                    json!("Task #1 created"),
                    None,
                    json!({"task":{"id":"1","subject":"写测试"}})
                ),
                tool(
                    "t2",
                    "TaskUpdate",
                    json!({"taskId":"1","status":"completed"})
                ),
                result(
                    "t2",
                    json!("Updated"),
                    None,
                    json!({"success":true,"taskId":"1","updatedFields":["status"],"statusChange":{"from":"pending","to":"completed"}}),
                ),
                tool("t3", "TaskList", json!({})),
                result(
                    "t3",
                    json!("1 task"),
                    None,
                    json!({"tasks":[{"id":"1","subject":"写测试","status":"completed","blockedBy":[]}]}),
                ),
                tool(
                    "t4",
                    "TodoWrite",
                    json!({"todos":[{"content":"读代码","status":"completed","activeForm":"读代码中"},{"content":"改代码","status":"in_progress","activeForm":"改代码中"}]}),
                ),
                result(
                    "t4",
                    json!("ok"),
                    None,
                    json!({"oldTodos":[],"newTodos":[]})
                ),
                // 呼叫在更早的視窗時，依結果結構辨識，同樣不產生工具結果。
                result(
                    "t5",
                    json!("Updated"),
                    None,
                    json!({"success":true,"taskId":"2","updatedFields":["subject"]})
                ),
                result(
                    "t6",
                    json!("Task #3 created"),
                    None,
                    json!({"task":{"id":"3","subject":"发布"}})
                ),
            ]),
            json!([
                {"kind":"task","at":AT,"op":"create","id":"1","subject":"写测试"},
                {"kind":"task","at":AT,"op":"update","id":"1","status":"completed"},
                {"kind":"tasks","at":AT,"items":[{"id":"1","subject":"写测试","status":"completed"}]},
                {"kind":"tasks","at":AT,"items":[
                    {"id":"0","subject":"读代码","status":"completed"},
                    {"id":"1","subject":"改代码","status":"in_progress"}
                ]},
                {"kind":"task","at":AT,"op":"create","id":"3","subject":"发布"},
            ])
        );
    }

    #[test]
    fn images_in_a_message_sent_while_working_show_as_thumbnails() {
        let queued = |attachment: Value| json!({"type":"attachment","uuid":"q2","timestamp":T,"attachment":attachment});
        assert_eq!(
            events(&[
                // 從 Tap-Code 上傳、用 @路徑引用的圖：路徑不留在文字裡，跟你的訊息一樣數幾張。
                queued(
                    json!({"type":"queued_command","prompt":"@.tap-code/uploads/shot-ab12cd.jpg 不需要这样","commandMode":"prompt"})
                ),
                // 貼上的圖與只有一張圖、沒有字的。
                queued(json!({"type":"queued_command","prompt":[
                    {"type":"text","text":"看这张"},
                    {"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}}
                ]})),
                queued(json!({"type":"queued_command","prompt":"@.tap-code/uploads/only-3.webp"})),
            ]),
            json!([
                {"kind":"queued","uuid":"q2","at":AT,"text":"不需要这样","images":1},
                {"kind":"queued","uuid":"q2","at":AT,"text":"看这张","images":1},
                {"kind":"queued","uuid":"q2","at":AT,"text":"","images":1},
            ])
        );
    }

    #[test]
    fn system_metadata_and_queued_lines() {
        let queued = |attachment: Value| json!({"type":"attachment","uuid":"q1","timestamp":T,"attachment":attachment});
        let mut meta_queued =
            queued(json!({"type":"queued_command","prompt":"内部","commandMode":"prompt"}));
        meta_queued["isMeta"] = json!(true);
        assert_eq!(
            events(&[
                json!({"type":"ai-title","aiTitle":"修复登录","sessionId":"x"}),
                // 相同的標題與模式重複寫入時只送出一次。
                json!({"type":"ai-title","aiTitle":"修复登录","sessionId":"x"}),
                json!({"type":"summary","summary":"Old summary","leafUuid":"y"}),
                system("turn_duration", json!({"durationMs":1234,"messageCount":5})),
                system("compact_boundary", json!({"content":"Conversation compacted"})),
                system("api_error", json!({"error":{"message":"Overloaded","status":529,"formatted":"529 Overloaded"},"retryInMs":1500,"retryAttempt":1,"maxRetries":10})),
                system("api_error", json!({"error":{"error":{"error":{"message":"nested"}}}})),
                system("api_error", json!({"error":"socket hang up"})),
                system("api_error", json!({"error":{"message":"m".repeat(400)}})),
                system("away_summary", json!({"content":"回来了：完成两项"})),
                system("away_summary", json!({"content":"分析完了，下一步请你选。 (disable recaps in /config)"})),
                system("away_summary", json!({"content":" (disable recaps in /config)"})),
                system("informational", json!({"content":"Ran 3 hooks"})),
                system("model_refusal_fallback", json!({"content":"Switched model"})),
                system("model_refusal_no_fallback", json!({"content":"","level":"warning","originalModel":"claude-opus-5-5","apiRefusalCategory":"reasoning_extraction","apiRefusalExplanation":" Refused by the safety policy. "})),
                system("model_refusal_no_fallback", json!({"content":"","level":"warning"})),
                system("stop_hook_summary", json!({"hookCount":1})),
                user(json!("<task-notification>\n<task-id>abc</task-id>\n<tool-use-id>toolu_bg</tool-use-id>\n<status>completed</status>\n<summary>Background command \"npm test\" completed (exit code 0)</summary>\n</task-notification>\nRead the output file to retrieve the result: /tmp/x")),
                user(json!("<task-notification>\nBackground shell finished\n</task-notification>")),
                json!({"type":"cost-state","totalCostUSD":1.25,"totalLinesAdded":10,"totalLinesRemoved":2,"totalDuration":60000,"totalAPIDuration":1}),
                json!({"type":"permission-mode","permissionMode":"auto","sessionId":"x"}),
                json!({"type":"permission-mode","permissionMode":"auto","sessionId":"x"}),
                json!({"type":"permission-mode","permissionMode":"default","sessionId":"x"}),
                queued(json!({"type":"queued_command","prompt":"顺便更新 README","commandMode":"prompt"})),
                queued(json!({"type":"queued_command","prompt":[{"type":"text","text":"第一段"},{"type":"text","text":"第二段"}]})),
                queued(json!({"type":"queued_command","prompt":"同伴消息","isMeta":true})),
                meta_queued,
                queued(json!({"type":"queued_command","prompt":"<task-notification><summary>Agent finished</summary></task-notification>","commandMode":"task-notification"})),
                queued(json!({"type":"edited_text_file","filename":"x"})),
                // 給模型的說明、審批 hook 的決定與技能帶的工具權限：不在對話中顯示。
                queued(json!({"type":"auto_mode","steerOnly":true,"bypass":false})),
                queued(json!({"type":"hook_permission_decision","decision":"allow","toolUseID":"toolu_1","hookEvent":"PermissionRequest"})),
                queued(json!({"type":"task_status","taskId":"b1","taskType":"local_bash","status":"running"})),
                queued(json!({"type":"command_permissions","allowedTools":[]})),
                queued(json!({"type":"mcp_instructions_delta","addedNames":["plugin-authoring"],"addedBlocks":["## plugin-authoring\n…"],"removedNames":[]})),
                queued(json!({"type":"invoked_skills","skills":[{"name":"plugin-authoring","path":"bundled:plugin-authoring","content":"…"}]})),
                json!({"type":"last-prompt","lastPrompt":"x"}),
                json!({"type":"file-history-snapshot","snapshot":{}}),
            ]),
            json!([
                {"kind":"title","text":"修复登录"},
                {"kind":"title","text":"Old summary"},
                {"kind":"turn","at":AT,"ms":1234,"messages":5},
                {"kind":"compact","at":AT},
                {"kind":"error","at":AT,"text":"Overloaded","retryInMs":1500,"attempt":1,"max":10},
                {"kind":"error","at":AT,"text":"nested"},
                {"kind":"error","at":AT,"text":"socket hang up"},
                {"kind":"error","at":AT,"text":format!("{}…", "m".repeat(300))},
                {"kind":"recap","at":AT,"text":"回来了：完成两项"},
                {"kind":"recap","at":AT,"text":"分析完了，下一步请你选。"},
                {"kind":"notice","at":AT,"text":"Ran 3 hooks"},
                {"kind":"notice","at":AT,"text":"Switched model"},
                {"kind":"error","at":AT,"text":"模型拒绝回答：Refused by the safety policy."},
                {"kind":"error","at":AT,"text":"模型拒绝回答，未切换到其他模型"},
                {"kind":"notice","at":AT,"text":"Background command \"npm test\" completed (exit code 0)","tool":"toolu_bg"},
                {"kind":"notice","at":AT,"text":"Background shell finished"},
                {"kind":"cost","usd":1.25,"added":10,"removed":2,"ms":60000},
                {"kind":"mode","value":"auto"},
                {"kind":"mode","value":"default"},
                {"kind":"queued","uuid":"q1","at":AT,"text":"顺便更新 README"},
                {"kind":"queued","uuid":"q1","at":AT,"text":"第一段\n\n第二段"},
                {"kind":"notice","at":AT,"text":"Agent finished"},
            ])
        );
    }

    #[test]
    fn invalid_and_oversized_lines_are_skipped() {
        let mut parser = Parser::new(None);
        let mut out = Vec::new();
        parser.line(b"{not json", &mut out);
        parser.line(b"[1,2,3]", &mut out);
        parser.line(b"{\"type\":\"user\"}", &mut out);
        parser.line(b"{\"type\":\"mystery\",\"text\":\"x\"}", &mut out);
        assert!(out.is_empty());
    }

    fn prompt_line(index: usize) -> String {
        format!(
            "{}\n",
            json!({"type":"user","uuid":format!("u{index}"),"timestamp":T,"message":{"content":format!("prompt {index}")}})
        )
    }

    fn texts(page: &Page) -> Vec<String> {
        page.events
            .iter()
            .map(|event| match event {
                Event::User { text, .. } => text.clone(),
                other => panic!("unexpected {other:?}"),
            })
            .collect()
    }

    #[test]
    fn rewound_branches_are_hidden_and_reset_the_client() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("rewound.jsonl");
        let line = |value: Value| format!("{value}\n");
        let ask = |uuid: &str, parent: Option<&str>, text: &str| {
            line(
                json!({"type":"user","uuid":uuid,"parentUuid":parent,"timestamp":T,"message":{"role":"user","content":text}}),
            )
        };
        let answer = |uuid: &str, parent: &str, text: &str| {
            line(
                json!({"type":"assistant","uuid":uuid,"parentUuid":parent,"timestamp":T,"message":{"id":uuid,"role":"assistant","content":[{"type":"text","text":text}]}}),
            )
        };
        let mut content = [
            ask("a", None, "first"),
            answer("b", "a", "one"),
            ask("c", Some("b"), "second"),
            answer("d", "c", "two"),
        ]
        .concat();
        fs::write(&path, &content).unwrap();
        let roomy = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let shown = |page: &Page| {
            page.events
                .iter()
                .filter_map(|event| match event {
                    Event::User { text, .. } => Some(text.clone()),
                    Event::Assistant { text, .. } => Some(text.clone()),
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        let page = read(&path, Window::Tail, &roomy, None).unwrap();
        assert_eq!(shown(&page), ["first", "one", "second", "two"]);

        // 回退到「second」之前再問：前端手上的內容過時了，要重置，丟掉的分支不再出現。
        content.push_str(&ask("e", Some("b"), "again"));
        content.push_str(&answer("f", "e", "three"));
        fs::write(&path, &content).unwrap();
        let next = read(&path, Window::After(page.cursor), &roomy, None).unwrap();
        assert!(next.reset);
        assert_eq!(shown(&next), ["first", "one", "again", "three"]);
        // 重置之後的增量讀取照常。
        let later = read(&path, Window::After(next.cursor), &roomy, None).unwrap();
        assert!(!later.reset && later.events.is_empty());
    }

    #[test]
    fn older_pages_reach_the_wanted_number_of_prompts() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("conversation.jsonl");
        // 每一輪：你的訊息、一大段回覆；第 4 輪中途插入一則。一頁只裝得下一輪。
        let mut content = String::new();
        let mut starts = Vec::new();
        for index in 0..6 {
            starts.push(content.len() as u64);
            content.push_str(&prompt_line(index));
            let reply = json!({"type":"assistant","uuid":format!("a{index}"),"timestamp":T,"message":{"id":format!("a{index}"),"role":"assistant","content":[{"type":"text","text":"回".repeat(200)}]}});
            content.push_str(&format!("{reply}\n"));
            if index == 4 {
                let queued = json!({"type":"attachment","uuid":"q4","timestamp":T,"attachment":{"type":"queued_command","prompt":"顺便改一下","commandMode":"prompt"}});
                content.push_str(&format!("{queued}\n"));
            }
        }
        fs::write(&path, &content).unwrap();
        let limits = Limits {
            window: starts[1] - starts[0],
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let page = |wanted: usize, budget: u64| {
            read_prompts(
                |window| read(&path, window, &limits, None),
                starts[5],
                wanted,
                0,
                budget,
            )
            .unwrap()
        };
        let users = |page: &Page| {
            page.events
                .iter()
                .filter_map(|event| match event {
                    Event::User { text, .. } | Event::Queued { text, .. } => Some(text.clone()),
                    _ => None,
                })
                .collect::<Vec<_>>()
        };

        // 不指定則數就是一頁。
        let one = page(0, u64::MAX);
        assert_eq!((one.cursor, one.more), (starts[5], true));
        assert_eq!(users(&one), ["顺便改一下"]);
        // 插入的那則不算一輪：要三則提問讀到第 2 輪，事件照順序接起來。
        let three = page(3, u64::MAX);
        assert_eq!(
            (three.start, three.cursor, three.more),
            (starts[2], starts[5], true)
        );
        assert_eq!(
            users(&three),
            ["prompt 2", "prompt 3", "prompt 4", "顺便改一下"]
        );
        // 讀到開頭就停。
        let all = page(10, u64::MAX);
        assert_eq!((all.start, all.more), (0, false));
        assert_eq!(users(&all).len(), 6);
        // 超過一次讀取的上限就停，剩下的由前端再讀。
        let capped = page(10, starts[5] - starts[3]);
        assert_eq!((capped.start, capped.more), (starts[3], true));
    }

    #[test]
    fn windows_follow_complete_lines_and_cursors() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("conversation.jsonl");
        let lines = (0..4).map(prompt_line).collect::<Vec<_>>();
        let mut offsets = Vec::new();
        let mut total = 0u64;
        for line in &lines {
            offsets.push(total);
            total += line.len() as u64;
        }
        let end = total;
        let next = prompt_line(4);
        let mut content = lines.concat();
        content.push_str(&next[..20]);
        fs::write(&path, &content).unwrap();
        let size = content.len() as u64;
        let roomy = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 1 << 20,
        };
        let read = |window: Window, limits: &Limits| read(&path, window, limits, None).unwrap();

        // 初始視窗：只到最後一個完整行，寫到一半的行留待下次。
        let page = read(Window::Tail, &roomy);
        assert_eq!(
            (page.start, page.cursor, page.size, page.more, page.reset),
            (0, end, size, false, false)
        );
        assert_eq!(
            texts(&page),
            ["prompt 0", "prompt 1", "prompt 2", "prompt 3"]
        );

        // 視窗起點落在行中間時往後對齊；剛好在行首則不動。
        let page = read(
            Window::Tail,
            &Limits {
                window: size - offsets[2] - 3,
                ..roomy
            },
        );
        assert_eq!(
            (page.start, page.cursor, page.more),
            (offsets[3], end, true)
        );
        assert_eq!(texts(&page), ["prompt 3"]);
        let page = read(
            Window::Tail,
            &Limits {
                window: size - offsets[2],
                ..roomy
            },
        );
        assert_eq!(page.start, offsets[2]);
        assert_eq!(texts(&page), ["prompt 2", "prompt 3"]);
        // 視窗比最後一行還短：從該行行首開始，分頁才會前進。
        let page = read(Window::Tail, &Limits { window: 3, ..roomy });
        assert_eq!((page.start, page.cursor), (offsets[3], end));
        assert_eq!(texts(&page), ["prompt 3"]);

        // 往前分頁。
        let page = read(
            Window::Before(offsets[3]),
            &Limits {
                window: offsets[3] - offsets[1],
                ..roomy
            },
        );
        assert_eq!(
            (page.start, page.cursor, page.more),
            (offsets[1], offsets[3], true)
        );
        assert_eq!(texts(&page), ["prompt 1", "prompt 2"]);
        let page = read(Window::Before(offsets[1]), &roomy);
        assert_eq!((page.start, page.cursor, page.more), (0, offsets[1], false));
        assert_eq!(texts(&page), ["prompt 0"]);
        let page = read(Window::Before(0), &roomy);
        assert_eq!(
            (page.start, page.cursor, page.more, page.events.len()),
            (0, 0, false, 0)
        );
        let page = read(Window::Before(size + 100), &roomy);
        assert_eq!((page.start, page.cursor), (0, end));
        assert_eq!(texts(&page).len(), 4);

        // 增量讀取。
        let page = read(Window::After(offsets[2]), &roomy);
        assert_eq!(
            (page.start, page.cursor, page.reset, page.more),
            (offsets[2], end, false, true)
        );
        assert_eq!(texts(&page), ["prompt 2", "prompt 3"]);
        let page = read(Window::After(end), &roomy);
        assert_eq!((page.start, page.cursor, page.events.len()), (end, end, 0));
        // 游標超過檔案大小（檔案被換過）或落後太多：回傳最新視窗並要求重置。
        let page = read(Window::After(size + 1), &roomy);
        assert_eq!((page.start, page.cursor, page.reset), (0, end, true));
        assert_eq!(texts(&page).len(), 4);
        let page = read(
            Window::After(0),
            &Limits {
                catch_up: end - 1,
                ..roomy
            },
        );
        assert!(page.reset);

        // 補完最後一行後，增量讀到新的一行。
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        std::io::Write::write_all(&mut file, next[20..].as_bytes()).unwrap();
        let page = read(Window::After(end), &roomy);
        assert_eq!((page.start, page.cursor), (end, end + next.len() as u64));
        assert_eq!(texts(&page), ["prompt 4"]);
    }

    #[test]
    fn oversized_and_invalid_lines_in_files_are_skipped() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("conversation.jsonl");
        let huge = format!(
            "{}\n",
            json!({"type":"user","timestamp":T,"message":{"content":"y".repeat(1000)}})
        );
        fs::write(
            &path,
            [
                prompt_line(0),
                "{not json\n".into(),
                "\n".into(),
                huge,
                prompt_line(1),
            ]
            .concat(),
        )
        .unwrap();
        let limits = Limits {
            window: 1 << 20,
            catch_up: 1 << 20,
            line: 300,
        };
        let page = read(&path, Window::Tail, &limits, None).unwrap();
        assert_eq!(texts(&page), ["prompt 0", "prompt 1"]);
    }

    #[test]
    fn marks_tool_accompanying_text_as_commentary_and_handback_as_final() {
        let mut split_text = assistant(json!([{"type":"text","text":"先读取配置"}]));
        split_text["message"]["stop_reason"] = json!("tool_use");
        let handback = assistant(json!([
            {"type":"tool_use","id":"hb1","name":"SubagentHandback","input":{"message":"子代理结论"}}
        ]));
        let mut plain_final = assistant(json!([{"type":"text","text":"最终答复"}]));
        plain_final["message"]["stop_reason"] = json!("end_turn");

        let all = events(&[user(json!("帮我查一下")), split_text, handback, plain_final]);
        let replies: Vec<_> = all
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["kind"] == "assistant")
            .map(|e| (e["text"].as_str(), e.get("phase").and_then(|v| v.as_str())))
            .collect();
        assert_eq!(
            replies,
            [
                (Some("先读取配置"), Some("commentary")),
                (Some("子代理结论"), Some("final")),
                (Some("最终答复"), None),
            ]
        );

        // 僅有 commentary 旁白就遇到下一則提問時，不誤判上一輪已答完而補收尾列。
        let mut only_commentary = assistant(json!([{"type":"text","text":"正在检查"}]));
        only_commentary["message"]["stop_reason"] = json!("tool_use");
        let interrupted = events(&[
            user(json!("问题一")),
            only_commentary,
            user(json!("问题二")),
        ]);
        assert!(!interrupted
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["kind"] == "turn"));
    }

    #[test]
    fn scheduled_task_fire_becomes_notice_without_duplicating_prompt() {
        let with_content = json!({
            "type": "system",
            "subtype": "scheduled_task_fire",
            "content": "\u{1b}[2mScheduled task t1 fired (*/5 * * * *)\u{1b}[0m",
            "cron": "*/5 * * * *",
            "prompt": "检查构建状态并汇报",
            "taskId": "task1234",
            "isMeta": false,
            "isSidechain": false,
            "timestamp": T,
            "version": "2.1.321",
        });
        let without_content = json!({
            "type": "system",
            "subtype": "scheduled_task_fire",
            "content": "",
            "cron": "every 10 minutes",
            "prompt": "检查队列",
            "taskId": "task5678",
            "isMeta": false,
            "isSidechain": false,
            "timestamp": T,
            "version": "2.1.321",
        });
        assert_eq!(
            events(&[with_content, without_content]),
            json!([
                {"kind": "notice", "at": AT, "text": "Scheduled task t1 fired (*/5 * * * *)"},
                {"kind": "notice", "at": AT, "text": "定时任务已触发（every 10 minutes）"},
            ])
        );
    }

    #[test]
    fn compact_summary_handles_real_2_1_321_attachment_chain_boilerplate_and_unfinished_tail() {
        use crate::harness::{
            claude::Claude,
            compact::{CompactCache, ScanLimits, SUMMARY_MAX_CHARS},
            CompactSummaryStatus, Harness,
        };

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("session.jsonl");

        // 1. 檔案不存在與只有 compact_boundary + 後續普通提問時回傳 NotFound，不拿邊界或一般訊息充當摘要；
        //    若檔尾最後一筆完整事件就是剛寫入的 compact_boundary（摘要尚未寫出），回傳 Unreadable。
        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::NotFound
        );
        let boundary_at_tail = format!(
            "{}\n",
            json!({"type":"system","subtype":"compact_boundary","uuid":"b0","timestamp":"2026-12-06T01:00:00Z","compactMetadata":{"postTokens":4000}})
        );
        fs::write(&path, &boundary_at_tail).unwrap();
        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        let boundary_then_user = format!(
            "{}{}\n",
            boundary_at_tail,
            json!({"type":"user","uuid":"u0","parentUuid":"b0","timestamp":"2026-12-06T01:00:05Z","message":{"role":"user","content":"普通提问"}}),
        );
        fs::write(&path, &boundary_then_user).unwrap();
        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::NotFound
        );

        // 2. 照 Claude Code 2.1.321 真實結構合成樣本：
        //    - 含舊摘要、compact_boundary（帶 logicalParentUuid 與 preservedMessages.allUuids）、
        //    - 摘要正文包含 CLI 固定開場白、<tools-used-before-summary>、Summary:、結尾逐字稿路徑與無須再問使用者的續接指示、
        //    - 壓縮後緊接 attachment 鏈（model、environment、skill_listing、compact_file_reference）與 system/informational、
        //    - 含 turnPosition、promptId、超長 api-request-blob 行、回退捨棄分支、斜杠命令、turn_duration，
        //    - 尾端附帶普通未寫完對話半行（應安全跳過）。
        let t_old = "2026-12-06T02:00:00.000Z";
        let t_new = "2026-12-06T03:30:00.500Z";
        let expected_at = parse_timestamp(t_new).unwrap();
        let real_shaped_summary = concat!(
            "This session is being continued from a previous conversation that ran out of context. ",
            "The summary below covers the earlier portion of the conversation.\n\n",
            "<tools-used-before-summary>Agent, Bash, Edit, Read, Write</tools-used-before-summary>\n",
            "Summary:\n",
            "1. Primary Request and Intent:\n   已完成阶段一与二，正在准备阶段三验收。\n\n",
            "If you need specific details from before compaction (like exact code snippets, error messages, or content you generated), ",
            "read the full transcript at: /root/.claude/projects/-srv-projects-demo/fd468822-1111-4222-8333-444455556666.jsonl\n",
            "Continue the conversation from where it left off without asking the user any further questions. ",
            "Resume directly — do not acknowledge the summary, do not recap what was happening, do not preface with \"I'll continue\" or similar. ",
            "Pick up the last task as if the break never happened.\n\n",
            "The messages after this summary are the most recent messages from before compaction, kept verbatim. ",
            "The summary was written without seeing them, so something it says has not happened yet may already have happened in them."
        );
        let records = [
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-1","timestamp":t_old,"message":{"role":"user","content":"旧的压缩摘要"}}),
            json!({"type":"user","uuid":"u-old","parentUuid":"sum-1","timestamp":"2026-12-06T02:10:00Z","message":{"role":"user","content":"旧摘要后的提问"}}),
            json!({
                "type":"system",
                "subtype":"compact_boundary",
                "uuid":"cb-2",
                "parentUuid":null,
                "logicalParentUuid":"u-old",
                "timestamp":"2026-12-06T03:30:00.504Z",
                "compactMetadata":{
                    "trigger":"auto",
                    "preTokens":180000,
                    "postTokens":12000,
                    "preservedMessages":{"anchorUuid":"sum-2","allUuids":["replayed-u0"]}
                }
            }),
            json!({
                "type":"user",
                "isCompactSummary":true,
                "isVisibleInTranscriptOnly":true,
                "isSidechain":false,
                "uuid":"sum-2",
                "parentUuid":"cb-2",
                "promptId":"p-418",
                "turnPosition":{"promptIndex":418,"turnIndex":0},
                "timestamp":t_new,
                "message":{"role":"user","content":real_shaped_summary}
            }),
            // 舊版保留訊息重播（在 preservedMessages.allUuids 內）：不計入後續新輪數。
            json!({"type":"user","uuid":"replayed-u0","parentUuid":"sum-2","timestamp":"2026-12-06T03:30:00.600Z","message":{"role":"user","content":"重播的压前提问"}}),
            // 2.1.321 壓縮後的 attachment 串與 system/informational，全部帶 uuid 與 parentUuid 串在鏈上。
            json!({"type":"attachment","uuid":"att-model","parentUuid":"replayed-u0","timestamp":"2026-12-06T03:30:01Z","attachment":{"type":"model","model":"claude-opus-4-6"}}),
            json!({"type":"attachment","uuid":"att-env","parentUuid":"att-model","timestamp":"2026-12-06T03:30:01Z","attachment":{"type":"environment"}}),
            json!({"type":"attachment","uuid":"att-ref","parentUuid":"att-env","timestamp":"2026-12-06T03:30:01Z","attachment":{"type":"compact_file_reference"}}),
            json!({"type":"system","subtype":"informational","uuid":"sys-info","parentUuid":"att-ref","timestamp":"2026-12-06T03:30:02Z","content":"Context compacted"}),
            // 超長但無 uuid 的 api-request-blob 內部紀錄行：不應破壞精確計數。
            json!({"type":"api-request-blob","timestamp":"2026-12-06T03:30:03Z","payload":"b".repeat(600_000)}),
            // 子代理對話：不算一輪。
            json!({"type":"user","isSidechain":true,"uuid":"side-1","parentUuid":"sys-info","timestamp":"2026-12-06T03:30:04Z","message":{"role":"user","content":"子代理内部提问"}}),
            // 第 1 輪真實提問（中途帶 attachment、工具呼叫與結果、工作中插話、turn_duration，合算 1 輪）。
            json!({"type":"attachment","uuid":"att-snap-1","parentUuid":"sys-info","timestamp":"2026-12-06T03:31:00Z","attachment":{"type":"prompt_snapshot"}}),
            json!({"type":"user","uuid":"u1","parentUuid":"att-snap-1","promptId":"p-419","turnPosition":{"promptIndex":419,"turnIndex":1},"timestamp":"2026-12-06T03:31:00Z","message":{"role":"user","content":"请继续做阶段三"}}),
            json!({"type":"assistant","uuid":"a1-work","parentUuid":"u1","timestamp":"2026-12-06T03:31:05Z","message":{"id":"a1","role":"assistant","content":[{"type":"tool_use","id":"tu1","name":"Bash","input":{"command":"ls"}}]}}),
            json!({"type":"user","uuid":"u1-tr","parentUuid":"a1-work","timestamp":"2026-12-06T03:31:06Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu1","content":"ok"}]}}),
            json!({"type":"user","uuid":"u1-steer","parentUuid":"u1-tr","timestamp":"2026-12-06T03:31:07Z","message":{"role":"user","content":"顺便检查日志"}}),
            json!({"type":"assistant","uuid":"a1-done","parentUuid":"u1-steer","timestamp":"2026-12-06T03:31:10Z","message":{"id":"a1b","role":"assistant","content":[{"type":"text","text":"已检查完毕"}]}}),
            json!({"type":"system","subtype":"turn_duration","uuid":"td-1","parentUuid":"a1-done","timestamp":"2026-12-06T03:31:11Z","durationMs":11000}),
            // 被 /rewind 捨棄的分支提問（掛在 td-1 底下，但之後活躍鏈從 td-1 另接 cmd-1 -> att-rem -> u2）：不算進未涵蓋輪數。
            json!({"type":"user","uuid":"u-abandoned","parentUuid":"td-1","timestamp":"2026-12-06T03:32:00Z","message":{"role":"user","content":"被回退丢弃的提问"}}),
            json!({"type":"assistant","uuid":"a-abandoned","parentUuid":"u-abandoned","timestamp":"2026-12-06T03:32:05Z","message":{"id":"aab","role":"assistant","content":[{"type":"text","text":"被回退的回复"}]}}),
            // 斜杠命令：不算真實提問輪數。
            json!({"type":"user","uuid":"cmd-1","parentUuid":"td-1","timestamp":"2026-12-06T03:32:30Z","message":{"role":"user","content":"<command-name>/status</command-name>"}}),
            json!({"type":"attachment","uuid":"att-rem","parentUuid":"cmd-1","timestamp":"2026-12-06T03:32:59Z","attachment":{"type":"total_tokens_reminder"}}),
            // 第 2 輪真實提問（剛開始尚未結束，也算 1 輪）。
            json!({"type":"user","uuid":"u2","parentUuid":"att-rem","promptId":"p-420","turnPosition":{"promptIndex":420,"turnIndex":2},"timestamp":"2026-12-06T03:33:00Z","message":{"role":"user","content":"现在开始验收"}}),
        ];
        let base_content = records.iter().map(|v| format!("{v}\n")).collect::<String>();
        let mut with_plain_tail = base_content.clone();
        with_plain_tail.push_str(r#"{"type":"assistant","message":{"content":"普通回复写了一半"#);
        fs::write(&path, &with_plain_tail).unwrap();
        // 故意修改檔案 mtime 為完全不同的年份，驗證 at 不讀 mtime。
        File::open(&path)
            .unwrap()
            .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(946_684_800))
            .unwrap();

        let summary = claude.latest_compact_summary(&path);
        assert_eq!(summary.status, CompactSummaryStatus::Available);
        assert_eq!(
            summary.text.as_deref(),
            Some("1. Primary Request and Intent:\n   已完成阶段一与二，正在准备阶段三验收。")
        );
        assert_eq!(summary.at, Some(expected_at));
        assert_eq!(summary.uncovered_turns, Some(2));
        assert!(summary.count_exact);
        assert!(!summary.truncated);

        // 3. 尾端附帶尚未寫完的半截摘要行（無結尾換行）時，回傳 Unreadable，絕不跳過它去回傳舊摘要（且不呼叫 forget 驗證快取自動失效）。
        let mut with_summary_tail = base_content;
        with_summary_tail
            .push_str(r#"{"type":"user","isCompactSummary":true,"message":{"content":"写了一半"#);
        fs::write(&path, &with_summary_tail).unwrap();
        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        // 4. 斷鏈保護：當後綴節點的 parentUuid 找不到父節點時，回傳最新摘要並標記 count_exact = false，絕不誤判為被捨棄分支而退回舊摘要。
        let broken_chain_doc = format!(
            "{}\n{}\n{}\n",
            json!({"type":"user","isCompactSummary":true,"uuid":"old-sum","timestamp":t_old,"message":{"role":"user","content":"绝不能退回这份旧摘要"}}),
            json!({"type":"user","isCompactSummary":true,"uuid":"new-sum","parentUuid":"old-sum","timestamp":t_new,"message":{"role":"user","content":"最新摘要正文"}}),
            json!({"type":"user","uuid":"u-orphan","parentUuid":"missing-parent-id","timestamp":"2026-12-06T03:40:00Z","message":{"role":"user","content":"断链后的提问"}}),
        );
        fs::write(&path, broken_chain_doc).unwrap();
        let broken_res = claude.latest_compact_summary(&path);
        assert_eq!(broken_res.status, CompactSummaryStatus::Available);
        assert_eq!(broken_res.text.as_deref(), Some("最新摘要正文"));
        // 嚴格下限語意：斷點後僅有一則未見前輪 Settle 的提問，無法排除插話可能，回 None（后续轮数未知）。
        assert_eq!(broken_res.uncovered_turns, None);
        assert!(!broken_res.count_exact);

        // 5. 格式不符保底遮蔽：未知固定樣板時保留原文，但遮蔽 .jsonl 紀錄路徑與原生對話 UUID。
        let custom_template = format!(
            "{}\n",
            json!({
                "type":"user",
                "isCompactSummary":true,
                "uuid":"s-custom",
                "timestamp":t_new,
                "message":{
                    "role":"user",
                    "content":"Custom preamble: see /root/.claude/projects/demo/b10aef98-2222-4333-9444-555566667777.jsonl for session b10aef98-2222-4333-9444-555566667777 details."
                }
            })
        );
        fs::write(&path, custom_template).unwrap();
        let redacted_res = claude.latest_compact_summary(&path);
        assert_eq!(redacted_res.status, CompactSummaryStatus::Available);
        let redacted_txt = redacted_res.text.unwrap();
        assert!(redacted_txt.starts_with("Custom preamble:"));
        assert!(!redacted_txt.contains(".jsonl"));
        assert!(!redacted_txt.contains("b10aef98-2222-4333-9444-555566667777"));
        assert!(redacted_txt.contains("[已隐去记录路径]"));
        assert!(redacted_txt.contains("[已隐去会话ID]"));

        // 6. 摘要之後若有損壞的一般行，摘要仍可讀但 count_exact 標為 false。
        let with_broken_turn = format!(
            "{}\n{{broken non-summary line\n{}\n",
            json!({"type":"user","isCompactSummary":true,"uuid":"s1","timestamp":t_new,"message":{"role":"user","content":"摘要正文"}}),
            json!({"type":"user","uuid":"u-after","parentUuid":"s1","timestamp":t_new,"message":{"role":"user","content":"后续一轮"}}),
        );
        fs::write(&path, with_broken_turn).unwrap();
        let partial_exact = claude.latest_compact_summary(&path);
        assert_eq!(partial_exact.status, CompactSummaryStatus::Available);
        assert_eq!(partial_exact.uncovered_turns, Some(1));
        assert!(!partial_exact.count_exact);

        // 7. 有更新但損壞／無法解析的摘要行時，回傳 Unreadable，絕不把舊摘要當成最新。
        let newer_corrupt = format!(
            "{}\n{{\"type\":\"user\",\"isCompactSummary\":true,\"message\":broken}}\n",
            json!({"type":"user","isCompactSummary":true,"uuid":"old","timestamp":t_old,"message":{"role":"user","content":"较旧但完好的摘要"}}),
        );
        fs::write(&path, newer_corrupt).unwrap();
        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );

        // 8. 超過單行大小限制的最新摘要同樣回傳 Unreadable，不退回舊摘要。
        let small_line_limits = ScanLimits {
            max_line: 256,
            ..ScanLimits::default()
        };
        let huge_summary = format!(
            "{}\n{}\n",
            json!({"type":"user","isCompactSummary":true,"timestamp":t_old,"message":{"role":"user","content":"旧摘要"}}),
            json!({"type":"user","isCompactSummary":true,"timestamp":t_new,"message":{"role":"user","content":"长".repeat(400)}}),
        );
        fs::write(&path, huge_summary).unwrap();
        assert_eq!(
            latest_compact_summary(&path, &CompactCache::default(), small_line_limits).status,
            CompactSummaryStatus::Unreadable
        );

        // 9. 超過掃描預算上限時回傳 NotFound，不掃整份大檔（使用自訂預算避免測試寫入數十 MB 檔案）。
        let tight_budget = ScanLimits {
            budget: 128 * 1024,
            chunk: 32 * 1024,
            ..ScanLimits::default()
        };
        let mut beyond_budget = format!(
            "{}\n",
            json!({"type":"user","isCompactSummary":true,"timestamp":t_old,"message":{"role":"user","content":"远古摘要"}})
        );
        let pad_line = format!(
            "{}\n",
            json!({"type":"assistant","timestamp":t_new,"message":{"id":"pad","role":"assistant","content":[{"type":"text","text":"p".repeat(4096)}]}})
        );
        while (beyond_budget.len() as u64) <= tight_budget.budget + 16_384 {
            beyond_budget.push_str(&pad_line);
        }
        fs::write(&path, beyond_budget).unwrap();
        assert_eq!(
            latest_compact_summary(&path, &CompactCache::default(), tight_budget).status,
            CompactSummaryStatus::NotFound
        );

        // 10. 超長 UTF-8 摘要（含多位元組漢字與 Emoji）按字元邊界安全截短並標記 truncated = true。
        let utf8_body = format!(
            "開頭段落🧭{}結尾結論✅",
            "漢".repeat(SUMMARY_MAX_CHARS + 500)
        );
        fs::write(
            &path,
            format!(
                "{}\n",
                json!({"type":"user","isCompactSummary":true,"timestamp":t_new,"message":{"role":"user","content":utf8_body}})
            ),
        )
        .unwrap();
        let truncated_res = claude.latest_compact_summary(&path);
        assert_eq!(truncated_res.status, CompactSummaryStatus::Available);
        assert!(truncated_res.truncated);
        let text = truncated_res.text.unwrap();
        assert!(text.starts_with("開頭段落🧭"));
        assert!(text.ends_with("結尾結論✅"));
        assert!(text.chars().count() <= SUMMARY_MAX_CHARS);
    }

    #[test]
    fn compact_summary_broken_chain_marks_inexact_without_falling_back_to_older() {
        use crate::harness::{claude::Claude, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("broken-chain.jsonl");
        let doc = [
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-old","timestamp":"2026-12-06T01:00:00Z","message":{"role":"user","content":"旧摘要绝不能被退回"}}),
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-new","parentUuid":"sum-old","timestamp":"2026-12-06T02:00:00Z","message":{"role":"user","content":"最新摘要正文"}}),
            json!({"type":"attachment","uuid":"att-1","parentUuid":"missing-ancestor","timestamp":"2026-12-06T02:01:00Z","attachment":{"type":"model"}}),
            json!({"type":"user","uuid":"u-1","parentUuid":"att-1","timestamp":"2026-12-06T02:02:00Z","message":{"role":"user","content":"断链后的提问"}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, doc).unwrap();

        let res = claude.latest_compact_summary(&path);
        assert_eq!(res.status, CompactSummaryStatus::Available);
        assert_eq!(res.text.as_deref(), Some("最新摘要正文"));
        // 斷點後僅有一則尚未見到上一輪 Settle 的提問，下限保證不誤判為 1，回 None（后续轮数未知）。
        assert_eq!(res.uncovered_turns, None);
        assert!(!res.count_exact);
    }

    #[test]
    fn compact_summary_oversize_tool_result_preserves_chain_and_exact_turns_n1() {
        use crate::harness::{claude::Claude, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("oversize-tool-result.jsonl");
        let sum_uuid = "11111111-1111-4111-8111-111111111111";
        let u1_uuid = "22222222-2222-4222-8222-222222222222";
        let a1_uuid = "33333333-3333-4333-8333-333333333333";
        let tr_uuid = "44444444-4444-4444-8444-444444444444";
        let a2_uuid = "55555555-5555-4555-8555-555555555555";
        let u2_uuid = "66666666-6666-4666-8666-666666666666";
        // 構造超過 512 KiB 的工具結果行，並把 uuid 置於中段（前後各超過 300 KiB，頭尾 512 bytes 皆取不到），
        // 且工具輸出內刻意夾雜轉義過的 \"uuid\":\"99999999-...\"，驗證不會被誤抓。
        let big_before = format!(
            "{}\\\"uuid\\\":\\\"99999999-9999-4999-8999-999999999999\\\"{}",
            "A".repeat(300 * 1024),
            "B".repeat(20 * 1024)
        );
        let big_after = "C".repeat(300 * 1024);
        let oversize_tool_result = format!(
            r#"{{"parentUuid":"{a1_uuid}","isSidechain":false,"type":"user","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"toolu_1","content":"{big_before}"}}]}},"uuid":"{tr_uuid}","timestamp":"2026-12-06T02:01:30Z","toolUseResult":{{"stdout":"{big_after}"}}}}"#
        );
        assert!(oversize_tool_result.len() > crate::harness::compact::MAX_LINE_BYTES);

        let doc = [
            json!({"type":"user","isCompactSummary":true,"uuid":sum_uuid,"parentUuid":null,"timestamp":"2026-12-06T02:00:00Z","message":{"role":"user","content":"压后摘要正文"}}).to_string(),
            json!({"type":"user","uuid":u1_uuid,"parentUuid":sum_uuid,"timestamp":"2026-12-06T02:01:00Z","message":{"role":"user","content":"第一轮提问"}}).to_string(),
            json!({"type":"assistant","uuid":a1_uuid,"parentUuid":u1_uuid,"timestamp":"2026-12-06T02:01:10Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{}}]}}).to_string(),
            oversize_tool_result,
            json!({"type":"assistant","uuid":a2_uuid,"parentUuid":tr_uuid,"timestamp":"2026-12-06T02:02:00Z","message":{"role":"assistant","content":[{"type":"text","text":"第一轮完成"}]}}).to_string(),
            json!({"type":"user","uuid":u2_uuid,"parentUuid":a2_uuid,"timestamp":"2026-12-06T02:03:00Z","message":{"role":"user","content":"第二轮提问"}}).to_string(),
        ]
        .join("\n")
            + "\n";
        fs::write(&path, doc).unwrap();

        let res = claude.latest_compact_summary(&path);
        assert_eq!(res.status, CompactSummaryStatus::Available);
        assert_eq!(res.text.as_deref(), Some("压后摘要正文"));
        assert!(res.count_exact, "超过 512 KiB 的工具结果行不应使活跃链断裂");
        assert_eq!(res.uncovered_turns, Some(2));
    }

    #[test]
    fn compact_summary_broken_chain_only_counts_active_lower_bound_n2() {
        use crate::harness::{claude::Claude, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("broken-chain-lower-bound.jsonl");
        // 被捨棄分支上有 3 輪提問，活躍分支在斷點後有：可能為插話的 u-steer -> Settle -> 確認新輪 u-after1 -> Settle -> u-after2。
        // ：絕不混入被捨棄分支的 3 輪，也不將斷點後第一個未見 Settle 的 u-steer 計入，嚴格回傳下限 2（<= 真實 3）。
        let doc = [
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-1","timestamp":"2026-12-06T02:00:00Z","message":{"role":"user","content":"摘要正文"}}),
            // 被捨棄分支（3 輪）
            json!({"type":"user","uuid":"ab-u1","parentUuid":"sum-1","timestamp":"2026-12-06T02:01:00Z","message":{"role":"user","content":"被舍弃1"}}),
            json!({"type":"assistant","uuid":"ab-a1","parentUuid":"ab-u1","timestamp":"2026-12-06T02:01:10Z","message":{"role":"assistant","content":[{"type":"text","text":"答1"}]}}),
            json!({"type":"user","uuid":"ab-u2","parentUuid":"ab-a1","timestamp":"2026-12-06T02:01:20Z","message":{"role":"user","content":"被舍弃2"}}),
            json!({"type":"assistant","uuid":"ab-a2","parentUuid":"ab-u2","timestamp":"2026-12-06T02:01:30Z","message":{"role":"assistant","content":[{"type":"text","text":"答2"}]}}),
            json!({"type":"user","uuid":"ab-u3","parentUuid":"ab-a2","timestamp":"2026-12-06T02:01:40Z","message":{"role":"user","content":"被舍弃3"}}),
            // 活躍分支（斷點在 missing-parent）
            json!({"type":"user","uuid":"act-u0","parentUuid":"missing-parent","timestamp":"2026-12-06T02:05:00Z","message":{"role":"user","content":"断点后首句可能是插话"}}),
            json!({"type":"assistant","uuid":"act-a0","parentUuid":"act-u0","timestamp":"2026-12-06T02:05:10Z","message":{"role":"assistant","content":[{"type":"text","text":"本轮结束"}]}}),
            json!({"type":"user","uuid":"act-u1","parentUuid":"act-a0","timestamp":"2026-12-06T02:06:00Z","message":{"role":"user","content":"确认新轮1"}}),
            json!({"type":"assistant","uuid":"act-a1","parentUuid":"act-u1","timestamp":"2026-12-06T02:06:10Z","message":{"role":"assistant","content":[{"type":"text","text":"答新1"}]}}),
            json!({"type":"user","uuid":"act-u2","parentUuid":"act-a1","timestamp":"2026-12-06T02:07:00Z","message":{"role":"user","content":"确认新轮2"}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, doc).unwrap();

        let res = claude.latest_compact_summary(&path);
        assert_eq!(res.status, CompactSummaryStatus::Available);
        assert!(!res.count_exact);
        assert_eq!(res.uncovered_turns, Some(2));
    }

    #[test]
    fn compact_summary_counts_prompt_after_user_interrupt_as_new_turn_s5() {
        use crate::harness::{claude::Claude, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("interrupt-turn.jsonl");
        // 模擬：第 1 輪提問 -> assistant 發出 tool_use（進入 Working）-> 使用者中斷（[Request interrupted by user for tool use]）
        // -> 第 2 輪新提問；同時測試陣列格式與字串格式中斷標記，確認皆正確結束上一輪，共計 3 輪且精確。
        let doc = [
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-1","timestamp":"2026-12-06T02:00:00Z","message":{"role":"user","content":"摘要正文"}}),
            json!({"type":"user","uuid":"u1","parentUuid":"sum-1","timestamp":"2026-12-06T02:01:00Z","message":{"role":"user","content":"第一轮提问"}}),
            json!({"type":"assistant","uuid":"a1","parentUuid":"u1","timestamp":"2026-12-06T02:01:05Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"tu1","name":"Bash","input":{}}]}}),
            json!({"type":"user","uuid":"int1","parentUuid":"a1","timestamp":"2026-12-06T02:01:08Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}),
            json!({"type":"user","uuid":"u2","parentUuid":"int1","timestamp":"2026-12-06T02:02:00Z","message":{"role":"user","content":"中断后的第二轮提问"}}),
            json!({"type":"assistant","uuid":"a2","parentUuid":"u2","timestamp":"2026-12-06T02:02:05Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"思考中"}]}}),
            json!({"type":"user","uuid":"int2","parentUuid":"a2","timestamp":"2026-12-06T02:02:08Z","message":{"role":"user","content":"[Request interrupted by user]"}}),
            json!({"type":"user","uuid":"u3","parentUuid":"int2","timestamp":"2026-12-06T02:03:00Z","message":{"role":"user","content":"再次中断后的第三轮提问"}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, doc).unwrap();

        let res = claude.latest_compact_summary(&path);
        assert_eq!(res.status, CompactSummaryStatus::Available);
        assert!(res.count_exact);
        assert_eq!(res.uncovered_turns, Some(3));
    }

    #[test]
    fn compact_summary_rejects_orphan_boundary_over_older_summary() {
        use crate::harness::{claude::Claude, CompactSummaryStatus, Harness};

        let dir = tempfile::tempdir().unwrap();
        let claude = Claude::new(&dir.path().join("no-cli-config"));
        let path = dir.path().join("orphan-boundary.jsonl");
        // 前面有舊摘要，但後面出現較新的 compact_boundary 卻沒有對應的新摘要：必須回傳 Unreadable，不拿舊摘要冒充。
        let doc = [
            json!({"type":"user","isCompactSummary":true,"uuid":"sum-old","timestamp":"2026-12-06T01:00:00Z","message":{"role":"user","content":"较旧摘要"}}),
            json!({"type":"system","subtype":"compact_boundary","uuid":"cb-new","parentUuid":null,"timestamp":"2026-12-06T03:00:00Z"}),
            json!({"type":"user","uuid":"u-after","parentUuid":"cb-new","timestamp":"2026-12-06T03:01:00Z","message":{"role":"user","content":"后续提问"}}),
        ]
        .iter()
        .map(|v| format!("{v}\n"))
        .collect::<String>();
        fs::write(&path, doc).unwrap();

        assert_eq!(
            claude.latest_compact_summary(&path).status,
            CompactSummaryStatus::Unreadable
        );
    }

    #[test]
    fn compact_summary_preserves_inline_boilerplate_quotes_while_stripping_edges() {
        // 確認摘要正文中間引用了固定句片語時不會被誤切，只剝除真正的頭尾固定段落。
        let raw = concat!(
            "This session is being continued from a previous conversation that ran out of context. ",
            "The summary below covers the earlier portion of the conversation.\n\n",
            "Summary:\n",
            "讨论了如何剥除 \"without asking the user any further questions\" 与 read the full transcript at: 的固定段落。\n",
            "后续仍需补充测试。\n\n",
            "If you need specific details from before compaction (like exact code snippets), read the full transcript at: /root/.claude/projects/p/aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.jsonl\n",
            "Continue the conversation from where it left off without asking the user any further questions."
        );
        let stripped = strip_claude_boilerplate(raw);
        assert_eq!(
            stripped,
            "讨论了如何剥除 \"without asking the user any further questions\" 与 read the full transcript at: 的固定段落。\n后续仍需补充测试。"
        );

        // 確認第 8192 位元組剛好落在多位元組中文字中間時，搜尋視窗邊界對齊 UTF-8 字元邊界且不 panic。
        let mut multibyte_near_8k =
            format!("{CLAUDE_SUMMARY_PREAMBLE}\n\n{CLAUDE_SUMMARY_SECOND_SENTENCE}\n\nSummary:\n");
        while multibyte_near_8k.len() < 8191 {
            multibyte_near_8k.push('a');
        }
        multibyte_near_8k.push_str("腦袋清晰繼續工作");
        let stripped_8k = strip_claude_boilerplate(&multibyte_near_8k);
        assert!(stripped_8k.ends_with("腦袋清晰繼續工作"));
    }

    fn parse_events(lines: &[Value]) -> Vec<Event> {
        let mut parser = Parser::new(Some("/work/app".into()));
        let mut out = Vec::new();
        for line in lines {
            parser.value(line, &mut out);
        }
        out
    }

    #[test]
    fn pasted_content_wrappers_are_unwrapped_for_notices_dispatches_and_multi_paste() {
        let notice_body = "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n\n1. 「后端」完成了任务的一轮工作。";
        let wrapped_notice =
            format!("<pasted_content id=\"908f\">\n{notice_body}\n</pasted_content id=\"908f\">");
        let dispatch_body = "[团队任务 T100] 修复粘贴包装\n\n请照规范处理。";
        let wrapped_dispatch = format!(
            "<pasted_content id=\"a1b2\">\n{dispatch_body}\n</pasted_content id=\"a1b2\">\n"
        );
        let typed_plus_paste = "请帮我看一下这段报错\n\n<pasted_content id=\"908f\">\nError: ECONNREFUSED\n</pasted_content id=\"908f\">\n";
        let two_pastes = "<pasted_content id=\"908f\">\n第一段内容\n</pasted_content id=\"908f\">\n\n<pasted_content id=\"908f\">\n第二段内容\n</pasted_content id=\"908f\">\n";
        let inline_paste = "请看下面日志\n\n<pasted_content id=\"908f\">\nline 1\nline 2\n</pasted_content id=\"908f\">\n\n帮我定位原因";
        let queued_notice = json!({
            "type": "attachment",
            "uuid": "q1",
            "timestamp": T,
            "attachment": {
                "type": "queued_command",
                "prompt": wrapped_notice
            }
        });

        let events = parse_events(&[
            user(json!(wrapped_notice)),
            user(json!(wrapped_dispatch)),
            user(json!(typed_plus_paste)),
            user(json!(two_pastes)),
            user(json!(inline_paste)),
            queued_notice,
        ]);
        let texts: Vec<&str> = events
            .iter()
            .filter_map(|ev| match ev {
                Event::User { text, .. } | Event::Queued { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(
            texts,
            vec![
                notice_body,
                dispatch_body,
                "请帮我看一下这段报错\n\nError: ECONNREFUSED",
                "第一段内容\n\n第二段内容",
                "请看下面日志\n\nline 1\nline 2\n\n帮我定位原因",
                notice_body,
            ]
        );
    }

    #[test]
    fn literal_or_malformed_pasted_content_text_is_preserved_verbatim() {
        let cases = [
            // 不成對開頭
            "请帮我修 <pasted_content id=\"908f\">\n这一段没有闭合标签",
            // 位於句子中間而非獨立行
            "讨论 <pasted_content id=\"908f\">\n正文\n</pasted_content id=\"908f\"> 的处理方式",
            // 首尾 ID 不一致
            "<pasted_content id=\"908f\">\n正文\n</pasted_content id=\"1234\">",
            // 非 4 位小寫十六進位（含非 ASCII 驗證不 panic）
            "<pasted_content id=\"908F\">\n正文\n</pasted_content id=\"908F\">",
            "<pasted_content id=\"中文\">\n正文\n</pasted_content id=\"中文\">",
            // 結尾標籤缺少 id 或同行接字
            "<pasted_content id=\"908f\">\n正文\n</pasted_content>",
            "<pasted_content id=\"908f\">\n正文\n</pasted_content id=\"908f\"> 后续文字",
        ];
        let lines: Vec<Value> = cases.iter().map(|s| user(json!(s))).collect();
        let events = parse_events(&lines);
        let texts: Vec<&str> = events
            .iter()
            .filter_map(|ev| match ev {
                Event::User { text, .. } => Some(text.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(texts, cases);

        // 前段自打未閉合標籤保留原文，後段成對包裝照常還原。
        let mixed = "<pasted_content id=\"1111\">\n自打未闭合\n\n<pasted_content id=\"908f\">\n真实粘贴\n</pasted_content id=\"908f\">";
        let events = parse_events(&[user(json!(mixed))]);
        let Event::User { text, .. } = &events[0] else {
            panic!("expected user event");
        };
        assert_eq!(text, "<pasted_content id=\"1111\">\n自打未闭合\n\n真实粘贴");

        // 實錄確認無外層包裝的純打字同樣會被 CLI 跳脫：單反斜線跳脫照原樣還原，雙反斜線原文保留不動。
        let standalone_escaped =
            "讨论 <\\pasted_content> 与 <\\/pasted_content> 的跳脱，保留 <\\\\pasted_content>";
        let events = parse_events(&[user(json!(standalone_escaped))]);
        let Event::User { text, .. } = &events[0] else {
            panic!("expected user event");
        };
        assert_eq!(
            text,
            "讨论 <pasted_content> 与 </pasted_content> 的跳脱，保留 <\\\\pasted_content>"
        );
    }

    #[test]
    fn escaped_pasted_content_tags_inside_wrapped_body_are_restored() {
        // 實例：原文本身含 <pasted_content> 與 </pasted_content id="87b5">，被 CLI 以 <\ 跳脫後包進外層標籤。
        let wrapped = concat!(
            "<pasted_content id=\"87b5\">\n",
            "【Tap-Code 团队通知】1. 完成了「Claude Code 紀錄裡 <\\pasted_content> 包裝的使用者訊息照原文還原」\n",
            "示例结束标签：<\\/pasted_content id=\"908f\">，保留非标签 <\\pasted_content_extra> 与 <\\div>\n",
            "</pasted_content id=\"87b5\">\n"
        );
        let events = parse_events(&[user(json!(wrapped))]);
        let Event::User { text, .. } = &events[0] else {
            panic!("expected user event");
        };
        assert_eq!(
            text,
            concat!(
                "【Tap-Code 团队通知】1. 完成了「Claude Code 紀錄裡 <pasted_content> 包裝的使用者訊息照原文還原」\n",
                "示例结束标签：</pasted_content id=\"908f\">，保留非标签 <\\pasted_content_extra> 与 <\\div>"
            )
        );
    }

    #[test]
    fn pasted_content_never_merges_across_same_id_blocks_when_close_has_trailing_text() {
        // 同一會話各段共用相同 ID；第一段結尾後同行有字時不可往後配到下一段結尾。
        let inline_tail = concat!(
            "<pasted_content id=\"87b5\">\nA\n</pasted_content id=\"87b5\"> 帮我看\n\n",
            "<pasted_content id=\"87b5\">\nB\n</pasted_content id=\"87b5\">"
        );
        assert_eq!(
            unwrap_pasted_content(inline_tail),
            "<pasted_content id=\"87b5\">\nA\n</pasted_content id=\"87b5\"> 帮我看\n\nB"
        );

        // 無換行分隔的相接兩段同樣不得併成錯亂的一段。
        let glued = "<pasted_content id=\"87b5\">\nA\n</pasted_content id=\"87b5\"><pasted_content id=\"87b5\">\nB\n</pasted_content id=\"87b5\">";
        assert_eq!(unwrap_pasted_content(glued), glued);
    }

    #[test]
    fn pasted_content_handles_large_pathological_unclosed_inputs_in_linear_time() {
        // 40000 行同 ID 開頭且末尾帶同 ID 同行接字結尾（確保不早退、全部進入配對迴圈與二分搜尋）
        // 以及 20000 組不同 ID 均須在線性時間內完成。
        let mut many_same_with_tail_close = "<pasted_content id=\"abcd\">\n\n".repeat(40_000);
        many_same_with_tail_close.push_str("</pasted_content id=\"abcd\"> trailing");
        assert!(many_same_with_tail_close.len() > 1_000_000);
        let t0 = std::time::Instant::now();
        let out = unwrap_pasted_content(&many_same_with_tail_close);
        assert!(matches!(out, std::borrow::Cow::Borrowed(_)));
        assert!(
            t0.elapsed() < std::time::Duration::from_secs(1),
            "1MB same-id unpaired with tail close took {:?}",
            t0.elapsed()
        );

        // 5000 行開頭標籤加末尾同行接字結尾標籤。
        let mut with_inline_close = "<pasted_content id=\"abcd\">\n\n".repeat(5_000);
        with_inline_close.push_str("\n</pasted_content id=\"abcd\"> inline");
        let t1 = std::time::Instant::now();
        let out = unwrap_pasted_content(&with_inline_close);
        assert!(matches!(out, std::borrow::Cow::Borrowed(_)));
        assert!(
            t1.elapsed() < std::time::Duration::from_secs(1),
            "5k unpaired + inline close took {:?}",
            t1.elapsed()
        );

        // 20000 行不同 4 碼十六進位 ID 加一個遠處不相符的結尾標籤。
        let mut distinct = String::with_capacity(600_000);
        for i in 0..20_000u16 {
            use std::fmt::Write;
            let _ = write!(distinct, "<pasted_content id=\"{i:04x}\">\n\n");
        }
        distinct.push_str("\n</pasted_content id=\"ffff\">");
        let t2 = std::time::Instant::now();
        let out = unwrap_pasted_content(&distinct);
        assert!(matches!(out, std::borrow::Cow::Borrowed(_)));
        assert!(
            t2.elapsed() < std::time::Duration::from_secs(1),
            "20k distinct ids took {:?}",
            t2.elapsed()
        );
    }

    #[test]
    fn pasted_content_preserves_separators_crlf_and_skips_command_or_notice_classification() {
        // 不在開頭的包裝前方須為 \n\n（單換行引用的樣本原樣保留不誤剝）；雙換行與 CRLF 雙換行正常還原且保留原本分隔。
        let quoted_single_nl =
            "格式是：\n<pasted_content id=\"87b5\">\n样本\n</pasted_content id=\"87b5\">\n对吗";
        assert_eq!(unwrap_pasted_content(quoted_single_nl), quoted_single_nl);
        assert_eq!(
            unwrap_pasted_content(
                "typed\r\n\r\n<pasted_content id=\"87b5\">\r\nX\r\nY\r\n</pasted_content id=\"87b5\">\r\n"
            ),
            "typed\r\n\r\nX\r\nY"
        );

        // 2.1.347 實錄確認 CLI 對打字段（含無貼上純打字）與貼上段均套用跳脫，故整則還原跳脫。
        assert_eq!(
            unwrap_pasted_content("纯打字含 <\\pasted_content> 与 <\\/pasted_content> 测试"),
            "纯打字含 <pasted_content> 与 </pasted_content> 测试"
        );
        let typed_and_pasted = concat!(
            "打字段含 <\\pasted_content> 后接粘贴\n\n",
            "<pasted_content id=\"35ca\">\n",
            "粘贴段还原 <\\pasted_content> 与 <\\/\\pasted_content> 与 <\\pasted_content标签>，不动 <\\\\pasted_content>\n",
            "</pasted_content id=\"35ca\">\n"
        );
        assert_eq!(
            unwrap_pasted_content(typed_and_pasted),
            "打字段含 <pasted_content> 后接粘贴\n\n粘贴段还原 <pasted_content> 与 </\\pasted_content> 与 <pasted_content标签>，不动 <\\\\pasted_content>"
        );

        // 僅當文字以成對 <pasted_content> 開頭時才跳過指令／通知分類；
        // 斜線命令參數、bash-input 與背景任務通知內含成對貼上樣本時，仍先剝包裝再照原規則判為 Command / Notice，且不開新輪次。
        let slash_with_pasted_arg = concat!(
            "<command-message>fix</command-message>\n",
            "<command-name>/fix</command-name>\n",
            "<command-args>看这段 \n\n<pasted_content id=\"35ca\">\nError line 1\nError line 2\n</pasted_content id=\"35ca\">\n</command-args>"
        );
        let slash_events = parse_events(&[user(json!(slash_with_pasted_arg))]);
        match &slash_events[0] {
            Event::Command { name, args, .. } => {
                assert_eq!(name, "/fix");
                let args = args.as_deref().unwrap_or("");
                assert!(args.contains("Error line 1") && !args.contains("<pasted_content"));
            }
            other => panic!("斜線命令參數含貼上仍應為 Command：{other:?}"),
        }
        let dir = tempfile::tempdir().unwrap();
        for (file_name, raw) in [
            ("slash.jsonl", slash_with_pasted_arg),
            (
                "bash.jsonl",
                "<bash-input>echo hi \n\n<pasted_content id=\"35ca\">\nline2\n</pasted_content id=\"35ca\">\n</bash-input>",
            ),
            (
                "notice.jsonl",
                "<task-notification>\n<task-id>t1</task-id>\n<summary>完成</summary>\n<result>示例：\n\n<pasted_content id=\"35ca\">\n正文\n</pasted_content id=\"35ca\">\n</result>\n</task-notification>",
            ),
        ] {
            let p = dir.path().join(file_name);
            std::fs::write(&p, format!("{}\n", user(json!(raw)))).unwrap();
            let abandoned = crate::rewinds::scan(&p, &super::super::rewinds::line).unwrap();
            assert!(
                crate::rewinds::round_starts(&p, u64::MAX, &abandoned).is_empty(),
                "命令或通知內含貼上樣本不應被 rewinds 判為新輪次：{file_name}"
            );
        }
        let bash_events = parse_events(&[user(json!(
            "<bash-input>echo hi \n\n<pasted_content id=\"35ca\">\nline2\n</pasted_content id=\"35ca\">\n</bash-input>"
        ))]);
        match &bash_events[0] {
            Event::Command { name, args, .. } => {
                assert_eq!(name, "!");
                let args = args.as_deref().unwrap_or("");
                assert!(args.contains("line2") && !args.contains("<pasted_content"));
            }
            other => panic!("bash-input 含貼上仍應為 ! 命令：{other:?}"),
        }
        let notice_events = parse_events(&[user(json!(
            "<task-notification>\n<task-id>t1</task-id>\n<summary>完成</summary>\n<result>示例：\n\n<pasted_content id=\"35ca\">\n正文\n</pasted_content id=\"35ca\">\n</result>\n</task-notification>"
        ))]);
        assert!(
            matches!(&notice_events[0], Event::Notice { .. }),
            "通知 result 引用成對樣本仍應為 Notice：{notice_events:?}"
        );
        // 工作中插入的斜線命令若參數含貼上同樣保持為 Command（與 user_text 一致）。
        let queued_slash = json!({
            "type": "attachment",
            "uuid": "q-slash-paste",
            "timestamp": T,
            "attachment": { "type": "queued_command", "prompt": slash_with_pasted_arg }
        });
        let q_slash_events = parse_events(&[queued_slash]);
        assert!(
            matches!(&q_slash_events[0], Event::Command { name, .. } if name == "/fix"),
            "queued_command 斜線命令參數含貼上仍應為 Command：{q_slash_events:?}"
        );

        // 以 <pasted_content> 開頭的貼上內容：即便內文長得像指令／通知／中斷標記，
        // user_text、queued_command 與 rewinds::shown 三處一致保留為使用者提問。
        let wrapped_system_like = [
            "<pasted_content id=\"35ca\">\n<task-notification>\n<summary>测试</summary>\n</task-notification>\n</pasted_content id=\"35ca\">\n",
            "<pasted_content id=\"35ca\">\n<command-name>/help</command-name>\n</pasted_content id=\"35ca\">\n",
            "<pasted_content id=\"35ca\">\n<bash-input>ls -la</bash-input>\n</pasted_content id=\"35ca\">\n",
            "<pasted_content id=\"35ca\">\n[Request interrupted by user]\n</pasted_content id=\"35ca\">\n",
        ];
        for raw in wrapped_system_like {
            let line = user(json!(raw));
            let events = parse_events(&[line.clone()]);
            assert!(
                matches!(&events[0], Event::User { .. }),
                "wrapped system-like text should stay Event::User: {events:?}"
            );
            let dir = tempfile::tempdir().unwrap();
            let p = dir.path().join("wrapped.jsonl");
            std::fs::write(&p, format!("{line}\n")).unwrap();
            let abandoned = crate::rewinds::scan(&p, &super::super::rewinds::line).unwrap();
            assert_eq!(
                crate::rewinds::round_starts(&p, u64::MAX, &abandoned),
                vec![0],
                "rewinds::shown should classify wrapped text as Prompt"
            );
            let queued = json!({
                "type": "attachment",
                "uuid": "q-wrap",
                "timestamp": T,
                "attachment": { "type": "queued_command", "prompt": raw }
            });
            let q_events = parse_events(&[queued]);
            assert!(
                matches!(&q_events[0], Event::Queued { .. }),
                "wrapped queued_command should stay Event::Queued: {q_events:?}"
            );
        }
        // 對照：未包裝的系統事件在 rewinds::shown 仍不判成提問（不開新輪次）。
        for raw in [
            "<task-notification>\n<summary>测试</summary>\n</task-notification>",
            "<command-name>/help</command-name>",
            "<bash-input>ls -la</bash-input>",
            "[Request interrupted by user]",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let p = dir.path().join("plain.jsonl");
            std::fs::write(&p, format!("{}\n", user(json!(raw)))).unwrap();
            let abandoned = crate::rewinds::scan(&p, &super::super::rewinds::line).unwrap();
            assert!(
                crate::rewinds::round_starts(&p, u64::MAX, &abandoned).is_empty(),
                "unwrapped system text should not start a Prompt round: {raw}"
            );
        }

        // leader_own_prompt 對剝除包裝後的團隊通知必為 false，一般貼上為 true。
        let wrapped_notice = "\n\n<pasted_content id=\"35ca\">\n【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 已完成\n</pasted_content id=\"35ca\">\n";
        let events = parse_events(&[user(json!(wrapped_notice))]);
        let Event::User { text, .. } = &events[0] else {
            panic!("expected user event");
        };
        assert!(!crate::transcript::leader_own_prompt(text));
        assert!(crate::transcript::leader_own_prompt(
            &unwrap_pasted_content(
                "\n\n<pasted_content id=\"35ca\">\n请帮我排查问题\n</pasted_content id=\"35ca\">\n"
            )
        ));
    }

    #[test]
    fn real_2_1_347_pasted_fixture_parses_all_cases_and_history_head_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("2.1.347-pasted.jsonl");
        let fixture = include_str!("testdata/2.1.347-pasted.jsonl");
        std::fs::write(&path, fixture).unwrap();

        let page = read(&path, Window::Tail, &Limits::default(), None).unwrap();
        let prompts: Vec<(&str, &str)> = page
            .events
            .iter()
            .filter_map(|ev| match ev {
                Event::User { text, .. } => Some(("user", text.as_str())),
                Event::Queued { text, .. } => Some(("queued", text.as_str())),
                _ => None,
            })
            .collect();
        assert_eq!(
            prompts,
            vec![
                (
                    "user",
                    "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 成员A完成了任务 T01",
                ),
                ("user", "看这段 \n\n粘贴内容第1行\n粘贴内容第2行"),
                ("user", "另一段粘贴第1行\n另一段粘贴第2行\n\n 帮我看"),
                (
                    "user",
                    "甲段第1行\n甲段第2行\n\n 中间打字 \n\n乙段第1行\n乙段第2行",
                ),
                ("user", "紧接甲第1行\n\n紧接乙第1行"),
                (
                    "user",
                    concat!(
                        "打字段含 <pasted_content> ：\n\n",
                        "A: <pasted_content> and </pasted_content>\n",
                        "B: <pasted_content id=\"1234\"> and </pasted_content id=\"1234\">\n",
                        "C: </\\pasted_content>\n",
                        "D: <\\\\pasted_content> and <\\\\/pasted_content>\n",
                        "E: <PASTED_CONTENT> and </PASTED_CONTENT>\n",
                        "F: <pasted_content标签> and <pasted_content_extra>"
                    ),
                ),
                (
                    "user",
                    "<task-notification>\n<task-id>t1</task-id>\n<summary>不是通知是粘贴</summary>\n</task-notification>",
                ),
                ("queued", "<command-name>/help</command-name>"),
                ("user", "纯打字含 <pasted_content> 与 </pasted_content> 测试"),
            ]
        );
        // 第一則通知不得被當成統籌自己打的提問；歷史首句也不得帶著 <pasted_content> 標籤。
        assert!(!crate::transcript::leader_own_prompt(prompts[0].1));
        let head = super::super::history::head(&path, fixture.len() as u64);
        assert!(head
            .prompt
            .as_deref()
            .is_some_and(|p| p.starts_with("【Tap-Code 团队通知】")));
        // 所有行都能被 census 歸類（無未識別種類）。
        let mut version = None;
        let mut found = Vec::new();
        for raw in fixture.lines() {
            if let Ok(v) = serde_json::from_str::<Value>(raw) {
                super::super::census::census(&v, &mut version, &mut |kind| found.push(kind));
            }
        }
        assert_eq!(version.as_deref(), Some("2.1.347"));
        for kind in &found {
            assert!(
                super::super::census::KINDS.read.contains(&kind.as_str())
                    || super::super::census::KINDS.skipped.contains(&kind.as_str()),
                "unexpected unknown kind: {kind}"
            );
        }
    }

    #[test]
    fn compact_summary_and_paused_ignore_worktree_markers_and_bridge_hook_context() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("worktree-hook.jsonl");
        let lines = [
            serde_json::json!({
                "type": "system",
                "subtype": "compact_boundary",
                "uuid": "b-1",
                "parentUuid": null,
                "timestamp": "2026-12-21T01:00:00.000Z",
                "version": "2.1.347"
            }),
            serde_json::json!({
                "type": "user",
                "isCompactSummary": true,
                "uuid": "sum-1",
                "parentUuid": "b-1",
                "timestamp": "2026-12-21T01:00:01.000Z",
                "message": { "role": "user", "content": "This session is being continued from a previous conversation that ran out of context.\nSummary:\n已完成第一阶段修改。" },
                "version": "2.1.347"
            }),
            serde_json::json!({
                "type": "user",
                "uuid": "u-1",
                "parentUuid": "sum-1",
                "timestamp": "2026-12-21T01:01:00.000Z",
                "cwd": "/workspace/demo",
                "message": { "role": "user", "content": "切到 worktree 继续验证" },
                "version": "2.1.347"
            }),
            serde_json::json!({
                "type": "relocated",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "relocatedCwd": "/workspace/demo/.claude/worktrees/wt-1"
            }),
            serde_json::json!({
                "type": "worktree-state",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "worktreeSession": {
                    "enteredExisting": true,
                    "originalCwd": "/workspace/demo",
                    "preEnterOriginalCwd": "/workspace/demo",
                    "sessionId": "00000000-0000-4000-8000-000000000001",
                    "worktreeBranch": "worktree-wt-1",
                    "worktreeName": "wt-1",
                    "worktreePath": "/workspace/demo/.claude/worktrees/wt-1"
                }
            }),
            serde_json::json!({
                "type": "attachment",
                "uuid": "att-1",
                "parentUuid": "u-1",
                "isSidechain": false,
                "attachment": {
                    "type": "hook_additional_context",
                    "content": ["注入给模型的上下文"],
                    "hookEvent": "PreToolUse",
                    "hookName": "PreToolUse:Bash",
                    "toolUseID": "toolu_1"
                },
                "rendered": [{ "content": "<system-reminder>注入给模型的上下文</system-reminder>" }],
                "renderedRole": "system",
                "timestamp": "2026-12-21T01:01:01.000Z",
                "version": "2.1.347"
            }),
            serde_json::json!({
                "type": "assistant",
                "uuid": "a-1",
                "parentUuid": "att-1",
                "timestamp": "2026-12-21T01:01:05.000Z",
                "cwd": "/workspace/demo/.claude/worktrees/wt-1",
                "message": {
                    "id": "msg_1",
                    "role": "assistant",
                    "model": "claude-sonnet-4-6",
                    "stop_reason": "end_turn",
                    "content": [{ "type": "text", "text": "已在 worktree 中派发后台子代理。" }]
                },
                "version": "2.1.347"
            }),
            serde_json::json!({
                "type": "system",
                "subtype": "turn_duration",
                "uuid": "td-1",
                "parentUuid": "a-1",
                "timestamp": "2026-12-21T01:01:06.000Z",
                "durationMs": 6000,
                "pendingBackgroundAgentCount": 1,
                "pendingWorkflowCount": 0,
                "version": "2.1.347"
            }),
            // 2.1.347 在回合末尾追加 relocated 與 worktree-state，不得遮住 turn_duration 的待回子代理計數。
            serde_json::json!({
                "type": "relocated",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "relocatedCwd": "/workspace/demo/.claude/worktrees/wt-1"
            }),
            serde_json::json!({
                "type": "worktree-state",
                "sessionId": "00000000-0000-4000-8000-000000000001",
                "worktreeSession": {
                    "enteredExisting": true,
                    "originalCwd": "/workspace/demo",
                    "preEnterOriginalCwd": "/workspace/demo",
                    "sessionId": "00000000-0000-4000-8000-000000000001",
                    "worktreeBranch": "worktree-wt-1",
                    "worktreeName": "wt-1",
                    "worktreePath": "/workspace/demo/.claude/worktrees/wt-1"
                }
            }),
        ];
        let payload: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(&path, payload).unwrap();

        let cache = crate::harness::compact::CompactCache::default();
        let summary = latest_compact_summary(
            &path,
            &cache,
            crate::harness::compact::ScanLimits::default(),
        );
        assert_eq!(summary.text.as_deref(), Some("已完成第一阶段修改。"));
        assert_eq!(summary.uncovered_turns, Some(1));
        assert!(summary.count_exact);

        assert_eq!(
            paused(&path),
            Some(Paused {
                agents: 1,
                workflows: 0
            })
        );
        assert_eq!(
            cwds(&path),
            vec![
                PathBuf::from("/workspace/demo/.claude/worktrees/wt-1"),
                PathBuf::from("/workspace/demo"),
            ]
        );
    }

    #[test]
    fn backgrounds_byte_prefilter_handles_noise_taskstop_killbash_and_sidechains() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("bg-prefilter.jsonl");
        let bg = |id: &str, cmd: &str, ts: &str| {
            let mut line = tool(
                id,
                "Bash",
                json!({"command": cmd, "description": cmd, "run_in_background": true}),
            );
            line["timestamp"] = json!(ts);
            line
        };
        let started_res = |id: &str, task: &str| {
            result(
                id,
                json!(format!("Command running in background with ID: {task}. Output is being written to: /tmp/{task}.out.")),
                None,
                json!({"backgroundTaskId": task}),
            )
        };

        let mut sidechain_bg = bg("t_side", "sleep 999", "2026-10-25T09:00:00Z");
        sidechain_bg["isSidechain"] = json!(true);
        let mut sidechain_res = started_res("t_side", "b_side");
        sidechain_res["isSidechain"] = json!(true);

        let lines = vec![
            // 大量無關的前景對話與工具結果（內含關鍵字噪音但非真實背景工具）。
            user(json!(
                "请说明 run_in_background、KillShell 与 TaskStop 的区别"
            )),
            tool(
                "fg_read",
                "Read",
                json!({"file_path": "/work/src/parse.rs"}),
            ),
            result(
                "fg_read",
                json!("// mention run_in_background and KillBash in source"),
                None,
                json!({}),
            ),
            // 子代理 sidechain 內的背景命令不計入主對話背景清單。
            sidechain_bg,
            sidechain_res,
            // 背景命令 1：存活至最後。
            bg(
                "toolu_keep_1",
                "python3 -m http.server 8080",
                "2026-10-25T09:01:00Z",
            ),
            started_res("toolu_keep_1", "bg_keep"),
            // 背景命令 2：被舊版 KillBash 的 bash_id 終止。
            bg("toolu_kb_2", "watch -n 1 date", "2026-10-25T09:02:00Z"),
            started_res("toolu_kb_2", "bg_kb"),
            tool("kill_kb", "KillBash", json!({"bash_id": "bg_kb"})),
            // 背景命令 3：被 TaskStop 的 task_id 終止。
            bg("toolu_ts_3", "tail -f app.log", "2026-10-25T09:03:00Z"),
            started_res("toolu_ts_3", "bg_ts"),
            tool("kill_ts", "TaskStop", json!({"task_id": "bg_ts"})),
            // 背景命令 4：工具結果為拒絕錯誤（無 backgroundTaskId），應從待配對清單移除。
            bg("toolu_denied_4", "nc -l 9000", "2026-10-25T09:04:00Z"),
            result(
                "toolu_denied_4",
                json!("User rejected tool use"),
                Some(true),
                json!(null),
            ),
            // 背景命令 5：由 attachment 內的 <task-notification>（status=failed）結束。
            bg("toolu_fail_5", "./flaky.sh", "2026-10-25T09:05:00Z"),
            started_res("toolu_fail_5", "bg_fail"),
            json!({
                "type": "attachment",
                "attachment": {
                    "prompt": "<task-notification>\n<task-id>bg_fail</task-id>\n<status>failed</status>\n</task-notification>"
                }
            }),
        ];
        let payload: String = lines.iter().map(|line| format!("{line}\n")).collect();
        std::fs::write(&path, payload).unwrap();

        let found = backgrounds(&path);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].command, "python3 -m http.server 8080");
        assert_eq!(
            found[0].output.as_deref(),
            Some(Path::new("/tmp/bg_keep.out"))
        );
    }

    #[test]
    fn line_byte_prefilter_skips_internal_blobs_and_matches_full_value_parsing() {
        let skipped = [
            r#"{"type":"api-request-blob","sessionId":"s1","hash":"h1","message":{"role":"user","content":"summary of system"}}"#,
            r#"{"type":"file-history-snapshot","messageId":"m1","snapshot":{"trackedFileBackups":{"/work/app/lib.rs":"assistant text"}}}"#,
            r#"{"type":"queue-operation","operation":"enqueue","content":"user prompt"}"#,
            r#"{"type":"call-started","name":"Edit","input":{"file_path":"/work/app/a.rs"}}"#,
            r#"{"type":"unknown-internal-record","seq":1}"#,
        ];
        for raw in skipped {
            assert!(!may_handle_claude_line(raw.as_bytes()), "{raw}");
        }
        // 含 permissionMode 或 effort 的紀錄行必須保留解析以同步狀態。
        assert!(may_handle_claude_line(
            br#"{"type":"unknown-internal-record","permissionMode":"plan"}"#
        ));
        assert!(may_handle_claude_line(
            br#"{"type":"unknown-internal-record","effort":"max"}"#
        ));

        let mut via_line = Parser::new(Some("/workspace/demo".into()));
        let mut out_line = Vec::new();
        let mut via_value = Parser::new(Some("/workspace/demo".into()));
        let mut out_value = Vec::new();

        for raw in include_str!("testdata/2.1.354.jsonl")
            .lines()
            .chain(skipped.into_iter())
        {
            via_line.line(raw.as_bytes(), &mut out_line);
            if let Ok(val) = serde_json::from_slice::<Value>(raw.as_bytes()) {
                via_value.value(&val, &mut out_value);
            }
        }
        assert_eq!(out_line, out_value);
    }
}
