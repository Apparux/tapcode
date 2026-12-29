//! 對話紀錄共用的部分：給前端的事件格式（[`Event`]）、一行一行的解析介面（[`LineParser`]）、依視窗讀
//! （最新、往後、往前一頁）與幾個文字工具。各 CLI 怎麼把自己的紀錄整理成這些事件，在它的紀錄外掛裡
//! （`harness/claude/parse.rs`、`harness/codex/rollout.rs`）。
//! 檔案可能非常大、最後一行可能尚未寫完，因此只依位元組範圍讀取完整的行，從不整檔載入。

use crate::usage::{cost_split, usd, CostSplit, Tokens};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::File,
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    iter::Peekable,
    path::{Path, PathBuf},
    str::Chars,
};

/// 單行上限；超過的行（例如內嵌大型圖片）不解析直接略過。
pub const LINE_LIMIT: usize = 8 * 1024 * 1024;
/// 初始視窗與往前分頁的大小。
pub const WINDOW: u64 = 1536 * 1024;
/// 增量讀取的上限；落後更多時改回傳最新視窗並要求前端重置。
pub const CATCH_UP: u64 = 8 * 1024 * 1024;
/// 往前讀到幾則你的訊息為止（`read_prompts`）時，一次最多讀這麼多位元組；不夠的由前端再讀。
pub const PROMPTS_BUDGET: u64 = 24 * 1024 * 1024;

// 各類文字的上限；各 CLI 的解析都用同一組數值。
pub(crate) const PROMPT_TEXT: usize = 64_000;
pub(crate) const ASSISTANT_TEXT: usize = 64_000;
pub(crate) const THINKING_TEXT: usize = 2_000;
pub(crate) const COMMAND_OUTPUT: usize = 4_000;
pub(crate) const BASH_TAIL: usize = 3_000;
pub(crate) const RESULT_TEXT: usize = 1_500;
pub(crate) const DIFF_LINES: usize = 300;
pub(crate) const DIFF_LINE_CHARS: usize = 2_000;
pub(crate) const NOTICE_TEXT: usize = 2_000;
pub(crate) const ERROR_TEXT: usize = 300;
pub(crate) const SUMMARY_TEXT: usize = 200;
pub(crate) const TITLE_TEXT: usize = 200;
pub(crate) const BASH_DETAIL: usize = 4_000;
pub(crate) const PLAN_DETAIL: usize = 16_000;
pub(crate) const AGENT_DETAIL: usize = 2_000;

/// 助手回覆在該輪中的階段：區分「過程中的旁白／進度說明」與「正式結果輸出」。
/// 無法從原生紀錄明確辨識時省略（`None`），由前端依位置與上下文判斷。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ReplyPhase {
    Commentary,
    Final,
}

/// 前端事件；以 `kind` 區分種類，省略空欄位。欄位名稱是與網頁端的契約，不可隨意更動。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Event {
    User {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        text: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        images: Option<u32>,
        /// 訊息來源（Tap-Code 送出或使用者從頁面送出）；終端直接輸入或無配對記錄時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        origin: Option<crate::message_origin::MessageOrigin>,
    },
    /// 工作中插入的話：附了圖時跟你的訊息一樣帶 uuid 與幾張（頁面照 uuid 讀圖）。
    Queued {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        text: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        images: Option<u32>,
        /// 訊息來源（Tap-Code 送出或使用者從頁面送出）；終端直接輸入或無配對記錄時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        origin: Option<crate::message_origin::MessageOrigin>,
    },
    Command {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        name: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        args: Option<String>,
    },
    CommandOutput {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 純文字（去掉所有控制序列），舊版網頁照常使用。
        text: String,
        /// 同一段輸出保留顏色與粗細：只剩白名單內的 SGR 序列（見 `styled_output`），
        /// 沒有任何樣式時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        ansi: Option<String>,
    },
    Assistant {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 寫下這則回覆時 CLI 的工作目錄：回覆裡的相對路徑照它找（點連結時不必再讀紀錄）。
        #[serde(skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        text: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        /// 這則回覆開了快速模式（Claude Code 的 /fast，用量裡的 speed 是 fast）。
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        fast: bool,
        /// 回覆所屬階段：`commentary` 為過程旁白，`final` 為正式結果；未標記時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        phase: Option<ReplyPhase>,
    },
    Thinking {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 思考內容；Claude Code 預設不顯示思考時為空，只剩思考時間。
        #[serde(skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        /// 這段思考花的時間（Claude Code 的 `thinkingDurationMs`；Codex 沒有記，照前一筆紀錄估）。
        #[serde(skip_serializing_if = "Option::is_none")]
        ms: Option<u64>,
        /// 思考摘要開頭的粗體標題（Codex 的「**Running tests**」，它終端的狀態列寫的就是這一句）。
        #[serde(skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
    Tool {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 呼叫工具時 CLI 的工作目錄：摘要裡的相對路徑是照它縮短的。
        #[serde(skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        id: String,
        name: String,
        summary: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        detail: Option<String>,
        /// CLI 自己寫的這一步在做什麼（Claude Code 的 Bash 帶的 `description`，終端裡就寫它）。
        #[serde(skip_serializing_if = "Option::is_none")]
        description: Option<String>,
        /// 這一步讀了哪些檔（Codex 對讀檔命令的分類）：「详情」的「这一轮读过」用它。`Read` 工具的
        /// 摘要就是路徑，不另外寫。
        #[serde(skip_serializing_if = "Option::is_none")]
        reads: Option<Vec<String>>,
    },
    Result {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        id: String,
        ok: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        text: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        diff: Option<Vec<Hunk>>,
        #[serde(skip_serializing_if = "Option::is_none")]
        added: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        removed: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        truncated: Option<bool>,
        #[serde(skip_serializing_if = "Option::is_none")]
        image: Option<bool>,
        /// 結果裡的圖片張數（base64 內嵌的才算），對話視圖直接顯示縮圖。
        #[serde(skip_serializing_if = "Option::is_none")]
        images: Option<u32>,
    },
    /// 補上某一步在做什麼（`Tool` 的 `description`）：Codex 跑完命令才寫出它對命令的分類（讀了哪個檔、
    /// 搜尋什麼），那時那一步早就送出去了。
    Describe {
        id: String,
        text: String,
        /// 讀了哪些檔（同 `Tool` 的 `reads`）。
        #[serde(skip_serializing_if = "Option::is_none")]
        reads: Option<Vec<String>>,
    },
    Task {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        op: &'static str,
        id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        status: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        subject: Option<String>,
    },
    Tasks {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        items: Vec<TaskItem>,
    },
    Title {
        text: String,
    },
    Turn {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        ms: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        messages: Option<u64>,
        /// 這一輪各則回覆依 API 標價估算的費用（美元）；查不到價格時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        cost: Option<f64>,
        /// 這一輪的輸出速度（tok/s，見 `TurnSpeed`）；算不出來時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        tps: Option<f64>,
        /// 這一輪的 token 用量（含快取讀寫）、回覆次數與依類別拆開的費用；沒有回覆時省略。
        #[serde(skip_serializing_if = "Option::is_none")]
        tokens: Option<TurnTokens>,
    },
    /// 這一輪先停下來：CLI 答到一段落，但還有子代理或背景的 Workflow 在跑（Claude Code 在
    /// turn_duration 記 pendingBackgroundAgentCount、pendingWorkflowCount），它們回報時 CLI 會
    /// 自己接著做。不是一輪結束：花費與速度留到真正結束的那一輪一起算。
    Pause {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 還在跑的子代理數
        #[serde(skip_serializing_if = "Option::is_none")]
        agents: Option<u64>,
        /// 還在跑的 Workflow 數
        #[serde(skip_serializing_if = "Option::is_none")]
        workflows: Option<u64>,
    },
    Compact {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
    },
    Error {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        text: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        retry_in_ms: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        attempt: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        max: Option<u64>,
    },
    Notice {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        text: String,
        /// 這則通知對應的工具呼叫（Claude Code 背景命令結束通知的 `<tool-use-id>`）：網頁照它把結束碼對回
        /// 放到背景跑的那一步；同一個說明跑過幾次、或其中一次被停掉沒有通知時，照說明對會對錯。
        #[serde(skip_serializing_if = "Option::is_none")]
        tool: Option<String>,
    },
    /// 模型寫進自己回覆裡的「系統訊息」或「使用者訊息」（Antigravity，見 `harness/agy/fabricated.rs`）：不是 CLI 或使用者
    /// 寫的，內容可能與實際不同。只給頁面標示出來，不算回覆、通知或這一輪的進展。
    Fabricated {
        #[serde(skip_serializing_if = "Option::is_none")]
        uuid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        /// 假裝成誰寫的：`system` 或 `user`。
        source: &'static str,
        text: String,
        /// 它說已經結束的背景任務，寫下這段話時確定還在執行。
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        running: bool,
    },
    /// 模型中途回退：要用的模型不可用時 CLI 換成另一個（Claude Code 寫在 assistant 訊息裡的 fallback
    /// 區塊）。`from`、`to` 是模型 ID，網頁格式化成名稱（Opus 5.5 → Opus 4.8）。
    Fallback {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        from: String,
        to: String,
    },
    /// CLI 在你離開時寫的回顧（Claude Code 的 away_summary，一輪做完幾分鐘後才寫）：講的是剛做完的
    /// 那一輪，網頁收在它的收尾列下面，不像回覆還沒完。結尾「(disable recaps in /config)」拿掉了。
    Recap {
        #[serde(skip_serializing_if = "Option::is_none")]
        at: Option<u64>,
        text: String,
    },
    Cost {
        #[serde(skip_serializing_if = "Option::is_none")]
        usd: Option<f64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        added: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        removed: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        ms: Option<u64>,
    },
    Mode {
        value: String,
    },
    /// CLI 目前的模型、思考強度、審批模式、速度與上下文用量（取自紀錄欄位），只在變化時送出。
    Status(Status),
}

/// 從計畫模式的 Markdown 文本中提取核取方塊（`- [ ]` / `- [x]`）或頂層編號步驟（`1. `）作為任務清單。
/// 跳過圍欄程式碼區塊內的內容，至多取 12 項。
pub fn plan_steps_from_markdown(text: &str) -> Vec<TaskItem> {
    let mut items = Vec::new();
    let mut in_fence = false;
    for raw in text.lines() {
        let trimmed = raw.trim();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trimmed.is_empty() {
            continue;
        }
        let parsed = if let Some(rest) = trimmed
            .strip_prefix("- [ ] ")
            .or_else(|| trimmed.strip_prefix("* [ ] "))
        {
            Some((rest, "pending"))
        } else if let Some(rest) = trimmed
            .strip_prefix("- [x] ")
            .or_else(|| trimmed.strip_prefix("- [X] "))
            .or_else(|| trimmed.strip_prefix("* [x] "))
            .or_else(|| trimmed.strip_prefix("* [X] "))
        {
            Some((rest, "completed"))
        } else if !raw.starts_with(' ') && !raw.starts_with('\t') {
            let digits = trimmed.bytes().take_while(|b| b.is_ascii_digit()).count();
            if digits > 0 && digits <= 2 {
                let after = &trimmed[digits..];
                after
                    .strip_prefix(". ")
                    .or_else(|| after.strip_prefix(") "))
                    .map(|rest| (rest, "pending"))
            } else {
                None
            }
        } else {
            None
        };
        if let Some((body, status)) = parsed {
            let clean = body
                .trim()
                .replace("**", "")
                .replace("__", "")
                .replace('`', "");
            let subject = keep_head(clean.trim(), 160);
            if !subject.is_empty() {
                items.push(TaskItem {
                    id: items.len().to_string(),
                    subject,
                    status: Some(status.into()),
                });
                if items.len() >= 12 {
                    break;
                }
            }
        }
    }
    items
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speed: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    /// 最近一次請求的組成，也就是目前上下文的內容。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_usage: Option<ContextUsage>,
    /// 方案額度的各個時間窗（例如 5 小時、7 天），由 CLI 自己的紀錄提供。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub limits: Option<Vec<Limit>>,
}

impl Status {
    /// 對話狀態事件只帶本次取得的欄位，合併方式與會話頁相同。
    pub fn overlay(&mut self, next: Self) {
        macro_rules! fields {
            ($($field:ident),+ $(,)?) => {$(
                if next.$field.is_some() {
                    self.$field = next.$field;
                }
            )+};
        }
        fields!(
            model,
            model_name,
            effort,
            permission_mode,
            speed,
            context_tokens,
            context_window,
            context_usage,
            limits
        );
    }
}

/// 一輪的用量：各則回覆的 token 合計（同一則回覆只算一次，`input` 不含快取）、回覆次數，
/// 與依 token 類別拆開的估算費用（有回覆查不到價格時省略，跟整輪的費用一樣）。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TurnTokens {
    #[serde(flatten)]
    pub tokens: Tokens,
    pub replies: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub costs: Option<CostSplit>,
}

/// 一次請求的 token 組成：`input` 是沒有命中快取的新輸入；`output` 是那次回覆的輸出，
/// 會成為下一次請求上下文的一部分。
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ContextUsage {
    pub input: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    pub output: u64,
}

/// 一個額度時間窗：`kind` 為 `five_hour`、`seven_day`，無法辨識長度時為來源欄位名稱。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Limit {
    pub kind: String,
    pub used_percent: f64,
    /// 重設時間（Unix 秒）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window_minutes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Hunk {
    pub old_start: u64,
    pub old_lines: u64,
    pub new_start: u64,
    pub new_lines: u64,
    pub lines: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct TaskItem {
    pub id: String,
    pub subject: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
}

/// 對話紀錄的解析方式改了、同一段紀錄會整理出不同的事件時（例如 Codex 的圖片、引用圖檔的回覆
/// 開始帶 `@位置` uuid），把這個數字加一：前端發現版本不同，就丟掉手上的事件重讀，不必重新整理頁面。
/// 5：停下來等子代理的那一段改成 `pause`，不再是一輪結束（`turn`）。
/// 6：離開時的回顧（away_summary）改成 `recap`，不再是一般的通知。
/// 7：命令帶上 CLI 自己寫的說明（Bash 的 `description`），對話裡寫它、命令放在旁邊。
/// 8：Codex 的思考帶上標題與估出來的時間，命令帶上說明（`describe` 補上它跑完才寫的分類）。
/// 9：Codex 讀檔的命令帶上讀了哪些檔（`reads`），「详情」寫這一輪讀過哪些檔。
/// 11：回覆事件帶上可選的 `phase`（`commentary`／`final`）區分過程旁白與正式結果輸出。
/// 12：使用者事件（`user`／`queued`）帶上可選的 `origin` 來源標記與前言分界。
/// 14：模型寫進回覆裡的系統訊息、使用者訊息改成 `fabricated`，不再是回覆的一部分。
pub const PARSER: u32 = 14;

/// 逐字稿端點的回應。
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Transcript {
    /// 解析方式的版本（見 `PARSER`）：前端手上的事件是舊版解析的就整份重讀。
    pub parser: u32,
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    pub start: u64,
    pub cursor: u64,
    pub size: u64,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub reset: bool,
    pub more: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli_status: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli_status_at: Option<u64>,
    /// 還沒有紀錄時 CLI 會用的設定（新的 Codex 會話第一輪之前）：選項列先顯示這些。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub defaults: Option<Status>,
    pub events: Vec<Event>,
    /// 紀錄檔最後寫入的時間（毫秒）：量「寫入到推送」的延遲用，不送給頁面。
    #[serde(skip)]
    pub written_at: Option<u64>,
    /// 這一段開頭之前還有幾輪：跳轉點照這個把還沒讀進來的部分也畫出來，長度和整段對話一樣。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rounds_before: Option<u64>,
}

impl Transcript {
    pub fn unavailable(reason: &'static str, agent_session_id: Option<String>) -> Self {
        Self {
            parser: PARSER,
            available: false,
            reason: Some(reason),
            agent_session_id,
            start: 0,
            cursor: 0,
            size: 0,
            reset: false,
            more: false,
            cli_status: None,
            cli_status_at: None,
            defaults: None,
            events: Vec::new(),
            written_at: None,
            rounds_before: None,
        }
    }
}

/// 讀取範圍：最新視窗、從游標之後增量，或某位置之前的一頁。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Window {
    Tail,
    After(u64),
    Before(u64),
}

#[derive(Debug, Clone, Copy)]
pub struct Limits {
    pub window: u64,
    pub catch_up: u64,
    pub line: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            window: WINDOW,
            catch_up: CATCH_UP,
            line: LINE_LIMIT,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Page {
    /// 第一個解析行的位元組位置；大於 0 表示前面還有更早的內容。
    pub start: u64,
    /// 最後一個完整行之後的位置，下次增量讀取由此開始。
    pub cursor: u64,
    pub size: u64,
    pub reset: bool,
    pub more: bool,
    pub events: Vec<Event>,
    /// 與 `events` 等長：每則事件所在紀錄行的行首位元組偏移（預讀產生的事件為 `None`），供無 `uuid` 的 CLI 計算 `event_key`。
    pub offsets: Vec<Option<u64>>,
    /// 這一頁開頭之前還有幾輪（還沒讀進來的部分；回退丟掉的不算）：知道的時候才有。
    pub rounds_before: Option<u64>,
}

/// 把原生紀錄的一行整理成事件；每個 CLI 的紀錄外掛各有一個實作（`Harness::parser`），共用同一套視窗讀取。
pub trait LineParser {
    /// 團隊持久化需要原始回覆；一般會話保留各外掛原有的顯示上限。
    fn retain_full_replies(&mut self) {}

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>);

    /// 同 `parse_line`，另外知道這一行的行首在檔案裡的位置。
    fn parse_line_at(&mut self, _offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        self.parse_line(raw, out);
    }

    /// 讀取視窗前，先以視窗之前最多這麼多位元組的完整行建立解析狀態（不輸出事件），
    /// 讓跨頁的工具呼叫與結果對得上；0 表示不預讀。
    fn prime_bytes(&self) -> u64 {
        0
    }

    /// 預讀結束、開始解析視窗時呼叫；`fresh` 表示前端沒有更早的狀態（初始視窗、重置或往前分頁）。
    fn primed(&mut self, _fresh: bool, _out: &mut Vec<Event>) {}
}

/// 外掛給的解析器（`Harness::parser`）照樣能交給 `read_with`。
impl LineParser for Box<dyn LineParser + '_> {
    fn retain_full_replies(&mut self) {
        self.as_mut().retain_full_replies();
    }

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        self.as_mut().parse_line(raw, out);
    }

    fn parse_line_at(&mut self, offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        self.as_mut().parse_line_at(offset, raw, out);
    }

    fn prime_bytes(&self) -> u64 {
        self.as_ref().prime_bytes()
    }

    fn primed(&mut self, fresh: bool, out: &mut Vec<Event>) {
        self.as_mut().primed(fresh, out);
    }
}

/// 借給 `read_with` 的解析器：讀完之後外掛還看得到它記下的東西（例如 Claude 的第一個分界在哪一行）。
impl<P: LineParser + ?Sized> LineParser for &mut P {
    fn retain_full_replies(&mut self) {
        (**self).retain_full_replies();
    }

    fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
        (**self).parse_line(raw, out);
    }

    fn parse_line_at(&mut self, offset: u64, raw: &[u8], out: &mut Vec<Event>) {
        (**self).parse_line_at(offset, raw, out);
    }

    fn prime_bytes(&self) -> u64 {
        (**self).prime_bytes()
    }

    fn primed(&mut self, fresh: bool, out: &mut Vec<Event>) {
        (**self).primed(fresh, out);
    }
}

/// 增量讀取（`Window::After`）剛解析好的結果留多久給同時在看的其他連線共用。
const SHARE_FOR: std::time::Duration = std::time::Duration::from_secs(3);
/// 完整頁（`Window::Tail`／`Window::Before`）熱快取的頁數上限。
const PAGE_CACHE_MAX_ENTRIES: usize = 32;
/// 完整頁熱快取跨所有項目的事件總數上限，限制常駐記憶體。
const PAGE_CACHE_MAX_EVENTS: usize = 32_000;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct SharedKey {
    path: PathBuf,
    window: Window,
    variant: String,
    identity: Option<(u64, u64)>,
    len: u64,
    modified: Option<std::time::SystemTime>,
}

type SharedSlot = std::sync::Arc<std::sync::OnceLock<Result<Page, (io::ErrorKind, String)>>>;

struct LruEntry {
    slot: SharedSlot,
    /// 已計入 `total_events` 的事件數；首次解析尚未完成時為 `None`。
    accounted_events: Option<usize>,
    last_tick: u64,
}

#[derive(Default)]
struct SharedCacheInner {
    recent_after: HashMap<SharedKey, (std::time::Instant, SharedSlot)>,
    pages: HashMap<SharedKey, LruEntry>,
    total_events: usize,
    tick: u64,
}

impl SharedCacheInner {
    fn next_tick(&mut self) -> u64 {
        self.tick = self.tick.wrapping_add(1);
        self.tick
    }

    fn remove_page(&mut self, key: &SharedKey) -> Option<LruEntry> {
        let removed = self.pages.remove(key)?;
        if let Some(count) = removed.accounted_events {
            self.total_events = self.total_events.saturating_sub(count);
        }
        Some(removed)
    }

    fn evict_lru_page(&mut self) -> bool {
        let Some(oldest_key) = self
            .pages
            .iter()
            .min_by_key(|(_, entry)| entry.last_tick)
            .map(|(key, _)| key.clone())
        else {
            return false;
        };
        self.remove_page(&oldest_key).is_some()
    }

    fn evict_lru_accounted_except(&mut self, keep: &SharedKey) -> bool {
        let Some(oldest_key) = self
            .pages
            .iter()
            .filter(|(key, entry)| *key != keep && entry.accounted_events.unwrap_or(0) > 0)
            .min_by_key(|(_, entry)| entry.last_tick)
            .map(|(key, _)| key.clone())
        else {
            return false;
        };
        self.remove_page(&oldest_key).is_some()
    }
}

#[derive(Default)]
struct SharedCache {
    inner: std::sync::Mutex<SharedCacheInner>,
}

#[cfg(unix)]
fn file_identity(meta: &std::fs::Metadata) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    Some((meta.dev(), meta.ino()))
}

#[cfg(not(unix))]
fn file_identity(_meta: &std::fs::Metadata) -> Option<(u64, u64)> {
    None
}

impl SharedCache {
    fn read_at(
        &self,
        path: &Path,
        window: Window,
        variant: &str,
        at: std::time::Instant,
        read: impl FnOnce() -> io::Result<Page>,
    ) -> io::Result<Page> {
        let Ok(meta) = std::fs::metadata(path) else {
            return read();
        };
        let key = SharedKey {
            path: path.to_path_buf(),
            window,
            variant: variant.to_string(),
            identity: file_identity(&meta),
            len: meta.len(),
            modified: meta.modified().ok(),
        };
        if matches!(window, Window::After(_)) {
            let slot = {
                let mut inner = self.inner.lock().unwrap();
                inner
                    .recent_after
                    .retain(|_, (born, _)| at.saturating_duration_since(*born) < SHARE_FOR);
                let (_, slot) = inner
                    .recent_after
                    .entry(key.clone())
                    .or_insert_with(|| (at, SharedSlot::default()));
                std::sync::Arc::clone(slot)
            };
            let mut parsed = false;
            let result = slot.get_or_init(|| {
                parsed = true;
                read().map_err(|error| (error.kind(), error.to_string()))
            });
            if parsed && result.is_err() {
                let mut inner = self.inner.lock().unwrap();
                if inner
                    .recent_after
                    .get(&key)
                    .is_some_and(|(_, current)| std::sync::Arc::ptr_eq(current, &slot))
                {
                    inner.recent_after.remove(&key);
                }
            }
            crate::metrics::metrics().parse(!parsed);
            return result
                .clone()
                .map_err(|(kind, message)| io::Error::new(kind, message));
        }

        let slot = {
            let mut inner = self.inner.lock().unwrap();
            let tick = inner.next_tick();
            if let Some(entry) = inner.pages.get_mut(&key) {
                entry.last_tick = tick;
                std::sync::Arc::clone(&entry.slot)
            } else {
                // 同一份紀錄檔增長或被取代後，舊長度的 Tail 項目不可能再次命中，先行回收以免擠掉其他閒置會話。
                if matches!(window, Window::Tail) {
                    let stale_keys: Vec<SharedKey> = inner
                        .pages
                        .keys()
                        .filter(|existing| {
                            existing.window == Window::Tail
                                && existing.path == key.path
                                && existing.variant == key.variant
                        })
                        .cloned()
                        .collect();
                    for stale in stale_keys {
                        inner.remove_page(&stale);
                    }
                }
                while inner.pages.len() >= PAGE_CACHE_MAX_ENTRIES {
                    if !inner.evict_lru_page() {
                        break;
                    }
                }
                let slot = SharedSlot::default();
                inner.pages.insert(
                    key.clone(),
                    LruEntry {
                        slot: std::sync::Arc::clone(&slot),
                        accounted_events: None,
                        last_tick: tick,
                    },
                );
                slot
            }
        };

        let mut parsed = false;
        let result = slot.get_or_init(|| {
            parsed = true;
            read().map_err(|error| (error.kind(), error.to_string()))
        });
        if parsed {
            let mut inner = self.inner.lock().unwrap();
            match result {
                Err(_) => {
                    if inner
                        .pages
                        .get(&key)
                        .is_some_and(|entry| std::sync::Arc::ptr_eq(&entry.slot, &slot))
                    {
                        inner.remove_page(&key);
                    }
                }
                Ok(page) if page.events.len() > PAGE_CACHE_MAX_EVENTS => {
                    if inner
                        .pages
                        .get(&key)
                        .is_some_and(|entry| std::sync::Arc::ptr_eq(&entry.slot, &slot))
                    {
                        inner.remove_page(&key);
                    }
                }
                Ok(page) => {
                    let count = page.events.len();
                    let accounted = if let Some(entry) = inner.pages.get_mut(&key) {
                        if std::sync::Arc::ptr_eq(&entry.slot, &slot)
                            && entry.accounted_events.is_none()
                        {
                            entry.accounted_events = Some(count);
                            true
                        } else {
                            false
                        }
                    } else {
                        false
                    };
                    if accounted {
                        inner.total_events += count;
                        while inner.total_events > PAGE_CACHE_MAX_EVENTS {
                            if !inner.evict_lru_accounted_except(&key) {
                                break;
                            }
                        }
                    }
                }
            }
        }
        crate::metrics::metrics().parse(!parsed);
        result
            .clone()
            .map_err(|(kind, message)| io::Error::new(kind, message))
    }

    fn clear(&self) {
        let mut inner = self.inner.lock().unwrap();
        inner.recent_after.clear();
        inner.pages.clear();
        inner.total_events = 0;
    }
}

fn shared_cache() -> &'static SharedCache {
    static CACHE: std::sync::OnceLock<SharedCache> = std::sync::OnceLock::new();
    CACHE.get_or_init(SharedCache::default)
}

/// 清除對話紀錄的共用解析快取（在「清除解析缓存」、回退索引重置或模型價格更新時一併呼叫）。
pub fn clear_shared_cache() {
    shared_cache().clear();
}

/// 好幾個頁面（電腦與手機）在看同一份紀錄，或切換回未變動的會話／重新整理頁面時共用解析結果：
/// - `Window::After` 維持短時間（`SHARE_FOR`）單飛共用，避免歷史增量切片長期留存；
/// - `Window::Tail` 與 `Window::Before` 以有界 LRU 快取保存（同時限制頁數與事件總數，並核對檔案
///   `(dev, ino)`、大小與修改時間），正在解析的鍵由後到呼叫者等待同一個 `OnceLock` 完成。
/// 每條連線之後各自附掛來源標記、序列化與壓縮自己的那一份。
pub fn shared_read(
    path: &Path,
    window: Window,
    variant: &str,
    read: impl FnOnce() -> io::Result<Page>,
) -> io::Result<Page> {
    shared_cache().read_at(path, window, variant, std::time::Instant::now(), read)
}

/// 以指定的解析器依視窗讀取任一種 JSONL 紀錄（初始視窗、游標之後、某位置之前）。
pub fn read_with(
    path: &Path,
    window: Window,
    limits: &Limits,
    mut parser: impl LineParser,
) -> io::Result<Page> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let end = last_newline(&mut file, size)?.map_or(0, |position| position + 1);
    let (start, stop, reset) = match window {
        Window::After(from) if from <= size && end.saturating_sub(from) <= limits.catch_up => {
            (from, end.max(from), false)
        }
        Window::After(_) => (
            window_start(&mut file, size.saturating_sub(limits.window), end)?,
            end,
            true,
        ),
        Window::Tail => (
            window_start(&mut file, size.saturating_sub(limits.window), end)?,
            end,
            false,
        ),
        Window::Before(until) => {
            let stop = until.min(end);
            (
                window_start(&mut file, stop.saturating_sub(limits.window), stop)?,
                stop,
                false,
            )
        }
    };
    let mut events = Vec::new();
    let mut offsets = Vec::new();
    if stop > start {
        let prime = parser.prime_bytes();
        if prime > 0 && start > 0 {
            let from = window_start(&mut file, start.saturating_sub(prime), start)?;
            prime_range(&mut file, from, start, limits.line, &mut parser)?;
            let fresh = reset || !matches!(window, Window::After(_));
            let before = events.len();
            parser.primed(fresh, &mut events);
            offsets.extend(std::iter::repeat_n(None, events.len() - before));
        }
        parse_range_located(
            &mut file,
            start,
            stop,
            limits.line,
            &mut parser,
            &mut events,
            &mut offsets,
        )?;
    }
    Ok(Page {
        start,
        cursor: stop,
        size,
        reset,
        more: start > 0,
        events,
        offsets,
        rounds_before: None,
    })
}

/// 往前讀到至少 `wanted` 則提問（工作中插入的話不算）：從 `until` 往前一頁一頁接上去
/// （每一頁照原本的方式讀），讀到這麼多則、讀到開頭或讀過 `budget` 位元組就停。工具輸出、
/// 截圖多的對話一頁常常只有一兩則訊息，跳轉點一次多 20 輪靠它一次讀完。
///
/// `own` 是另外要讀到的「你自己打的訊息」則數（統籌頁的「对话」分頁）：Tap-Code 送給統籌的團隊通知、說明、
/// 驗證結果、看守都不算（[leader_own_prompt]），兩個條件都滿足才停。0 是不看這一項。
pub fn read_prompts(
    read: impl FnMut(Window) -> io::Result<Page>,
    until: u64,
    wanted: usize,
    own: usize,
    budget: u64,
) -> io::Result<Page> {
    let mut count = 0;
    let mut owned = OwnCount::default();
    read_back(read, until, budget, |events, _| {
        count += prompt_count(events);
        if own > 0 {
            owned.add(events);
        }
        count >= wanted && owned.counted >= own
    })
}

/// 往前一頁一頁數你自己打的訊息（新的一頁在前）。工作中插入的你的訊息（`Event::Queued`）要等讀到它那一輪的開頭（比它
/// 更早的提問或命令）才算：頁面不把插入的訊息當一輪的開頭，那一輪的開頭還沒讀進來時兩個分頁都不畫它。
#[derive(Default)]
struct OwnCount {
    counted: usize,
    /// 已讀到、還在等那一輪開頭的插入訊息。
    pending: usize,
}

impl OwnCount {
    fn add(&mut self, events: &[Event]) {
        let first = events
            .iter()
            .position(|event| matches!(event, Event::User { .. } | Event::Command { .. }));
        // 這一頁有提問：比它更晚（更新一頁）等著的插入訊息，那一輪的開頭就在這裡或更晚，現在算得了。
        if first.is_some() {
            self.counted += std::mem::take(&mut self.pending);
        }
        for (index, event) in events.iter().enumerate() {
            match event {
                Event::User { text, origin, .. } if is_own_prompt(text, origin.as_ref()) => {
                    self.counted += 1
                }
                Event::Command { .. } => self.counted += 1,
                Event::Queued { text, origin, .. } if is_own_prompt(text, origin.as_ref()) => {
                    if first.is_some_and(|first| first < index) {
                        self.counted += 1;
                    } else {
                        self.pending += 1;
                    }
                }
                _ => {}
            }
        }
    }
}

/// 往前讀到紀錄檔的 `to` 這個位置（那一行也讀進來）：對話搜尋「全部记录」的結果在還沒讀進來的
/// 地方時，一次讀到那一處，不必一頁一頁地點。讀到開頭或讀過 `budget` 位元組就停，不夠的由前端再讀。
pub fn read_to(
    read: impl FnMut(Window) -> io::Result<Page>,
    until: u64,
    to: u64,
    budget: u64,
) -> io::Result<Page> {
    read_back(read, until, budget, |_, start| start <= to)
}

/// 從 `until` 往前一頁一頁接上去（每一頁照原本的方式讀），`enough` 看了新讀到的那一頁（事件與它從
/// 哪裡開始）說夠了、讀到開頭或讀過 `budget` 位元組就停。
fn read_back(
    mut read: impl FnMut(Window) -> io::Result<Page>,
    until: u64,
    budget: u64,
    mut enough: impl FnMut(&[Event], u64) -> bool,
) -> io::Result<Page> {
    let mut page = read(Window::Before(until))?;
    let mut done = enough(&page.events, page.start);
    while !done && page.more && page.cursor - page.start < budget {
        let earlier = read(Window::Before(page.start))?;
        if earlier.start >= page.start {
            break;
        }
        done = enough(&earlier.events, earlier.start);
        let mut events = earlier.events;
        events.append(&mut page.events);
        let mut offsets = earlier.offsets;
        offsets.append(&mut page.offsets);
        page = Page {
            start: earlier.start,
            more: earlier.more,
            rounds_before: earlier.rounds_before,
            events,
            offsets,
            ..page
        };
    }
    Ok(page)
}

/// 跳轉點的大綱裡的一輪：你的提問在紀錄檔的哪裡、什麼時候、說了什麼（只留開頭）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OutlinePrompt {
    pub offset: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    pub text: String,
}

/// 跳轉點的大綱：讀的是哪一份對話（換了對話時頁面認得出手上的不算數）與那幾輪的提問。
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Outline {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    pub prompts: Vec<OutlinePrompt>,
}

/// 大綱裡每一則提問最多留幾個字（跳轉點只寫開頭）。
const OUTLINE_TEXT: usize = 300;

/// `before` 之前最後 `limit` 輪的提問（丟掉的分支裡的不算），照先後：跳轉點不必把那幾輪的內容
/// 都讀進來，就寫得出前面每一輪問了什麼。用回退掃描記下的每一輪開頭，只讀那幾行。
pub fn outline(
    path: &Path,
    rules: &crate::rewinds::Rules<'_>,
    parser: &mut dyn LineParser,
    before: u64,
    limit: usize,
) -> io::Result<Vec<OutlinePrompt>> {
    let abandoned = crate::rewinds::scan(path, rules)?;
    let starts = crate::rewinds::round_starts(path, before, &abandoned);
    let mut file = File::open(path)?;
    let mut prompts = Vec::new();
    for &offset in &starts[starts.len().saturating_sub(limit)..] {
        file.seek(SeekFrom::Start(offset))?;
        let mut raw = Vec::new();
        BufReader::new((&mut file).take(LINE_LIMIT as u64)).read_until(b'\n', &mut raw)?;
        let mut out = Vec::new();
        parser.parse_line_at(offset, &raw, &mut out);
        let prompt = out.into_iter().find_map(|event| match event {
            Event::User { at, text, .. } => Some(OutlinePrompt {
                offset,
                at,
                text: keep_head(text.trim(), OUTLINE_TEXT),
            }),
            _ => None,
        });
        // 讀不出字的那一輪（那一行太長、寫法認不得）也占一列：頁面照輪次排，少一列後面的就錯開了。
        prompts.push(prompt.unwrap_or(OutlinePrompt {
            offset,
            at: None,
            text: String::new(),
        }));
    }
    Ok(prompts)
}

/// 有幾輪：提問的則數。工作中插入的話不算（跳轉點把它縮在那一輪底下）。
fn prompt_count(events: &[Event]) -> usize {
    events
        .iter()
        .filter(|event| matches!(event, Event::User { .. }))
        .count()
}

/// 你自己打的訊息幾則：[leader_own_prompt] 認得的提問與工作中插入的訊息（頁面把插入了你的訊息的那一輪也放在「对话」），加上你下的「/」命令（統籌頁把有命令的一輪也放在「对话」）。[prompt_count] 照舊不算插入的。往前讀時照
/// [OwnCount] 數（插入的要等讀到那一輪的開頭），這裡是一頁裡全部算進去的版本，給測試對照。
#[cfg(test)]
fn own_prompt_count(events: &[Event]) -> usize {
    events
        .iter()
        .filter(|event| match event {
            Event::User { text, origin, .. } | Event::Queued { text, origin, .. } => {
                is_own_prompt(text, origin.as_ref())
            }
            Event::Command { .. } => true,
            _ => false,
        })
        .count()
}

/// 優先依後端附掛的 `origin` 判斷是不是使用者自己的訊息；舊紀錄或無來源標記時退回文字規則。
pub fn is_own_prompt(text: &str, origin: Option<&crate::message_origin::MessageOrigin>) -> bool {
    match origin {
        Some(origin) => origin.source == crate::message_origin::OriginSource::User,
        None => leader_own_prompt(text),
    }
}

// 統籌收到的訊息裡自動接上的段落的開頭：新版由 `teams::headers` 集中定義，同時相容舊版 `【Tap-Code …】` 與直接送達的驗證結果。
/// 統籌的團隊說明後面接著你的字時，中間的分隔行（teams.rs 的 `briefing_for`）。
const USER_LINE: &str = "以下是用户的消息：";

/// 舊紀錄裡直接送達的驗證結果：第一行是「[验证结果] 名稱 · 通过|失败|已中断」，後面可以再接「 · 用时 N 分钟」。
fn legacy_direct_verify(text: &str) -> bool {
    let Some(rest) = text.strip_prefix("[验证结果]") else {
        return false;
    };
    if !rest.starts_with(char::is_whitespace) {
        return false;
    }
    let line = rest.split('\n').next().unwrap_or("").trim_end_matches('\r');
    ["通过", "通過", "失败", "失敗", "已中断", "已中斷"]
        .iter()
        .any(|status| {
            let mark = format!(" · {status}");
            line.ends_with(&mark)
                || [(" · 用时 ", " 分钟"), (" · 用時 ", " 分鐘")]
                    .iter()
                    .any(|(used, unit)| {
                        line.find(&format!("{mark}{used}")).is_some_and(|at| {
                            line.ends_with(unit) && line[at..].matches(" · ").count() == 2
                        })
                    })
        })
}

/// 統籌收到的這一則是不是你自己打的（統籌頁的「对话」分頁那一種）。規則與頁面的
/// `app/lib/logic/team_session.dart` 的 `leaderPrompt`、`leaderTabOf` 一致，兩邊用同一份案例測試
/// （`app/test/fixtures/leader_prompt_cases.json`）：
/// - 不是自動接上的開頭（新舊兩套標頭與舊版驗證結果）：你打的字；
/// - 自動接上的段落後面有「以下是用户的消息：」：後面有字、而且不是驗證結果時是你打的字；
/// - 其他（只有通知、看守、驗證結果，或拆開送出的說明）：不是。
///
/// 頁面另外把「你從這個頁面送出、內容剛好是這種開頭」的也算你的（它記得自己送過什麼），後端沒有這份資訊，不算。
pub fn leader_own_prompt(text: &str) -> bool {
    let tap = crate::teams::headers::starts_with_auto_head(text) || legacy_direct_verify(text);
    if !tap {
        return true;
    }
    let Some(at) = text.find(USER_LINE) else {
        return false;
    };
    let body = text[at + USER_LINE.len()..].trim_start();
    if crate::teams::headers::starts_with_verify_head(body) || legacy_direct_verify(body) {
        return false;
    }
    !body.trim().is_empty()
}

/// 解析 `from..to` 裡的完整行（`from` 是行首），事件放進 `out`，並同步記錄行首位元組偏移。
pub(crate) fn parse_range_located<P: LineParser + ?Sized>(
    file: &mut File,
    from: u64,
    to: u64,
    limit: usize,
    parser: &mut P,
    out: &mut Vec<Event>,
    offsets: &mut Vec<Option<u64>>,
) -> io::Result<()> {
    if to <= from {
        return Ok(());
    }
    file.seek(SeekFrom::Start(from))?;
    let reader = BufReader::with_capacity(64 * 1024, file.take(to - from));
    for_each_line_from(reader, limit, from, |offset, line| {
        let before = out.len();
        parser.parse_line_at(offset, line, out);
        offsets.extend(std::iter::repeat_n(Some(offset), out.len() - before));
        true
    })?;
    Ok(())
}

/// 預讀：照 `from..to` 裡的完整行建立解析狀態，事件不留。
pub(crate) fn prime_range<P: LineParser + ?Sized>(
    file: &mut File,
    from: u64,
    to: u64,
    limit: usize,
    parser: &mut P,
) -> io::Result<()> {
    if to <= from {
        return Ok(());
    }
    file.seek(SeekFrom::Start(from))?;
    let reader = BufReader::with_capacity(64 * 1024, file.take(to - from));
    let mut ignored = Vec::new();
    for_each_line_from(reader, limit, from, |offset, line| {
        parser.parse_line_at(offset, line, &mut ignored);
        ignored.clear();
        true
    })?;
    Ok(())
}

/// `low..stop` 裡最後一個含有 `needle` 的行從哪裡開始（`low` 是行首）：從尾端往回一段一段讀，找到就停，
/// 要找的多半就在 `stop` 前面幾行。沒有時是 `None`。
pub(crate) fn last_line_with(
    file: &mut File,
    low: u64,
    stop: u64,
    needle: &[u8],
) -> io::Result<Option<u64>> {
    let mut buffer = vec![0u8; 64 * 1024];
    // 後面那一段開頭的幾個位元組：跨在兩段之間的 `needle` 也找得到。
    let mut seam = Vec::new();
    let mut found = None;
    let mut end = stop;
    while end > low {
        let begin = end.saturating_sub(buffer.len() as u64).max(low);
        let length = (end - begin) as usize;
        file.seek(SeekFrom::Start(begin))?;
        file.read_exact(&mut buffer[..length])?;
        let chunk = &buffer[..length];
        if found.is_none() {
            let overlap = length.saturating_sub(needle.len().saturating_sub(1));
            let mut joined = chunk[overlap..].to_vec();
            joined.extend_from_slice(&seam);
            found = memchr::memmem::rfind(&joined, needle)
                .map(|index| begin + (overlap + index) as u64)
                .or_else(|| memchr::memmem::rfind(chunk, needle).map(|index| begin + index as u64));
            seam = chunk[..needle.len().saturating_sub(1).min(length)].to_vec();
        }
        if let Some(at) = found {
            // 那一行的行首：它前面最後一個換行之後；這一段裡沒有就再往前讀。
            let before = &chunk[..(at.saturating_sub(begin) as usize).min(length)];
            if let Some(index) = memchr::memrchr(b'\n', before) {
                return Ok(Some(begin + index as u64 + 1));
            }
        }
        end = begin;
    }
    Ok(found.map(|_| low))
}

/// 視窗起點：`low` 之後的第一個行首；若視窗內沒有行首（單行比視窗還長），
/// 改從結尾那一行的行首開始，確保往前分頁一定會前進。
pub(crate) fn window_start(file: &mut File, low: u64, stop: u64) -> io::Result<u64> {
    if stop == 0 {
        return Ok(0);
    }
    let start = if low == 0 {
        0
    } else {
        next_newline(file, low - 1, stop)?.map_or(stop, |position| position + 1)
    };
    if start < stop {
        return Ok(start);
    }
    Ok(last_newline(file, stop - 1)?.map_or(0, |position| position + 1))
}

/// `[from, stop)` 中第一個換行的位置。
pub(crate) fn next_newline(file: &mut File, from: u64, stop: u64) -> io::Result<Option<u64>> {
    let mut buffer = vec![0u8; 64 * 1024];
    let mut position = from;
    file.seek(SeekFrom::Start(position))?;
    while position < stop {
        let wanted = buffer.len().min((stop - position) as usize);
        let read = file.read(&mut buffer[..wanted])?;
        if read == 0 {
            break;
        }
        if let Some(index) = buffer[..read].iter().position(|&byte| byte == b'\n') {
            return Ok(Some(position + index as u64));
        }
        position += read as u64;
    }
    Ok(None)
}

/// `[0, stop)` 中最後一個換行的位置；從尾端往回分段讀取。
fn last_newline(file: &mut File, stop: u64) -> io::Result<Option<u64>> {
    let mut buffer = vec![0u8; 64 * 1024];
    let mut stop = stop;
    while stop > 0 {
        let start = stop.saturating_sub(buffer.len() as u64);
        let length = (stop - start) as usize;
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(&mut buffer[..length])?;
        if let Some(index) = buffer[..length].iter().rposition(|&byte| byte == b'\n') {
            return Ok(Some(start + index as u64));
        }
        stop = start;
    }
    Ok(None)
}

/// 逐行讀取，只交出以換行結尾的完整行；超過上限的行略過，不會整行留在記憶體。
/// 回呼傳回 `false` 時提早結束。
pub(crate) fn for_each_line(
    reader: impl BufRead,
    limit: usize,
    mut each: impl FnMut(&[u8]) -> bool,
) -> io::Result<()> {
    for_each_line_from(reader, limit, 0, |_, line| each(line)).map(|_| ())
}

/// 同 `for_each_line`，另外交出每一行行首的位置（`start` 是讀取起點在檔案裡的位置）；
/// 傳回最後一個完整行之後的位置。
pub(crate) fn for_each_line_from(
    mut reader: impl BufRead,
    limit: usize,
    start: u64,
    mut each: impl FnMut(u64, &[u8]) -> bool,
) -> io::Result<u64> {
    let mut line = Vec::new();
    let mut oversized = false;
    let mut position = start;
    let mut line_start = start;
    loop {
        let (consumed, complete) = {
            let buffer = reader.fill_buf()?;
            if buffer.is_empty() {
                return Ok(line_start);
            }
            match buffer.iter().position(|&byte| byte == b'\n') {
                Some(index) => {
                    if !oversized && line.len() + index <= limit {
                        line.extend_from_slice(&buffer[..index]);
                    } else {
                        oversized = true;
                    }
                    (index + 1, true)
                }
                None => {
                    if !oversized && line.len() + buffer.len() <= limit {
                        line.extend_from_slice(buffer);
                    } else {
                        oversized = true;
                        line.clear();
                    }
                    (buffer.len(), false)
                }
            }
        };
        reader.consume(consumed);
        position += consumed as u64;
        if complete {
            let next = oversized || line.is_empty() || each(line_start, &line);
            line.clear();
            oversized = false;
            line_start = position;
            if !next {
                return Ok(line_start);
            }
        }
    }
}

/// 一則回覆：用的模型、token 與依標價估算的費用（查不到價格時是 None）。
struct Reply {
    model: String,
    tokens: Tokens,
    cost: Option<f64>,
}

/// 一輪裡各則回覆的用量與費用。查不到價格的回覆讓整輪不顯示費用（避免少算）。
#[derive(Default)]
pub(crate) struct TurnCosts {
    replies: HashMap<String, Reply>,
    /// 沒有訊息 ID 的回覆無法去重，直接累加。
    loose: Vec<Reply>,
}

impl TurnCosts {
    /// 同一則回覆（訊息 ID）寫好幾行時，用量逐行更新：留最後一行。
    pub(crate) fn put(&mut self, key: &str, model: &str, tokens: Tokens, cost: Option<f64>) {
        let reply = Reply {
            model: model.to_string(),
            tokens,
            cost,
        };
        if key.is_empty() {
            self.loose.push(reply);
        } else {
            self.replies.insert(key.to_string(), reply);
        }
    }

    pub(crate) fn add(&mut self, model: &str, tokens: Tokens, cost: Option<f64>) {
        self.put("", model, tokens, cost);
    }

    /// 這一輪的合計：費用（取到 1e-6 美元）與用量（token、回覆次數、費用依類別拆開），並清空
    /// 準備下一輪。有回覆查不到價格時，費用與拆開的費用都省略，token 照給。
    pub(crate) fn take(&mut self) -> (Option<f64>, Option<TurnTokens>) {
        let taken = std::mem::take(self);
        let replies: Vec<Reply> = taken.replies.into_values().chain(taken.loose).collect();
        if replies.is_empty() {
            return (None, None);
        }
        let priced = replies.iter().all(|reply| reply.cost.is_some());
        let mut tokens = Tokens::default();
        let mut costs = priced.then(CostSplit::default);
        for reply in &replies {
            tokens.add(&reply.tokens);
            if let (Some(sum), Some(split)) = (
                costs.as_mut(),
                cost_split(&reply.model, &reply.tokens, reply.cost),
            ) {
                sum.add(&split);
            }
        }
        let cost = priced.then(|| usd(replies.iter().filter_map(|reply| reply.cost).sum()));
        let usage = TurnTokens {
            tokens,
            replies: replies.len() as u64,
            costs,
        };
        (cost, Some(usage))
    }

    pub(crate) fn clear(&mut self) {
        *self = Self::default();
    }
}

/// 一輪的輸出速度（tok/s）：每個 API 請求從送出到回覆最後一段寫下的時間，與回覆的輸出 token
/// （含思考）。含等第一個 token 的時間，所以比純生成的速度低一點；太短的請求（不到半秒或不到
/// 50 個 token）誤差太大，不算。
#[derive(Debug, Clone, Default)]
pub(crate) struct TurnSpeed {
    /// 請求 ID → 送出的時間（毫秒）。
    sent: HashMap<String, u64>,
    /// 這一輪的請求 → (送出, 最後一段寫下, 輸出 token)。
    replies: HashMap<String, (u64, u64, u64)>,
    /// 沒有請求 ID 的（Codex）：直接累計的 token 與毫秒。
    loose: (u64, u64),
}

impl TurnSpeed {
    const MIN_MS: u64 = 500;
    const MIN_TOKENS: u64 = 50;

    pub(crate) fn sent(&mut self, id: &str, at: u64) {
        // 只會引用到最近的請求；留太多沒有用。
        if self.sent.len() >= 512 {
            self.sent.clear();
        }
        self.sent.insert(id.to_string(), at);
    }

    pub(crate) fn reply(&mut self, request: &str, at: u64, output: u64) {
        let Some(&start) = self.sent.get(request) else {
            return;
        };
        let entry = self
            .replies
            .entry(request.to_string())
            .or_insert((start, at, 0));
        entry.1 = entry.1.max(at);
        entry.2 = entry.2.max(output);
    }

    /// 一個請求（Codex：從模型拿到輸入到回報用量）花了 `ms`、輸出 `output` 個 token。
    pub(crate) fn add(&mut self, ms: u64, output: u64) {
        if ms >= Self::MIN_MS && output >= Self::MIN_TOKENS {
            self.loose.0 += output;
            self.loose.1 += ms;
        }
    }

    /// 這一輪的速度（取整數），並清空準備下一輪。
    pub(crate) fn take(&mut self) -> Option<f64> {
        let (tokens, ms) = self
            .replies
            .values()
            .map(|&(start, end, output)| (output, end.saturating_sub(start)))
            .filter(|&(output, ms)| ms >= Self::MIN_MS && output >= Self::MIN_TOKENS)
            .fold(self.loose, |(tokens, total), (output, ms)| {
                (tokens + output, total + ms)
            });
        self.clear();
        (ms > 0).then(|| (tokens as f64 * 1000.0 / ms as f64).round())
    }

    pub(crate) fn clear(&mut self) {
        self.replies.clear();
        self.loose = (0, 0);
    }
}

/// 在工作目錄內的路徑改為相對路徑，手機上比較好讀。
pub(crate) fn relative(path: &str, cwd: Option<&str>) -> String {
    if let Some(cwd) = cwd.filter(|cwd| !cwd.is_empty()) {
        if cfg!(windows) || (crate::winpath::is_absolute(path) && crate::winpath::is_absolute(cwd))
        {
            let clean_path = crate::winpath::strip_verbatim(path);
            let clean_path = clean_path.trim_end_matches(crate::winpath::is_separator);
            let clean_cwd = crate::winpath::strip_verbatim(cwd);
            let clean_cwd = clean_cwd.trim_end_matches(crate::winpath::is_separator);
            if !clean_cwd.is_empty() {
                if crate::winpath::comparison_key(clean_path)
                    == crate::winpath::comparison_key(clean_cwd)
                {
                    return ".".into();
                }
                if crate::winpath::starts_with(clean_path, clean_cwd)
                    && clean_path.len() > clean_cwd.len()
                {
                    let rest = clean_path[clean_cwd.len()..]
                        .trim_start_matches(crate::winpath::is_separator);
                    if !rest.is_empty() {
                        return rest.into();
                    }
                }
            }
            return path.into();
        }
        let cwd = cwd.trim_end_matches('/');
        if !cwd.is_empty() {
            if path == cwd {
                return ".".into();
            }
            if let Some(rest) = path
                .strip_prefix(cwd)
                .and_then(|rest| rest.strip_prefix('/'))
                .filter(|rest| !rest.is_empty())
            {
                return rest.into();
            }
        }
    }
    path.into()
}

pub(crate) fn first_line(text: &str) -> String {
    text.lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or_default()
        .into()
}

pub(crate) fn first_short_string(input: &Value) -> String {
    input
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(_, value)| value.as_str())
        .map(str::trim)
        .find(|value| {
            !value.is_empty() && !value.contains('\n') && value.chars().count() <= SUMMARY_TEXT
        })
        .unwrap_or_default()
        .into()
}

pub(crate) struct Patch {
    pub(crate) hunks: Vec<Hunk>,
    pub(crate) added: u64,
    pub(crate) removed: u64,
    pub(crate) truncated: bool,
}

/// 新建檔案沒有差異時，以整份內容合成一段新增。
pub(crate) fn created(content: &str) -> Patch {
    let mut lines = content.split('\n').collect::<Vec<_>>();
    if content.is_empty() || content.ends_with('\n') {
        lines.pop();
    }
    let total = lines.len();
    let kept = total.min(DIFF_LINES);
    let hunks = if total == 0 {
        Vec::new()
    } else {
        vec![Hunk {
            old_start: 0,
            old_lines: 0,
            new_start: 1,
            new_lines: total as u64,
            lines: lines[..kept]
                .iter()
                .map(|line| {
                    let line = line.strip_suffix('\r').unwrap_or(line);
                    format!("+{}", keep_head(line, DIFF_LINE_CHARS))
                })
                .collect(),
        }]
    };
    Patch {
        hunks,
        added: total as u64,
        removed: 0,
        truncated: total > DIFF_LINES,
    }
}

pub(crate) fn join_output(stdout: &str, stderr: &str) -> String {
    let stdout = stdout.trim_end();
    let stderr = stderr.trim_end();
    match (stdout.is_empty(), stderr.is_empty()) {
        (_, true) => stdout.into(),
        (true, false) => stderr.into(),
        (false, false) => format!("{stdout}\n{stderr}"),
    }
}

pub(crate) fn number(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| {
        value
            .as_f64()
            .filter(|number| number.is_finite() && *number >= 0.0)
            .map(|number| number.round() as u64)
    })
}

pub(crate) fn text_field(value: &Value, key: &str) -> Option<String> {
    value[key]
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(String::from)
}

/// 去除 Claude Code 插入的 `<system-reminder>` 區段並修剪空白。
pub fn strip_reminders(text: &str) -> String {
    const OPEN: &str = "<system-reminder>";
    const CLOSE: &str = "</system-reminder>";
    let mut out = String::new();
    let mut rest = text;
    while let Some(start) = rest.find(OPEN) {
        out.push_str(&rest[..start]);
        rest = match rest[start..].find(CLOSE) {
            Some(end) => &rest[start + end + CLOSE.len()..],
            // 沒有結尾標籤：CLI 加的提醒一定成對（一行紀錄要嘛完整、要嘛沒寫），這是使用者自己打或貼
            // 進來的字，照原樣留著；丟掉的話後面的話會整段不見。
            None => {
                out.push_str(&rest[start..]);
                ""
            }
        };
    }
    out.push_str(rest);
    out.trim().to_string()
}

/// 還原對 `<pasted_content>` 標籤字樣插入的反斜線跳脫：
/// `<\pasted_content` → `<pasted_content`、`<\/pasted_content` → `</pasted_content`、
/// `<\/\pasted_content` → `</\pasted_content`（不更動原本的 `<\\pasted_content`）。
/// 以真實 2.1.347 錄製核對：標籤名不分大小寫，邊界比照 JS `\b` 僅認 ASCII 字母／數字／底線
/// （因此 `<\pasted_content标签>` 會還原，`<pasted_content_extra>` 不動）。
pub fn unescape_pasted_content_tag(text: &str) -> std::borrow::Cow<'_, str> {
    use std::borrow::Cow;
    const NEEDLE: &str = "<\\";
    const TAG: &[u8] = b"pasted_content";
    if !text.contains(NEEDLE) {
        return Cow::Borrowed(text);
    }
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut last = 0usize;
    let mut i = 0usize;
    while let Some(rel) = text[i..].find(NEEDLE) {
        let pos = i + rel;
        let after_bs = pos + NEEDLE.len();
        let name_start = if bytes.get(after_bs) == Some(&b'/') {
            if bytes.get(after_bs + 1) == Some(&b'\\') {
                after_bs + 2
            } else {
                after_bs + 1
            }
        } else {
            after_bs
        };
        let name_end = name_start + TAG.len();
        let name_matches =
            name_end <= bytes.len() && bytes[name_start..name_end].eq_ignore_ascii_case(TAG);
        let boundary_ok = name_matches
            && bytes
                .get(name_end)
                .is_none_or(|b| !b.is_ascii_alphanumeric() && *b != b'_');
        if boundary_ok {
            out.push_str(&text[last..pos + 1]);
            last = after_bs;
            i = name_end;
        } else {
            i = after_bs;
        }
    }
    if last == 0 {
        return Cow::Borrowed(text);
    }
    out.push_str(&text[last..]);
    Cow::Owned(out)
}

/// 去除終端控制序列（CSI、OSC、DCS 等）與其他控制字元，只保留換行與定位字元。
pub fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(character) = chars.next() {
        match character {
            '\u{1b}' => match chars.next() {
                Some('[') => skip_csi(&mut chars),
                Some(']') => skip_string(&mut chars, true),
                Some('P' | 'X' | '^' | '_') => skip_string(&mut chars, false),
                // 字元集選擇等：中介字元之後還有一個結尾字元。
                Some(' '..='/') => {
                    while chars.next_if(|next| (' '..='/').contains(next)).is_some() {}
                    chars.next();
                }
                _ => {}
            },
            '\u{9b}' => skip_csi(&mut chars),
            '\r' => {
                if chars.peek() != Some(&'\n') {
                    out.push('\n');
                }
            }
            '\n' | '\t' => out.push(character),
            other if other.is_control() => {}
            other => out.push(other),
        }
    }
    out
}

fn skip_csi(chars: &mut Peekable<Chars>) {
    for character in chars.by_ref() {
        if ('\u{40}'..='\u{7e}').contains(&character) {
            break;
        }
    }
}

fn skip_string(chars: &mut Peekable<Chars>, bell_ends: bool) {
    while let Some(character) = chars.next() {
        if bell_ends && character == '\u{7}' {
            break;
        }
        if character == '\u{1b}' {
            chars.next_if_eq(&'\\');
            break;
        }
    }
}

/// 帶樣式的輸出上限（位元組）；超過時只給純文字，避免一段輸出撐大整頁事件。
const STYLED_BYTES: usize = 64 * 1024;

/// 終端輸出的一小段：可見字元，或整理過的 SGR 參數（例如 `38;5;140`）。
enum Piece {
    Char(char),
    Sgr(String),
}

/// 保留顏色與粗細的終端輸出（例如 `/context` 的彩色格子）：其他控制序列照 `strip_ansi`
/// 去掉；SGR 只留白名單內的參數並改寫成標準寫法 `ESC [ 參數 m`，網頁照參數上色，不會
/// 把任何文字當成 HTML。去掉開頭的空行與結尾的空白，但保留第一行的縮排（欄位才對得齊），
/// 最多 `max` 個可見字元。完全沒有樣式時傳回 None，網頁改用純文字。
pub(crate) fn styled_output(text: &str, max: usize) -> Option<String> {
    let mut pieces = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(character) = chars.next() {
        match character {
            '\u{1b}' => match chars.next() {
                Some('[') => pieces.extend(read_sgr(&mut chars).map(Piece::Sgr)),
                Some(']') => skip_string(&mut chars, true),
                Some('P' | 'X' | '^' | '_') => skip_string(&mut chars, false),
                Some(' '..='/') => {
                    while chars.next_if(|next| (' '..='/').contains(next)).is_some() {}
                    chars.next();
                }
                _ => {}
            },
            '\u{9b}' => pieces.extend(read_sgr(&mut chars).map(Piece::Sgr)),
            '\r' => {
                if chars.peek() != Some(&'\n') {
                    pieces.push(Piece::Char('\n'));
                }
            }
            '\n' | '\t' => pieces.push(Piece::Char(character)),
            other if other.is_control() => {}
            other => pieces.push(Piece::Char(other)),
        }
    }
    if !pieces
        .iter()
        .any(|piece| matches!(piece, Piece::Sgr(params) if params != "0"))
    {
        return None;
    }
    // 開頭的空行不要；第一個有字的行連同縮排一起保留（空白與樣式維持原本的順序）。
    let mut kept = Vec::with_capacity(pieces.len());
    let mut line = Vec::new();
    let mut started = false;
    for piece in pieces {
        if started {
            kept.push(piece);
            continue;
        }
        match piece {
            // 空行：空白丟掉，樣式留著（後面的字還要用）。
            Piece::Char('\n') => kept.extend(
                line.drain(..)
                    .filter(|piece| matches!(piece, Piece::Sgr(_))),
            ),
            Piece::Char(character) if character.is_whitespace() => line.push(piece),
            Piece::Sgr(_) => line.push(piece),
            Piece::Char(_) => {
                started = true;
                kept.append(&mut line);
                kept.push(piece);
            }
        }
    }
    // 結尾的空白與收尾的重設都不必留。
    while let Some(last) = kept.last() {
        match last {
            Piece::Char(character) if !character.is_whitespace() => break,
            _ => {
                kept.pop();
            }
        }
    }
    let mut out = String::new();
    let mut count = 0;
    for piece in &kept {
        match piece {
            Piece::Sgr(params) => {
                out.push_str("\u{1b}[");
                out.push_str(params);
                out.push('m');
            }
            Piece::Char(character) => {
                if count == max {
                    out.push_str("\u{1b}[0m…");
                    break;
                }
                count += 1;
                out.push(*character);
            }
        }
    }
    (count > 0 && out.len() <= STYLED_BYTES).then_some(out)
}

/// 讀完一個 CSI 序列；是 SGR（結尾為 `m`）就傳回整理過的參數，其他序列（游標移動、清畫面、
/// 私有模式等）與整理後沒有參數的 SGR 傳回 None。
fn read_sgr(chars: &mut Peekable<Chars>) -> Option<String> {
    let mut raw = String::new();
    let mut plain = true;
    for character in chars.by_ref() {
        match character {
            '0'..='9' | ';' | ':' if raw.len() < 96 => raw.push(character),
            '\u{40}'..='\u{7e}' => {
                return if plain && character == 'm' {
                    sgr_params(&raw)
                } else {
                    None
                };
            }
            // 私有標記（`?`、`>`…）、中介字元或過長的參數：不是要保留的 SGR。
            _ => plain = false,
        }
    }
    None
}

/// SGR 參數的白名單：重設、粗體、淡色、斜體、底線、反白、刪除線與各自的關閉，16 色、
/// 256 色、24 位元的前景與背景色。數值超出範圍或不認得的參數略過；冒號子參數
/// （`38:2::r:g:b`、`4:3`）也改寫成分號的寫法。
fn sgr_params(raw: &str) -> Option<String> {
    let number = |text: &str| -> Option<u16> {
        if text.is_empty() {
            Some(0)
        } else {
            text.parse::<u16>().ok()
        }
    };
    let color = |base: u16, values: &[Option<u16>]| -> Option<String> {
        match values {
            [Some(5), Some(index), ..] if *index <= 255 => Some(format!("{base};5;{index}")),
            [Some(2), Some(red), Some(green), Some(blue), ..]
                if *red <= 255 && *green <= 255 && *blue <= 255 =>
            {
                Some(format!("{base};2;{red};{green};{blue}"))
            }
            _ => None,
        }
    };
    let mut kept: Vec<String> = Vec::new();
    let groups: Vec<&str> = raw.split(';').collect();
    let mut index = 0;
    while index < groups.len() {
        let group = groups[index];
        index += 1;
        if group.contains(':') {
            let parts: Vec<&str> = group.split(':').collect();
            match number(parts[0]) {
                Some(code @ (38 | 48)) => {
                    // ITU 的寫法在 2 後面多一個色彩空間欄位：38:2:<空間>:r:g:b。
                    let mut values: Vec<Option<u16>> =
                        parts[1..].iter().map(|part| number(part)).collect();
                    if values.first() == Some(&Some(2)) && values.len() >= 5 {
                        values.remove(1);
                    }
                    kept.extend(color(code, &values));
                }
                // 4:0 是關掉底線，其他（波浪、雙底線…）一律畫成一般底線。
                Some(4) => kept.push(if parts.get(1).and_then(|part| number(part)) == Some(0) {
                    "24".into()
                } else {
                    "4".into()
                }),
                _ => {}
            }
            continue;
        }
        let Some(code) = number(group) else {
            continue;
        };
        match code {
            0..=4 | 7 | 9 | 22..=24 | 27 | 29 | 30..=37 | 39..=47 | 49 | 90..=97 | 100..=107 => {
                kept.push(code.to_string())
            }
            38 | 48 => {
                let values: Vec<Option<u16>> = groups[index..]
                    .iter()
                    .take(4)
                    .map(|part| number(part))
                    .collect();
                let used = match values.first() {
                    Some(Some(5)) => 2,
                    Some(Some(2)) => 4,
                    _ => values.len(),
                };
                index += used;
                kept.extend(color(code, &values));
            }
            _ => {}
        }
    }
    (!kept.is_empty()).then(|| kept.join(";"))
}

/// 保留開頭最多 `max` 個字元，截斷時補上「…」。
pub fn keep_head(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((index, _)) => format!("{}…", &text[..index]),
        None => text.to_string(),
    }
}

/// 保留結尾最多 `max` 個字元，截斷時在前面補上「…」。
pub fn keep_tail(text: &str, max: usize) -> String {
    let count = text.chars().count();
    if count <= max {
        return text.to_string();
    }
    match text.char_indices().nth(count - max) {
        Some((index, _)) => format!("…{}", &text[index..]),
        None => text.to_string(),
    }
}

/// 解析 RFC 3339 時間（含小數秒與 Z/±hh:mm 時區），傳回 Unix 毫秒。
pub fn parse_timestamp(text: &str) -> Option<u64> {
    let bytes = text.as_bytes();
    let digits = |from: usize, to: usize| -> Option<i64> {
        let slice = bytes.get(from..to)?;
        if !slice.iter().all(u8::is_ascii_digit) {
            return None;
        }
        Some(
            slice
                .iter()
                .fold(0i64, |value, digit| value * 10 + i64::from(digit - b'0')),
        )
    };
    let separators = bytes.get(4) == Some(&b'-')
        && bytes.get(7) == Some(&b'-')
        && matches!(bytes.get(10), Some(b'T' | b't' | b' '))
        && bytes.get(13) == Some(&b':')
        && bytes.get(16) == Some(&b':');
    if !separators {
        return None;
    }
    let (year, month, day) = (digits(0, 4)?, digits(5, 7)?, digits(8, 10)?);
    let (hour, minute, second) = (digits(11, 13)?, digits(14, 16)?, digits(17, 19)?);
    if !(1..=12).contains(&month)
        || day < 1
        || day > days_in_month(year, month)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let mut index = 19;
    let mut millis = 0;
    if bytes.get(index) == Some(&b'.') {
        index += 1;
        let start = index;
        while bytes.get(index).is_some_and(u8::is_ascii_digit) {
            index += 1;
        }
        if index == start {
            return None;
        }
        for position in start..start + 3 {
            let digit = if position < index {
                i64::from(bytes[position] - b'0')
            } else {
                0
            };
            millis = millis * 10 + digit;
        }
    }
    let offset = match bytes.get(index) {
        Some(b'Z' | b'z') => {
            index += 1;
            0
        }
        Some(&sign @ (b'+' | b'-')) => {
            let hours = digits(index + 1, index + 3)?;
            let (minutes, end) = if bytes.get(index + 3) == Some(&b':') {
                (digits(index + 4, index + 6)?, index + 6)
            } else {
                (digits(index + 3, index + 5)?, index + 5)
            };
            if hours > 23 || minutes > 59 {
                return None;
            }
            index = end;
            let seconds = hours * 3600 + minutes * 60;
            if sign == b'+' {
                seconds
            } else {
                -seconds
            }
        }
        _ => return None,
    };
    if index != bytes.len() {
        return None;
    }
    let seconds =
        days_from_civil(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset;
    u64::try_from(seconds.checked_mul(1000)? + millis).ok()
}

fn days_in_month(year: i64, month: i64) -> i64 {
    match month {
        2 if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// 公曆日期距 1970-01-01 的天數（Howard Hinnant 的演算法）。
pub(crate) fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let month_index = (month + 9) % 12;
    let day_of_year = (153 * month_index + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era * 146_097 + day_of_era - 719_468
}

/// 點連結時找工作目錄只讀紀錄檔的最後這麼多（紀錄檔可能有幾百 MB，從頭讀要好幾秒）。
const TAIL: u64 = 16 * 1024 * 1024;

/// 紀錄檔最後 `TAIL` 位元組的讀取器，從下一個完整的行開始。
pub(crate) fn tail_reader(path: &Path) -> Option<BufReader<File>> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let mut reader = if len > TAIL {
        file.seek(SeekFrom::Start(len - TAIL)).ok()?;
        let mut reader = BufReader::with_capacity(64 * 1024, file);
        let mut partial = Vec::new();
        reader.read_until(b'\n', &mut partial).ok()?;
        reader
    } else {
        BufReader::with_capacity(64 * 1024, file)
    };
    let _ = reader.fill_buf();
    Some(reader)
}

/// 會話欄第二行寫的「正在做什麼」：對話紀錄裡最新的一步（見 [`latest_step`]）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Step {
    /// 工具名稱（Bash、Edit、Read⋯，Codex 的也換成這些）；CLI 說的話時沒有。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    /// 工具的一行摘要（命令、檔案），或 CLI 說的話的第一行。
    pub text: String,
    /// 工具還沒有結果：正在跑，或在等你批准。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub open: bool,
}

/// 說的話只留第一行的這麼多字（命令的說明也是）。
pub const STEP_CHARS: usize = 80;

/// 說的話的第一行（去掉 Markdown 的標題、引用、清單記號與粗體、行內程式碼的記號）；沒有字時是 None。
fn step_line(text: &str) -> Option<String> {
    let line = text.lines().map(str::trim).find(|line| !line.is_empty())?;
    let line = line
        .trim_start_matches(|c: char| matches!(c, '#' | '>' | '-' | '*' | '+') || c.is_whitespace())
        .replace("**", "")
        .replace('`', "");
    let line = line.trim();
    (!line.is_empty()).then(|| keep_head(line, STEP_CHARS))
}

/// 這些事件（照先後）裡最新的一步：最後一個工具（還沒有結果時 `open`），或最後說的話；你又說了
/// 一句（新的一輪剛開始、還沒動作）時沒有。只看事實，不猜它在想什麼。
pub fn latest_step(events: &[Event]) -> Option<Step> {
    let mut step = None;
    let mut waiting: Option<&str> = None;
    // 最新一步是哪個工具（跑完了也記著）：之後補上的說明（`Describe`）改寫它。
    let mut shown: Option<&str> = None;
    for event in events {
        match event {
            Event::User { .. } | Event::Command { .. } => {
                step = None;
                waiting = None;
                shown = None;
            }
            Event::Tool {
                id,
                name,
                summary,
                description,
                ..
            } => {
                // 有 CLI 自己寫的說明（「跑测试」）就寫它，跟終端一樣；沒有時寫命令本身。
                step = Some(Step {
                    tool: Some(name.clone()),
                    text: description.clone().unwrap_or_else(|| summary.clone()),
                    open: true,
                });
                waiting = Some(id);
                shown = Some(id);
            }
            Event::Describe { id, text, .. } if shown == Some(id.as_str()) => {
                if let Some(step) = step.as_mut() {
                    step.text = text.clone();
                }
            }
            Event::Result { id, .. } if waiting == Some(id.as_str()) => {
                if let Some(step) = step.as_mut() {
                    step.open = false;
                }
                waiting = None;
            }
            // 想好下一步要做什麼（Codex 思考的標題）：沒有命令在跑時寫它，跟 Codex 終端的狀態列一樣。
            Event::Thinking {
                title: Some(title), ..
            } if waiting.is_none() => {
                step = Some(Step {
                    tool: Some("Thinking".into()),
                    text: title.clone(),
                    open: false,
                });
                shown = None;
            }
            Event::Assistant { text, .. } => {
                if let Some(text) = step_line(text) {
                    step = Some(Step {
                        tool: None,
                        text,
                        open: false,
                    });
                    waiting = None;
                    shown = None;
                }
            }
            _ => {}
        }
    }
    step
}

/// 對話紀錄檔最新的一步（見 [`latest_step`]）：只讀檔尾最後 256 KB，從那裡的第一個完整行開始解析。
pub fn latest_step_in(path: &Path, parser: &mut dyn LineParser) -> Option<Step> {
    const TAIL: u64 = 256 * 1024;
    let mut file = File::open(path).ok()?;
    let start = file.metadata().ok()?.len().saturating_sub(TAIL);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut reader = BufReader::new(file);
    if start > 0 {
        let mut partial = Vec::new();
        reader.read_until(b'\n', &mut partial).ok()?;
    }
    let mut events = Vec::new();
    for_each_line(reader, LINE_LIMIT, |raw| {
        parser.parse_line(raw, &mut events);
        true
    })
    .ok()?;
    latest_step(&events)
}

/// 背景跑著的命令（Claude Code 的 Bash 帶 `run_in_background`）：工作膠囊與會話欄寫出來。
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Background {
    /// 命令的第一行（太長的截掉）。
    pub command: String,
    /// CLI 給這個命令寫的說明（`description`）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// 開始的時間（毫秒）。
    pub started_at: u64,
    /// 它寫輸出的檔案：還在跑的命令一直開著它（看是不是真的還在跑，不送給頁面）。
    #[serde(skip)]
    pub output: Option<PathBuf>,
}

/// 這一輪停下來等的子代理與 Workflow 還有幾個（見 [`Event::Pause`]）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Paused {
    pub agents: u64,
    pub workflows: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: &str = "2026-10-15T07:15:26.280Z";

    /// 假的分頁：每一頁 100 位元組，沒有事件。
    fn pages(window: Window) -> io::Result<Page> {
        let Window::Before(until) = window else {
            unreachable!()
        };
        let start = until.saturating_sub(100);
        Ok(Page {
            start,
            cursor: until,
            size: 1000,
            reset: false,
            more: start > 0,
            events: Vec::new(),
            offsets: Vec::new(),
            rounds_before: None,
        })
    }

    #[test]
    fn own_prompts_follow_the_same_cases_as_the_page() {
        // 與頁面 app/lib/logic/team_session.dart 的 leaderPrompt、leaderTabOf 共用同一份案例。
        let cases: Value = serde_json::from_str(include_str!(
            "../../app/test/fixtures/leader_prompt_cases.json"
        ))
        .unwrap();
        let cases = cases["cases"].as_array().unwrap();
        assert!(cases.len() >= 10);
        for case in cases {
            let text = case["text"].as_str().unwrap();
            let own = case["own"].as_bool().unwrap();
            assert_eq!(leader_own_prompt(text), own, "{text}");
        }
    }

    #[test]
    fn leader_own_prompt_remains_consistent_after_team_lang_convert() {
        let cfg = crate::lang_convert::LangConvertConfig::everyday();
        let ctx = crate::lang_convert::TeamMaskContext {
            member_names: vec!["后端主力".into()],
            verify_names: vec!["后端测试".into()],
        };
        let samples = [
            (
                "【Tap-Code 团队说明】你是团队「文档组」的统筹，负责拆分用户的需求。\n以下是用户的消息：\n请拆分任务",
                true,
            ),
            (
                "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 「后端主力」完成了 T01 的一轮工作",
                false,
            ),
            (
                "【Tap-Code 验证结果】后端测试 · 失败 · 用时 3 分钟",
                false,
            ),
            (
                "【Tap-Code 团队说明】说明\n以下是用户的消息：\n【Tap-Code 验证结果】后端测试 · 失败 · 用时 2 分钟",
                false,
            ),
            (
                "[验证结果] 后端测试 · 通过 · 用时 3 分钟\n日志：/var/lib/tap-code/verify/1.log",
                false,
            ),
        ];
        for (raw, expected) in samples {
            assert_eq!(leader_own_prompt(raw), expected, "raw: {raw}");
            let converted = crate::lang_convert::convert_team_text(raw, &cfg, &ctx);
            assert_eq!(
                leader_own_prompt(&converted),
                expected,
                "converted: {converted}"
            );
        }
    }

    #[test]
    fn reading_back_for_own_prompts_skips_tap_code_notices() {
        // 每頁 100 位元組；最後三頁各一則團隊通知，再往前一頁是你自己打的一則，更前面又是通知。
        let notice = "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 进展";
        let at = |start: u64| -> Vec<Event> {
            let text = if start == 600 {
                "请先做登录页"
            } else {
                notice
            };
            vec![Event::User {
                uuid: None,
                at: None,
                text: text.to_string(),
                images: None,
                origin: None,
            }]
        };
        let read = |window: Window| -> io::Result<Page> {
            let page = pages(window)?;
            Ok(Page {
                events: at(page.start),
                ..page
            })
        };
        // 只看提問數：3 則通知就停（統籌的「对话」分頁什麼都沒多）。
        assert_eq!(read_prompts(read, 1000, 3, 0, 10_000).unwrap().start, 700);
        // 另外要一則你自己打的：讀到 600 那一頁。
        let page = read_prompts(read, 1000, 3, 1, 10_000).unwrap();
        assert_eq!(page.start, 600);
        assert_eq!(own_prompt_count(&page.events), 1);
        // 一次的上限照舊：讀不到就停，留著更早的內容由頁面再讀。
        let page = read_prompts(read, 1000, 3, 1, 250).unwrap();
        assert_eq!((page.start, page.more), (700, true));
        // 讀到開頭就停。
        let page = read_prompts(read, 500, 1, 5, 10_000).unwrap();
        assert_eq!((page.start, page.more), (0, false));
        // 「/」命令也算你下的。
        let command = Event::Command {
            uuid: None,
            at: None,
            name: "/compact".to_string(),
            args: None,
        };
        assert_eq!(own_prompt_count(&[command]), 1);
    }

    #[test]
    fn a_message_inserted_while_the_leader_works_counts_as_your_own() {
        // 統籌處理通知的那一輪裡，你插入了一則（Claude Code 記成 queued_command）：讀到那一頁就停。
        let notice = "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 进展";
        let at = |start: u64| -> Vec<Event> {
            let mut events = vec![Event::User {
                uuid: None,
                at: None,
                text: notice.to_string(),
                images: None,
                origin: None,
            }];
            if start == 700 {
                events.push(Event::Queued {
                    uuid: None,
                    at: None,
                    text: "顺便看一下设置页".to_string(),
                    images: None,
                    origin: None,
                });
            }
            events
        };
        let read = |window: Window| -> io::Result<Page> {
            let page = pages(window)?;
            Ok(Page {
                events: at(page.start),
                ..page
            })
        };
        let page = read_prompts(read, 1000, 1, 1, 10_000).unwrap();
        assert_eq!(page.start, 700);
        // 插入的訊息照舊不算提問數；插入的若是 Tap-Code 送的通知也不算你的。
        assert_eq!(prompt_count(&page.events), 3);
        let queued_notice = Event::Queued {
            uuid: None,
            at: None,
            text: notice.to_string(),
            images: None,
            origin: None,
        };
        assert_eq!(own_prompt_count(&[queued_notice]), 0);
    }

    #[test]
    fn an_inserted_message_counts_once_the_start_of_its_round_is_read() {
        // 那一輪很長：你插入的「顺便看一下设置页」在 800 那一頁的開頭，那一輪的開頭（通知）在 700 那一頁。插入的要等讀到
        // 那一輪的開頭才算（頁面要那一輪的開頭才畫得出它），讀到 700 才停；600 那一頁不讀。
        let notice = "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 进展";
        let user = |text: &str| Event::User {
            uuid: None,
            at: None,
            text: text.to_string(),
            images: None,
            origin: None,
        };
        let at = |start: u64| -> Vec<Event> {
            match start {
                800 => vec![
                    Event::Queued {
                        uuid: None,
                        at: None,
                        text: "顺便看一下设置页".to_string(),
                        images: None,
                        origin: None,
                    },
                    user(notice),
                ],
                600 => vec![user("更早的一则")],
                _ => vec![user(notice)],
            }
        };
        let read = |window: Window| -> io::Result<Page> {
            let page = pages(window)?;
            Ok(Page {
                events: at(page.start),
                ..page
            })
        };
        assert_eq!(read_prompts(read, 1000, 1, 1, 10_000).unwrap().start, 700);
        // 一頁裡全是插入的訊息（沒有提問）：也要等更早一頁的提問。
        let only_queued = |start: u64| -> Vec<Event> {
            match start {
                800 => vec![Event::Queued {
                    uuid: None,
                    at: None,
                    text: "插入的".to_string(),
                    images: None,
                    origin: None,
                }],
                _ => vec![user(notice)],
            }
        };
        let read = |window: Window| -> io::Result<Page> {
            let page = pages(window)?;
            Ok(Page {
                events: only_queued(page.start),
                ..page
            })
        };
        assert_eq!(read_prompts(read, 1000, 1, 1, 10_000).unwrap().start, 700);
    }

    #[test]
    fn reading_back_to_an_offset_stops_once_it_is_loaded() {
        // 一頁一頁往前接，讀到那一處就停。
        let page = read_to(pages, 1000, 650, 10_000).unwrap();
        assert_eq!((page.start, page.cursor, page.more), (600, 1000, true));
        // 已經讀進來的地方：只讀一頁。
        assert_eq!(read_to(pages, 1000, 950, 10_000).unwrap().start, 900);
        // 一次最多讀這麼多，不夠的由前端再讀。
        assert_eq!(read_to(pages, 1000, 0, 250).unwrap().start, 700);
        // 讀到開頭就停。
        let page = read_to(pages, 300, 0, 10_000).unwrap();
        assert_eq!((page.start, page.more), (0, false));
    }

    #[test]
    fn the_last_line_with_a_word_is_found_from_the_end() {
        // 從尾端往回一次讀 64 KiB：要找的字跨在兩段之間、那一行的行首在更前面的一段，都找得到。
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("lines.jsonl");
        let needle = b"\"turn_duration\"";
        let first = "{\"x\":1}\n".to_string();
        let long = format!(
            "{{\"pad\":\"{}\",\"subtype\":\"turn_duration\"}}\n",
            "y".repeat(100_000)
        );
        let at = (first.len() + long.len() - "\"turn_duration\"}\n".len()) as u64;
        // 字的開頭到檔尾剛好比一段多 5 個位元組：往回讀的第一段從字的第 6 個位元組開始。
        let tail = format!("{{\"p\":\"{}\"}}\n", "z".repeat(65_515));
        std::fs::write(&path, [first.clone(), long.clone(), tail.clone()].concat()).unwrap();
        let mut file = File::open(&path).unwrap();
        let stop = (first.len() + long.len() + tail.len()) as u64;
        assert_eq!(stop - at, 65_536 + 5);
        assert_eq!(
            last_line_with(&mut file, 0, stop, needle).unwrap(),
            Some(first.len() as u64)
        );
        // 只找那一行之前的：沒有。範圍從那一行開始：行首就是範圍的起點。
        assert_eq!(
            last_line_with(&mut file, 0, first.len() as u64, needle).unwrap(),
            None
        );
        assert_eq!(
            last_line_with(&mut file, first.len() as u64, stop, needle).unwrap(),
            Some(first.len() as u64)
        );
        // 好幾行都有：最後那一行。
        let short = "{\"subtype\":\"turn_duration\"}\n";
        std::fs::write(&path, [short, short, "{\"x\":2}\n"].concat()).unwrap();
        let mut file = File::open(&path).unwrap();
        assert_eq!(
            last_line_with(&mut file, 0, (short.len() * 2 + 8) as u64, needle).unwrap(),
            Some(short.len() as u64)
        );
    }

    #[test]
    fn timestamps_parse_rfc3339() {
        for (text, expected) in [
            (T, 1_792_048_526_280),
            ("2026-10-15T15:15:26.280+08:00", 1_792_048_526_280),
            ("2026-10-15T07:15:26.280123Z", 1_792_048_526_280),
            ("2026-10-15T07:15:26.2Z", 1_792_048_526_200),
            ("2026-10-15T07:15:26+0800", 1_792_019_726_000),
            ("2024-02-29T23:59:59.999-05:30", 1_709_270_999_999),
            ("2000-03-01T00:00:00Z", 951_868_800_000),
            ("1970-01-01t00:00:00z", 0),
        ] {
            assert_eq!(parse_timestamp(text), Some(expected), "{text}");
        }
        for text in [
            "",
            "garbage",
            "2026-10-15T07:15:26",
            "2026-10-15T07:15:26.Z",
            "2026-13-01T00:00:00Z",
            "2026-02-29T00:00:00Z",
            "2026-10-15T24:00:00Z",
            "2026-10-15T07:15:26Z trailing",
            "1969-12-31T23:59:59Z",
            "2026-10-15T07:15:26+25:00",
        ] {
            assert_eq!(parse_timestamp(text), None, "{text}");
        }
    }

    #[test]
    fn text_helpers_strip_and_truncate() {
        assert_eq!(
            strip_ansi(
                "\u{1b}[31mred\u{1b}[0m \u{1b}]0;title\u{7}ok\u{1b}(B done\r\nnext\rover\u{8}"
            ),
            "red ok done\nnext\nover"
        );
        assert_eq!(
            strip_reminders("a<system-reminder>x</system-reminder> b <system-reminder>open"),
            "a b <system-reminder>open"
        );
        // 使用者把看到的字貼進來問（只有開頭標籤）：問句不能被截掉。
        assert_eq!(
            strip_reminders("為什麼顯示<system-reminder> [SYSTEM NOTIFICATION]，是不是解析壞了"),
            "為什麼顯示<system-reminder> [SYSTEM NOTIFICATION]，是不是解析壞了"
        );
        assert_eq!(keep_head("新加坡", 2), "新加…");
        assert_eq!(keep_head("新加坡", 3), "新加坡");
        assert_eq!(keep_tail("新加坡", 2), "…加坡");
        assert_eq!(keep_tail("新加坡", 5), "新加坡");
    }

    #[test]
    fn styled_output_whitelists_sgr_and_drops_other_controls() {
        // 游標移動、清行、私有模式、OSC 超連結、閃爍與不認得的參數都去掉；超出範圍的色號略過；
        // 24 位元色與冒號子參數改寫成分號的寫法；空參數視為重設。
        assert_eq!(
            styled_output(
                "\u{1b}[2K\u{1b}[1A\u{1b}[?25l\u{1b}]8;;https://x.test\u{7}link\u{1b}]8;;\u{7} \u{1b}[5;53;1mbold\u{1b}[m \u{1b}[38;2;215;119;87mrgb\u{1b}[38:2::1:2:3m colon\u{1b}[48;5;17;38;5;300m bg\u{1b}[4:3m under\u{1b}[4:0m\u{1b}[;7mrev\r\nnext",
                100
            )
            .as_deref(),
            Some("link \u{1b}[1mbold\u{1b}[0m \u{1b}[38;2;215;119;87mrgb\u{1b}[38;2;1;2;3m colon\u{1b}[48;5;17m bg\u{1b}[4m under\u{1b}[24m\u{1b}[0;7mrev\nnext")
        );
        // 開頭的空行去掉、第一行的縮排與它前面的樣式照原本的順序保留；結尾的空白與重設去掉。
        assert_eq!(
            styled_output(
                "\n  \n\u{1b}[44m  \u{1b}[1mtitle\u{1b}[0m  \n\u{1b}[0m",
                100
            )
            .as_deref(),
            Some("\u{1b}[44m  \u{1b}[1mtitle")
        );
        // 超過上限時在可見字元數處截斷，補上重設與「…」。
        assert_eq!(
            styled_output("\u{1b}[31m新加坡\u{1b}[0m", 2).as_deref(),
            Some("\u{1b}[31m新加\u{1b}[0m…")
        );
        // 沒有樣式（只有重設或其他控制序列）時不給帶樣式的版本。
        assert_eq!(styled_output("\u{1b}[0mplain\u{1b}[2J\u{1b}[m", 100), None);
        assert_eq!(styled_output("\u{1b}[31m\u{1b}[0m   ", 100), None);
        assert_eq!(styled_output("\u{1b}[6;25;99mblink", 100), None);
    }

    #[test]
    fn relative_paths_shorten_windows_drive_and_verbatim_paths() {
        assert_eq!(
            relative(
                r"\\?\c:\Users\demo\Desktop\src\main.rs",
                Some(r"C:\Users\demo\Desktop\")
            ),
            r"src\main.rs"
        );
        assert_eq!(
            relative(r"c:\Users\demo\Desktop", Some(r"C:\Users\demo\Desktop")),
            "."
        );
        assert_eq!(
            relative("/work/app/src/lib.rs", Some("/work/app")),
            "src/lib.rs"
        );
    }

    fn dummy_page(count: usize, tag: &str) -> Page {
        let events: Vec<Event> = (0..count)
            .map(|i| Event::User {
                uuid: Some(format!("{tag}-{i}")),
                at: Some(1_000 + i as u64),
                text: format!("{tag}-{i}"),
                images: None,
                origin: None,
            })
            .collect();
        let offsets = vec![Some(0); events.len()];
        Page {
            start: 0,
            cursor: count as u64,
            size: count as u64,
            reset: false,
            more: false,
            events,
            offsets,
            rounds_before: None,
        }
    }

    #[test]
    fn shared_read_tail_lru_persists_beyond_ttl_invalidates_on_growth_or_replace_and_clears() {
        use std::io::Write;
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::time::{Duration, Instant, UNIX_EPOCH};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("session.jsonl");
        let fixed_mtime = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        {
            let mut file = File::create(&path).unwrap();
            writeln!(file, "{{\"line\":1}}").unwrap();
            file.set_modified(fixed_mtime).unwrap();
        }

        let cache = SharedCache::default();
        let t0 = Instant::now();
        let reads = AtomicUsize::new(0);

        // 1. Window::Tail 跨超過 SHARE_FOR（10 秒 > 3 秒）仍直接命中 LRU，不重新解析磁碟。
        let p1 = cache
            .read_at(&path, Window::Tail, "claude:/work/app", t0, || {
                reads.fetch_add(1, Ordering::Relaxed);
                Ok(dummy_page(2, "v1"))
            })
            .unwrap();
        assert_eq!(reads.load(Ordering::Relaxed), 1);
        assert_eq!(p1.events.len(), 2);

        let p2 = cache
            .read_at(
                &path,
                Window::Tail,
                "claude:/work/app",
                t0 + Duration::from_secs(10),
                || {
                    reads.fetch_add(1, Ordering::Relaxed);
                    Ok(dummy_page(2, "unexpected"))
                },
            )
            .unwrap();
        assert_eq!(reads.load(Ordering::Relaxed), 1);
        assert_eq!(p2.events, p1.events);

        // Window::After 維持 3 秒內單飛共用、超過 3 秒自動釋放，不長期堆積增量切片。
        let after_reads = AtomicUsize::new(0);
        let _ = cache
            .read_at(&path, Window::After(0), "claude:/work/app", t0, || {
                after_reads.fetch_add(1, Ordering::Relaxed);
                Ok(dummy_page(1, "a1"))
            })
            .unwrap();
        let _ = cache
            .read_at(
                &path,
                Window::After(0),
                "claude:/work/app",
                t0 + Duration::from_secs(1),
                || {
                    after_reads.fetch_add(1, Ordering::Relaxed);
                    Ok(dummy_page(1, "a2"))
                },
            )
            .unwrap();
        assert_eq!(after_reads.load(Ordering::Relaxed), 1);
        let _ = cache
            .read_at(
                &path,
                Window::After(0),
                "claude:/work/app",
                t0 + Duration::from_secs(4),
                || {
                    after_reads.fetch_add(1, Ordering::Relaxed);
                    Ok(dummy_page(1, "a3"))
                },
            )
            .unwrap();
        assert_eq!(after_reads.load(Ordering::Relaxed), 2);

        // 2. 檔案長度增長時立即失效重讀，且同路徑舊長度的 Tail 項目自動回收不佔槽位。
        {
            let mut file = std::fs::OpenOptions::new()
                .append(true)
                .open(&path)
                .unwrap();
            writeln!(file, "{{\"line\":2}}").unwrap();
            file.set_modified(fixed_mtime).unwrap();
        }
        let p3 = cache
            .read_at(
                &path,
                Window::Tail,
                "claude:/work/app",
                t0 + Duration::from_secs(12),
                || {
                    reads.fetch_add(1, Ordering::Relaxed);
                    Ok(dummy_page(3, "v2"))
                },
            )
            .unwrap();
        assert_eq!(reads.load(Ordering::Relaxed), 2);
        assert_eq!(p3.events.len(), 3);
        assert_eq!(cache.inner.lock().unwrap().pages.len(), 1);

        // 3. Unix 下同路徑檔案被新 inode 原子取代（即使大小與 mtime 完全相同）時亦不誤命中舊檔案。
        #[cfg(unix)]
        {
            let cur_len = std::fs::metadata(&path).unwrap().len() as usize;
            let replacement = dir.path().join("replacement.jsonl");
            {
                let mut file = File::create(&replacement).unwrap();
                file.write_all(&vec![b'x'; cur_len]).unwrap();
                file.set_modified(fixed_mtime).unwrap();
            }
            std::fs::rename(&replacement, &path).unwrap();
            let p4 = cache
                .read_at(
                    &path,
                    Window::Tail,
                    "claude:/work/app",
                    t0 + Duration::from_secs(13),
                    || {
                        reads.fetch_add(1, Ordering::Relaxed);
                        Ok(dummy_page(4, "replaced"))
                    },
                )
                .unwrap();
            assert_eq!(reads.load(Ordering::Relaxed), 3);
            assert_eq!(p4.events.len(), 4);
        }

        // 4. 公開 shared_read 與 clear_shared_cache() 端到端清除驗證。
        let global_path = dir.path().join("global-cache.jsonl");
        std::fs::write(&global_path, "{\"ok\":true}\n").unwrap();
        let global_reads = AtomicUsize::new(0);
        let _ = shared_read(&global_path, Window::Tail, "agy:/work/app", || {
            global_reads.fetch_add(1, Ordering::Relaxed);
            Ok(dummy_page(1, "g1"))
        })
        .unwrap();
        let _ = shared_read(&global_path, Window::Tail, "agy:/work/app", || {
            global_reads.fetch_add(1, Ordering::Relaxed);
            Ok(dummy_page(1, "g2"))
        })
        .unwrap();
        assert_eq!(global_reads.load(Ordering::Relaxed), 1);
        clear_shared_cache();
        let after_clear = shared_read(&global_path, Window::Tail, "agy:/work/app", || {
            global_reads.fetch_add(1, Ordering::Relaxed);
            Ok(dummy_page(1, "g3"))
        })
        .unwrap();
        assert_eq!(global_reads.load(Ordering::Relaxed), 2);
        assert_eq!(after_clear.events, dummy_page(1, "g3").events);
    }

    #[test]
    fn shared_read_lru_evicts_under_entry_cap_and_total_event_cap() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::time::Instant;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("paged.jsonl");
        std::fs::write(&path, "{\"line\":1}\n").unwrap();

        let cache = SharedCache::default();
        let now = Instant::now();

        // 1. 頁數上限（32 筆）：填滿 1..=32 後碰觸第 1 筆，插入第 33 筆時應淘汰最久未用的第 2 筆並保留第 1 筆。
        for i in 1..=(PAGE_CACHE_MAX_ENTRIES as u64) {
            cache
                .read_at(
                    &path,
                    Window::Before(i * 100),
                    "codex:/work/app",
                    now,
                    || Ok(dummy_page(2, &format!("p{i}"))),
                )
                .unwrap();
        }
        assert_eq!(
            cache.inner.lock().unwrap().pages.len(),
            PAGE_CACHE_MAX_ENTRIES
        );

        let hit_one = AtomicUsize::new(0);
        cache
            .read_at(&path, Window::Before(100), "codex:/work/app", now, || {
                hit_one.fetch_add(1, Ordering::Relaxed);
                Ok(dummy_page(2, "reparse-1"))
            })
            .unwrap();
        assert_eq!(hit_one.load(Ordering::Relaxed), 0);

        cache
            .read_at(&path, Window::Before(3300), "codex:/work/app", now, || {
                Ok(dummy_page(2, "p33"))
            })
            .unwrap();
        assert_eq!(
            cache.inner.lock().unwrap().pages.len(),
            PAGE_CACHE_MAX_ENTRIES
        );

        // 第 1 筆剛被讀取，仍在快取內；第 2 筆已被淘汰，再次讀取會觸發解析。
        cache
            .read_at(&path, Window::Before(100), "codex:/work/app", now, || {
                hit_one.fetch_add(1, Ordering::Relaxed);
                Ok(dummy_page(2, "reparse-1"))
            })
            .unwrap();
        assert_eq!(hit_one.load(Ordering::Relaxed), 0);

        let miss_two = AtomicUsize::new(0);
        cache
            .read_at(&path, Window::Before(200), "codex:/work/app", now, || {
                miss_two.fetch_add(1, Ordering::Relaxed);
                Ok(dummy_page(2, "reparse-2"))
            })
            .unwrap();
        assert_eq!(miss_two.load(Ordering::Relaxed), 1);

        // 2. 事件總數上限（32,000 則）：每頁 12,000 則，放入第 3 頁（36,000 > 32,000）時自動淘汰最舊頁。
        cache.clear();
        for i in [1u64, 2] {
            cache
                .read_at(
                    &path,
                    Window::Before(i * 10_000),
                    "codex:/work/app",
                    now,
                    || Ok(dummy_page(12_000, &format!("big{i}"))),
                )
                .unwrap();
        }
        assert_eq!(cache.inner.lock().unwrap().total_events, 24_000);

        // 碰觸 big1，使 big2 成為最久未用。
        cache
            .read_at(
                &path,
                Window::Before(10_000),
                "codex:/work/app",
                now,
                || panic!("big1 should hit cache"),
            )
            .unwrap();
        cache
            .read_at(
                &path,
                Window::Before(30_000),
                "codex:/work/app",
                now,
                || Ok(dummy_page(12_000, "big3")),
            )
            .unwrap();
        {
            let inner = cache.inner.lock().unwrap();
            assert_eq!(inner.pages.len(), 2);
            assert_eq!(inner.total_events, 24_000);
        }
        cache
            .read_at(
                &path,
                Window::Before(10_000),
                "codex:/work/app",
                now,
                || panic!("big1 should remain cached"),
            )
            .unwrap();
        cache
            .read_at(
                &path,
                Window::Before(30_000),
                "codex:/work/app",
                now,
                || panic!("big3 should remain cached"),
            )
            .unwrap();
        let big2_reparsed = AtomicUsize::new(0);
        cache
            .read_at(
                &path,
                Window::Before(20_000),
                "codex:/work/app",
                now,
                || {
                    big2_reparsed.fetch_add(1, Ordering::Relaxed);
                    Ok(dummy_page(12_000, "big2-again"))
                },
            )
            .unwrap();
        assert_eq!(big2_reparsed.load(Ordering::Relaxed), 1);

        // 單頁超過 PAGE_CACHE_MAX_EVENTS 時正常回傳結果且不撐破總事件上限。
        let huge = cache
            .read_at(
                &path,
                Window::Before(90_000),
                "codex:/work/app",
                now,
                || Ok(dummy_page(PAGE_CACHE_MAX_EVENTS + 100, "huge")),
            )
            .unwrap();
        assert_eq!(huge.events.len(), PAGE_CACHE_MAX_EVENTS + 100);
        assert!(cache.inner.lock().unwrap().total_events <= PAGE_CACHE_MAX_EVENTS);
    }
}
