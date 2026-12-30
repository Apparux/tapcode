//! 在手機上批准權限：Claude Code 的 PermissionRequest hook（使用者同意後，只對 Tap-Code 啟動的
//! 會話以 `--settings` 掛上，不改任何設定檔，見 sessions.rs）。
//!
//! - CLI 要問你權限時執行 `tap-code-server --data-dir … permission <會話>`（`hook`）：把 CLI 給的
//!   請求（工具、參數、建議的規則）經資料目錄裡的本機連線（Unix 是 unix socket，Windows 是 named pipe，見
//!   system/ipc.rs）交給後端，等你的決定再交回 CLI。
//! - 後端（`spawn`）收到後掛在那個會話上，網頁的「在等你」卡片出現「允许」「本会话都允许」「拒绝」；
//!   你按了（`answer`）就回給 hook。決定一定是你按的，Tap-Code 不會替你批准任何東西。
//! - 終端裡的選單照樣會出現，在那裡選也可以（先選的算）。後端看到 CLI 不再等你（在終端選了、
//!   程序結束）就讓 hook 什麼都不回、直接結束；後端沒開、連不上時 hook 也什麼都不回，CLI 照原本
//!   的方式在終端問你。
//! - 提問前的說明：同一個入口也收 MessageDisplay hook（`display`，見 `Shown`），提問卡拿它當上文。

use crate::{
    harness::cli::{Cli, Verdict},
    queue::CliState,
    storage::now,
    AppState,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, VecDeque},
    io::{BufRead, BufReader, Read, Write},
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt},
    sync::oneshot,
};

const SOCKET: &str = "hooks.sock";
const INPUT_LIMIT: u64 = 1024 * 1024;
/// 一個請求最多等多久（hook 自己的上限見 sessions.rs，比這個長）。
const MAX_WAIT: Duration = Duration::from_secs(12 * 3600);
/// 一直沒看到 CLI 在等你、它又閒下來了：這個請求已經不算數。
const IDLE_GRACE_MS: u64 = 15_000;
/// 終端畫面審批暫時讀不到時的去抖寬限（毫秒）：避開重畫半幀造成卡片與狀態閃斷。
pub const SCREEN_CLEAR_GRACE_MS: u64 = 1_200;
/// 畫面確認「曾經離開」的最短連續缺席時間（毫秒）：用來區分同一請求的重畫半幀與下一次同指紋請求。
pub const SCREEN_LEAVE_CONFIRM_MS: u64 = 300;
const SUMMARY_CHARS: usize = 300;
const DETAIL_CHARS: usize = 4000;
const WRITE_PREVIEW_LINES: usize = 60;

/// 你在網頁上的決定。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    Allow,
    /// 允許，並照 CLI 建議的規則在這個會話裡都允許（destination 改成 session，不寫進設定檔）。
    AllowSession,
    Deny,
    /// 在終端裡選：hook 什麼都不回。
    Terminal,
    /// 回答 CLI 的提問（AskUserQuestion）：允許，並把你選的答案放進工具的輸入，CLI 不必再在終端問你。
    Answer,
}

impl Decision {
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "allow" => Self::Allow,
            "allowSession" => Self::AllowSession,
            "deny" => Self::Deny,
            "terminal" => Self::Terminal,
            "answer" => Self::Answer,
            _ => return None,
        })
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Allow => "allow",
            Self::AllowSession => "allowSession",
            Self::Deny => "deny",
            Self::Terminal => "terminal",
            Self::Answer => "answer",
        }
    }
}

/// 掛在會話上、還沒決定的請求。
pub struct Pending {
    pub id: String,
    pub view: Approval,
    suggestions: Vec<Value>,
    /// 工具原本的輸入：回答提問時照它補上答案交回去。
    input: Value,
    /// 哪一則訊息開始的這一輪（CLI 給的 `prompt_id`）：提問前的說明要是同一輪的（見 `Shown`）。
    prompt: Option<String>,
    at: u64,
    /// 看過 CLI 在等你（之後不再等就是在終端選了）。
    seen_waiting: bool,
    sender: Option<oneshot::Sender<Option<Value>>>,
    /// 哪一種 CLI 的請求：交回的決定照它的格式（見 harness/ 的 `Cli::decision`）。
    cli: &'static dyn Cli,
    /// Codex 的提問（request_user_input）：hook 只是先告訴後端（不等決定），CLI 照常在終端問；網頁上
    /// 回答時替你在終端選，選好或這一輪結束就收起。
    drive: bool,
    /// 終端畫面審批／提問的穩定指紋（無官方審批 hook 的 CLI）；後端代按前必先核對當下畫面指紋一致。
    screen_fingerprint: Option<String>,
    /// 終端畫面面板出現世代號：畫面確認離開後再出現相同指紋時世代遞增、強制換新 id，避免跨請求誤按。
    screen_generation: u64,
    /// 此終端提問卡片是否已由原生對話紀錄補齊（供未補齊畫面卡於紀錄寫入後同卡原地升級）。
    record_backed: bool,
    /// 是否正由某個請求持有輸入鎖執行終端代按；同一張卡絕不允許重複或並行代按。
    answering: bool,
    /// 終端畫面暫時讀不到該提示的起始時間（毫秒），用於重畫去抖。
    screen_missing_since: Option<u64>,
    /// 怎麼收場的：在網頁上決定時（`answer`）、每秒的檢查認出不再算數時（`sweep`）先記在這裡，等著的
    /// hook 收尾時照它把團隊時間線上的審批卡標成已處理（見 teams.rs 的 `on_approval_resolved`）。
    outcome: Option<Outcome>,
}

/// 一個請求最後怎麼收場的（團隊時間線的審批卡照它寫結果）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// 在網頁上決定的；拒絕時可附上說明（CLI 不停下，帶著說明接著做）。
    Decided {
        decision: Decision,
        message: Option<String>,
    },
    /// 改在終端中選擇：看過 CLI 在等你，之後它不再等。
    Terminal,
    /// 已失效：會話結束、hook 斷線或逾時、CLI 未曾等你就已空閒。
    Expired,
    /// 已送出最終確認按鍵，但期限內未確認終端畫面離開：結果未確認，需在終端中查看。
    Uncertain,
}

impl Outcome {
    /// 寫進時間線的決定名稱：跟網頁送來的一樣（allow、allowSession、deny、terminal、answer），另有 expired 與 uncertain。
    pub fn decision(&self) -> &'static str {
        match self {
            Self::Decided { decision, .. } => decision.name(),
            Self::Terminal => "terminal",
            Self::Expired => "expired",
            Self::Uncertain => "uncertain",
        }
    }

    /// 拒絕時附上的說明（沒有說明是空的）。
    pub fn message(&self) -> Option<&str> {
        match self {
            Self::Decided { message, .. } => message.as_deref().filter(|text| !text.is_empty()),
            _ => None,
        }
    }
}

impl Pending {
    /// 還在等你：hook 等著決定、Codex 的提問還沒答，或終端畫面審批仍在等待。
    pub(crate) fn open(&self) -> bool {
        self.sender.is_some() || self.drive || self.screen_fingerprint.is_some()
    }

    /// 是否為終端畫面驅動的審批／提問。
    pub(crate) fn is_screen(&self) -> bool {
        self.screen_fingerprint.is_some()
    }

    /// 測試用：記下的收場方式。
    #[cfg(test)]
    pub fn outcome(&self) -> Option<&Outcome> {
        self.outcome.as_ref()
    }

    pub(crate) fn screen_fingerprint(&self) -> Option<&str> {
        self.screen_fingerprint.as_deref()
    }

    pub(crate) fn is_answering(&self) -> bool {
        self.answering
    }

    pub(crate) fn set_answering(&mut self, value: bool) {
        self.answering = value;
    }

    pub(crate) fn set_outcome(&mut self, outcome: Outcome) {
        self.outcome = Some(outcome);
    }

    pub(crate) fn take_outcome(&mut self) -> Option<Outcome> {
        self.outcome.take()
    }
}

/// 終端畫面選項對應的語意角色（由外掛解析時辨識，核心與前端不照 CLI 文案硬編碼）。
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum ScreenOptionRole {
    Allow,
    AllowSession,
    Persist,
    Deny,
}

/// 給前端顯示的原生終端選項（保留畫面上的真實選項文字與語意角色）。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ApprovalOption {
    pub index: usize,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub role: Option<ScreenOptionRole>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub persist: bool,
}

/// 外掛從終端畫面解析出的單一選項（供後端定位游標、勾選多選與驗證狀態）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenOption {
    pub index: usize,
    pub number: usize,
    pub label: String,
    pub selected: bool,
    pub checked: Option<bool>,
    pub write_in: bool,
    pub role: Option<ScreenOptionRole>,
    pub persist: bool,
    /// 命令持久允許選項的前綴本身被折行、含省略號或空白／字元無法確認時為 true。
    pub prefix_unclear: bool,
    /// 該選項目前是否直接顯示於終端可視範圍內（收合選單由紀錄補齊的畫面外選項為 false）。
    pub visible: bool,
}

/// 外掛提供的終端畫面操作按鍵語意（核心不硬編碼特定 CLI 的 TUI 鍵位）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenKeyBindings {
    pub next_option: &'static [u8],
    pub prev_option: &'static [u8],
    pub submit: &'static [u8],
    pub toggle: &'static [u8],
    pub enter_amend: &'static [u8],
    pub skip: &'static [u8],
}

/// 呼叫外掛規劃終端畫面代按的請求參數（所有驗證於送出第一個按鍵前完成）。
#[derive(Clone, Copy)]
pub struct ScreenActionRequest<'a> {
    pub decision: Decision,
    pub reason: Option<&'a str>,
    pub answers: Option<&'a serde_json::Map<String, Value>>,
    pub option_index: Option<usize>,
    /// 前端明確確認永久寫入設定檔（`ScreenOptionRole::Persist`）時為 true。
    pub allow_persist: bool,
}

/// 外掛預先驗證並產出的終端代按計畫，交由核心在 `input_gate` 鎖內逐步核對執行。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScreenActionPlan {
    /// 移動游標至指定選項並按 submit（用於權限允許／拒絕／單選已知選項）。
    SelectOption { target: usize },
    /// 直接按 skip 跳過可跳過的提問。
    Skip,
    /// 移至拒絕選項、按 enter_amend 進入結構化說明輸入列、核對同指紋且 `amend_mode == true`、輸入文字等回顯後 submit。
    Amend { target: usize, note: String },
    /// 畫面已在 Write-in 自由輸入模式：核對後輸入文字等回顯並 submit。
    WriteInDirect { text: String },
    /// 移至 Write-in 選項、按 submit 進入自由輸入模式，核對題目一致後輸入文字等回顯並 submit。
    EnterWriteIn {
        target: usize,
        text: String,
        expected_header: String,
        expected_question: String,
    },
    /// 多選逐項勾選：所有目標先在當下畫面驗證，逐項移游標切換並核對，
    /// 提交前確保游標位於非 Write-in 選項（`submit_cursor`）且全部勾選與 `expected_checked` 一致後按 submit。
    MultiSelect {
        toggles: Vec<(usize, bool)>,
        expected_checked: Vec<(usize, bool)>,
        submit_cursor: usize,
    },
}

/// 退路卡片上一個可以按的鍵：識別碼（頁面照它畫鍵帽）與送進終端的位元組（外掛提供，核心不寫死 CLI 的鍵位）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenRawKey {
    pub id: &'static str,
    pub bytes: &'static [u8],
}

/// CLI 在終端等你時，畫面上等待區域的原文（只經會話串流的 `screen` 訊息送，會話快照的 `cli.screen` 只帶指紋與代數）：
/// 沒有結構化成卡片的面板由頁面照原文顯示，
/// 使用者在卡片上一次按一個鍵。`fingerprint` 由這幾列原文與畫面寬度算出，送鍵前照當下畫面重新計算核對，
/// 卡片顯示的文字就是核對的那一份。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScreenWait {
    pub fingerprint: String,
    /// 這一份等待區域是第幾代：指紋改變、或終端收到任何輸入之後重新解析時加一（`Runtime::screen_snapshot`）。逐字相同的
    /// 面板再次出現時指紋一樣，代數不同；送鍵時指紋與代數都要相同，舊畫面上的按鍵不會落到新的請求上。
    pub generation: u64,
    pub lines: Vec<String>,
    pub cols: usize,
    pub keys: Vec<&'static str>,
    /// 卡片上提供文字欄（等待區域是 CLI 的主輸入框時不提供：那裡打字等於寫訊息，交給對話頁的輸入卡）。
    pub text: bool,
    /// 外掛從同一份畫面讀出的選項（`ScreenChoices`）：頁面照它畫選項按鈕，按下時送 `ScreenInput::Choice`，
    /// 由執行內核照當下畫面重算後送出整組按鍵。讀不出選項時是 None，頁面寫「未能识别选项」並提供「在终端中处理」。
    pub choices: Option<ScreenChoices>,
}

/// 等待區域上讀得出的選項（對話頁不顯示終端畫面，等你時一律以卡片上的選項按鈕操作）。
///
/// 由外掛照同一份畫面原文算出，指紋只看原文：指紋與代數相同時，重算出的選項與卡片上的一模一樣。按鍵序列不送給頁面。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScreenChoices {
    /// 畫面上的問句或面板標題（原文）。
    pub title: String,
    /// 問句之上、面板範圍內的內容（原文，例如要執行的命令）。
    pub lines: Vec<String>,
    pub options: Vec<ScreenChoiceOption>,
    /// 選單游標目前在第幾個選項（`options` 的索引；沒有游標的畫面是 None）。
    pub cursor: Option<usize>,
    /// 頁面要加的提醒：`command` 是執行內核沒有結構化成審批卡的命令面板（防偽退回、未錄製），以琥珀色提醒核對完整命令。
    pub warning: Option<&'static str>,
    /// 說明輸入列上已有的文字（沒有輸入列時是 None）：有字時頁面不接著送，執行內核送出文字後照它核對回顯。
    pub typed: Option<String>,
}

impl ScreenChoices {
    /// 是不是同一個請求：問句、內容與可移動的選項文字都相同（游標與輸入列的文字可以不同）。移動游標、輸入文字的途中
    /// 照它核對，畫面換成選項文字相同的另一個請求時不會把 Enter 按在新的請求上。
    pub fn same_request(&self, other: &ScreenChoices) -> bool {
        let movable = |choices: &ScreenChoices| -> Vec<(String, bool)> {
            choices
                .options
                .iter()
                .filter(|option| option.action.is_none())
                .map(|option| (option.label.clone(), option.text))
                .collect()
        };
        self.title == other.title && self.lines == other.lines && movable(self) == movable(other)
    }

    /// 同一個請求、只是畫面往上捲：問句與選項文字相同，`other` 的內容是這一份去掉開頭幾列（長的說明在窄畫面折行時，
    /// 畫面往上捲，內容最上面幾列捲出畫面）。只用在核對說明的回顯，移動游標仍用 [`Self::same_request`]。
    pub fn same_request_scrolled(&self, other: &ScreenChoices) -> bool {
        let movable = |choices: &ScreenChoices| -> Vec<(String, bool)> {
            choices
                .options
                .iter()
                .filter(|option| option.action.is_none())
                .map(|option| (option.label.clone(), option.text))
                .collect()
        };
        self.title == other.title
            && movable(self) == movable(other)
            && self.lines.ends_with(&other.lines)
    }
}

/// 一個選項：頁面顯示的文字，與按下時要送的按鍵（不送給頁面）。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScreenChoiceOption {
    pub label: String,
    /// 這個選項要先輸入文字（例如「拒绝并说明」的說明輸入列）：送出時文字在前，再按 `key`。
    pub text: bool,
    /// 不是畫面上的選項、而是外掛另外提供的操作：`expand`（展開完整命令）、`back`（返回選項）、`pageUp`、`pageDown`。
    /// 頁面照它把「查看完整命令」放到結構化的審批卡上；畫面上的選項是 None。
    pub action: Option<&'static str>,
    /// 選項文字看得出會一直允許同類操作（「always allow」「Persist to settings」）：頁面按下時先在卡片上再確認一次。
    /// 只照文字標示、不判斷語意；結構化卡片因內容截斷或無法核對字元拿掉持久選項的面板，落到選項卡時也靠這一步提醒。
    pub persist: bool,
    /// 先把選單游標移到第幾個選項（`ScreenChoices::cursor` 的同一套索引），再按 `key`；None 是直接按 `key`。
    #[serde(skip)]
    pub target: Option<usize>,
    /// 最後按的鍵（xterm 的按鍵序列）。
    #[serde(skip)]
    pub key: &'static [u8],
}

/// 外掛給出的等待區域（`Cli::screen_wait_region`）：畫面原文，與要不要在卡片上提供文字欄。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenRegion {
    pub lines: Vec<String>,
    pub text: bool,
    pub choices: Option<ScreenChoices>,
}

impl ScreenWait {
    pub fn new(region: ScreenRegion, cols: usize, keys: &[ScreenRawKey]) -> Self {
        let ScreenRegion {
            lines,
            text,
            choices,
        } = region;
        use sha2::{Digest, Sha256};
        let mut hasher = Sha256::new();
        hasher.update(b"screen-wait\0");
        hasher.update(cols.to_string().as_bytes());
        for line in &lines {
            hasher.update(b"\0");
            hasher.update(line.as_bytes());
        }
        let digest = hasher.finalize();
        Self {
            fingerprint: digest.iter().map(|b| format!("{b:02x}")).collect(),
            generation: 0,
            lines,
            cols,
            keys: keys.iter().map(|key| key.id).collect(),
            text,
            choices,
        }
    }
}

/// 讀不出選項的等待畫面寫進日誌的內容：只記結構（欄寬、列數）與首尾幾列的開頭，不記全文（畫面上可能有命令輸出、
/// 密鑰）。每列最多 `NOTE_CHARS` 個字。
pub fn unreadable_screen_note(wait: &ScreenWait) -> String {
    const NOTE_CHARS: usize = 48;
    const NOTE_LINES: usize = 2;
    let filled: Vec<&String> = wait
        .lines
        .iter()
        .filter(|line| !line.trim().is_empty())
        .collect();
    // 只記最下面幾列（提示列與面板的底部）：畫面上方是對話與命令輸出，最可能有密鑰，對診斷也沒有幫助。
    let tail: Vec<String> = filled
        .iter()
        .rev()
        .take(NOTE_LINES)
        .rev()
        .map(|line| {
            let line = mask_line(line.trim());
            let mut clipped: String = line.chars().take(NOTE_CHARS).collect();
            if line.chars().count() > NOTE_CHARS {
                clipped.push('…');
            }
            format!("「{clipped}」")
        })
        .collect();
    format!(
        "{} 栏，{} 行（{} 行有内容）；末尾 {}",
        wait.cols,
        wait.lines.len(),
        filled.len(),
        tail.join(" ")
    )
}

/// 寫進日誌之前遮掉一列裡像憑據的部分：`KEY=VALUE` 與 `key:value` 的值、`--flag value` 與「password」「token」這類字
/// 後面的那個字、`冒號結尾:` 之後的那個字、網址 `?` 之後的參數，以及長的英數字串（只留前 4 個字）。
fn mask_line(line: &str) -> String {
    const SECRET_WORDS: &[&str] = &[
        "pass",
        "pwd",
        "pw",
        "token",
        "secret",
        "key",
        "auth",
        "credential",
        "cookie",
        "bearer",
        "session",
    ];
    let mut words = Vec::new();
    let mut mask_next = false;
    for word in line.split_whitespace() {
        if mask_next {
            mask_next = false;
            words.push("…".to_string());
            continue;
        }
        let lower = word.to_ascii_lowercase();
        let bare = lower.trim_matches(|ch: char| !ch.is_ascii_alphanumeric() && ch != '_');
        if word.contains("://") {
            words.push(match word.find('?') {
                Some(at) => format!("{}?…", &word[..at]),
                None => mask_tokens(word),
            });
        } else if let Some(at) = word.find('=') {
            words.push(format!("{}=…", &word[..at]));
        } else if let Some(at) = word.find(':').filter(|at| at + 1 < word.len()) {
            words.push(format!("{}:…", &word[..at]));
        } else {
            mask_next = word.ends_with(':')
                || (word.starts_with("--") && word.len() > 2)
                || (bare != "bypass"
                    && SECRET_WORDS
                        .iter()
                        .any(|secret| bare.starts_with(secret) || bare.ends_with(secret)));
            words.push(mask_tokens(word));
        }
    }
    words.join(" ")
}

/// 長的英數字串（金鑰、令牌的樣子）只留前 4 個字。
fn mask_tokens(line: &str) -> String {
    const TOKEN_CHARS: usize = 12;
    let mut out = String::new();
    let mut token = String::new();
    let flush = |token: &mut String, out: &mut String| {
        if token.chars().count() > TOKEN_CHARS {
            out.extend(token.chars().take(4));
            out.push('…');
        } else {
            out.push_str(token);
        }
        token.clear();
    };
    for ch in line.chars() {
        if ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '+' | '/') {
            token.push(ch);
        } else {
            flush(&mut token, &mut out);
            out.push(ch);
        }
    }
    flush(&mut token, &mut out);
    out
}

/// 退路卡片送出的一次輸入：一個鍵（外掛宣告的識別碼）或一段文字（不含控制字元，不自動按 Enter）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenInput<'a> {
    Key(&'a str),
    Text(&'a str),
    /// 卡片上的一個選項（`ScreenChoices::options` 的索引）與它要先輸入的文字：執行內核照當下畫面重算選項，
    /// 逐鍵送出並確認游標停在目標選項上才按最後一個鍵。
    Choice {
        index: usize,
        text: Option<&'a str>,
    },
}

/// 退路卡片一次最多送多少字。
pub const SCREEN_TEXT_LIMIT: usize = 2000;

impl ScreenInput<'_> {
    /// 換成要寫進終端的位元組；認不得的鍵、空的文字、含控制字元或太長的文字回 `Invalid`（一個鍵都不送）。
    pub fn bytes(&self, keys: &[ScreenRawKey]) -> Result<Vec<u8>, AnswerError> {
        match *self {
            ScreenInput::Key(id) => keys
                .iter()
                .find(|key| key.id == id)
                .map(|key| key.bytes.to_vec())
                .ok_or_else(|| AnswerError::Invalid("不支持的按键".into())),
            ScreenInput::Text(text) => screen_text_bytes(text),
            ScreenInput::Choice { text, .. } => match text {
                Some(text) => screen_text_bytes(text),
                None => Ok(Vec::new()),
            },
        }
    }
}

/// 卡片文字欄的內容換成要寫進終端的位元組：空的、含換行或控制字元、太長的回 `Invalid`。
fn screen_text_bytes(text: &str) -> Result<Vec<u8>, AnswerError> {
    if text.is_empty() {
        return Err(AnswerError::Invalid("请输入内容".into()));
    }
    if text.chars().count() > SCREEN_TEXT_LIMIT {
        return Err(AnswerError::Invalid(format!(
            "内容不能超过 {SCREEN_TEXT_LIMIT} 个字"
        )));
    }
    if text.contains(['\n', '\r']) {
        return Err(AnswerError::Invalid(
            "不能包含换行，换行请使用 Enter 键".into(),
        ));
    }
    // 控制字元（含 ESC、退格）會變成按鍵或終端控制序列：文字欄只送可見的字。
    if text.chars().any(char::is_control) {
        return Err(AnswerError::Invalid("不能包含控制字符".into()));
    }
    Ok(text.as_bytes().to_vec())
}

/// 外掛從終端畫面解析出的審批或提問提示（含穩定指紋，不含時間戳）。
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenPrompt {
    pub fingerprint: String,
    pub tool: String,
    pub summary: String,
    pub detail: Option<String>,
    pub detail_kind: Option<DetailKind>,
    pub fields: Vec<Field>,
    pub session_rule: Option<String>,
    pub questions: Vec<Question>,
    pub options: Vec<ScreenOption>,
    pub cursor: usize,
    pub is_question: bool,
    pub multi_select: bool,
    pub skippable: bool,
    pub supports_amend: bool,
    /// 目前畫面是否處於結構化的「拒绝并说明」文字輸入列（指紋沿用原權限面板）。
    pub amend_mode: bool,
    pub write_in_mode: bool,
    /// 終端畫面上的命令或差異是否僅為截斷顯示。
    pub truncated: bool,
    pub command_warning: Option<&'static str>,
    /// 要求在沙箱外執行的命令（agy 開啟終端沙箱時的「Allow sandbox bypass」面板）：持久允許也會放行之後同前綴的沙箱外執行。
    pub sandbox_bypass: bool,
    /// 提問選單在目前終端畫面向上與向下收合的選項數 `(上方隱藏數, 下方隱藏數)`。
    pub collapsed_counts: (usize, usize),
    /// 此提問卡是否已與原生對話紀錄核對並補齊全文。
    pub record_backed: bool,
    /// 終端畫面本身是否未能完整呈現題目或全部選項（例如選項被 `↑/↓ N more` 收合或題目頂端捲出畫面），必須依賴紀錄補齊才能出卡。
    pub incomplete_screen: bool,
}

/// 檢查選項文字中的規則前綴是否以省略號截斷（去除空白避免受折行影響）。
fn label_prefix_has_ellipsis(label: &str) -> bool {
    let compact: String = label.chars().filter(|c| !c.is_whitespace()).collect();
    compact.contains("...'") || compact.contains("…'")
}

impl ScreenPrompt {
    pub(crate) fn matches_screen_question(&self, expected: &Question) -> bool {
        !self.write_in_mode && self.is_question && self.questions.first() == Some(expected)
    }

    pub(crate) fn option_available(&self, opt: &ScreenOption) -> bool {
        if self.tool != "Command"
            || !matches!(
                opt.role,
                Some(ScreenOptionRole::AllowSession | ScreenOptionRole::Persist)
            )
        {
            return true;
        }
        // 只在命令截斷、含無法核對字元、規則前綴含省略號，或前綴本身被折行／空白無法確認時拿掉持久允許；
        // 一般折行、反斜線續行或行內連續空格（僅有 whitespace 提醒且前綴完整清楚）保留持久允許。
        !self.truncated
            && self.command_warning != Some("control")
            && !opt.prefix_unclear
            && !label_prefix_has_ellipsis(&opt.label)
    }

    /// 轉換為與 hook 審批同構的 `Approval` 卡片視圖（`drive: false`，由後端核對指紋後直接代按）。
    pub fn to_approval(&self, id: &str, at: u64) -> Approval {
        let (summary, summary_clipped) = clip_inline(&self.summary, SUMMARY_CHARS);
        let (detail, detail_clipped) = match self.detail.as_deref() {
            Some(text) => {
                let (clipped, was_clipped) = clip_text(text, DETAIL_CHARS);
                (Some(clipped), was_clipped)
            }
            None => (None, false),
        };
        let mut fields_clipped = false;
        let fields = self
            .fields
            .iter()
            .map(|f| {
                let (value, was_clipped) = clip_lines_and_chars(&f.value, 8, 600);
                fields_clipped |= was_clipped;
                Field {
                    name: f.name.clone(),
                    value,
                }
            })
            .collect();
        let content_truncated = self.truncated
            || detail_clipped
            || fields_clipped
            || (detail.is_none() && summary_clipped);
        let option_ok = |opt: &ScreenOption| {
            self.option_available(opt)
                && !(content_truncated
                    && self.tool == "Command"
                    && matches!(
                        opt.role,
                        Some(ScreenOptionRole::AllowSession | ScreenOptionRole::Persist)
                    ))
        };
        let options = if self.is_question {
            Vec::new()
        } else {
            self.options
                .iter()
                .filter(|opt| option_ok(opt))
                .map(|opt| ApprovalOption {
                    index: opt.index,
                    label: opt.label.clone(),
                    role: opt.role,
                    persist: opt.persist,
                })
                .collect()
        };
        Approval {
            id: id.to_string(),
            tool: self.tool.clone(),
            summary,
            detail_kind: detail.as_ref().and(self.detail_kind),
            detail,
            fields,
            session_rule: self.session_rule.clone().filter(|_| {
                self.options
                    .iter()
                    .any(|o| o.role == Some(ScreenOptionRole::AllowSession) && option_ok(o))
            }),
            questions: self.questions.clone(),
            options,
            screen_fingerprint: Some(self.fingerprint.clone()),
            supports_amend: self.supports_amend && !self.is_question,
            skippable: self.skippable && self.is_question,
            truncated: !self.is_question && (content_truncated || self.command_warning.is_some()),
            command_warning: if content_truncated {
                None
            } else {
                self.command_warning
            },
            sandbox_bypass: self.sandbox_bypass && !self.is_question,
            lead: None,
            tool_use_id: None,
            drive: false,
            at,
        }
    }
}

/// 會話端記錄終端畫面審批的輔助狀態：抑制指紋、已作答墓碑與面板出現世代。
#[derive(Default)]
pub struct ScreenApprovalState {
    /// 使用者選擇「在终端里选」後暫時抑制重彈的指紋。
    pub dismissed_fingerprint: Option<String>,
    pub dismissed_missing_since: Option<u64>,
    /// 已送出最後確認按鍵後的指紋墓碑：畫面未確實離開（無面板或換成其他指紋）前，絕不重建同指紋卡片或重複作答。
    pub answered_tombstone: Option<String>,
    pub tombstone_missing_since: Option<u64>,
    /// 面板出現世代號：每次畫面確認離開後再出現面板即遞增，區分同指紋的兩次連續請求。
    pub appearance_gen: u64,
    /// 目前追蹤中的面板指紋與最近連續缺席起始時間，用於判斷「畫面曾確實離開」。
    pub last_seen_fingerprint: Option<String>,
    pub absent_since: Option<u64>,
    /// 退路卡片上一次送出輸入時的輸出序號與時間：終端還沒照它輸出前，同一份畫面不接受下一個輸入。
    pub input_seq: Option<u64>,
    pub input_at: u64,
}

/// 給網頁的：要批准的是什麼。
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Approval {
    pub id: String,
    pub tool: String,
    /// 一行的摘要（命令的第一行、檔案路徑、網址）。
    pub summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// detail 的寫法，前端照它畫：命令、差異、Markdown 或純文字。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail_kind: Option<DetailKind>,
    /// 參數一項一行（名稱：值）：沒有專門寫法的工具（MCP 之類）列出全部參數，其他的補充說明。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub fields: Vec<Field>,
    /// 「本会话都允许」會加的規則（CLI 有建議時才有）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_rule: Option<String>,
    /// CLI 的提問（AskUserQuestion）：卡片上直接列出選項讓你選，不是允許或拒絕。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub questions: Vec<Question>,
    /// 終端畫面審批的結構化選項清單（照畫面真實選項文字）；hook 審批為空。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub options: Vec<ApprovalOption>,
    /// 終端畫面審批的穩定指紋（供核對是否仍為同一個提示）；hook 審批為 None。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen_fingerprint: Option<String>,
    /// 終端畫面審批是否支援「拒绝并说明」（例如 Command 面板含 `tab Amend`）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub supports_amend: bool,
    /// 終端畫面提問是否支援跳過（「不回答」）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub skippable: bool,
    /// 卡片上的命令、改動或參數是否因超出顯示上限（或終端畫面裁切）而僅顯示部分內容。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_warning: Option<&'static str>,
    /// 要求在沙箱外執行（終端畫面審批）：卡片以琥珀色警示寫明執行環境；「本会话始终允许」與「写入设置」也會放行之後同前綴的
    /// 沙箱外執行（官方 1.5.26 寫入的是 `unsandboxed(前綴)` 規則）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub sandbox_bypass: bool,
    /// 提問前的說明：這一輪提問前那一則回覆的原文（Markdown，見 `Shown`），只有提問有。CLI 沒掛
    /// MessageDisplay hook 時沒有這一項（網頁改從終端讀）；掛著、提問前沒寫字時是空的。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lead: Option<String>,
    /// CLI 給這次工具呼叫的 ID（Codex 的提問有）：紀錄裡出現它的結果，網頁就收起提問卡。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_use_id: Option<String>,
    /// 網頁上回答時要替你在終端選（Codex 的提問），不是交給等著的 hook。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub drive: bool,
    pub at: u64,
}

/// 一則回覆最多收多少位元組（再長的後面不收）。
const LEAD_LIMIT: usize = 256 * 1024;
/// 留最近幾則回覆。
const KEPT: usize = 3;
/// 回覆比提問晚多久開始就不算它的說明（hook 是 async，比提問晚一點點到的不算晚）。
const LEAD_SLACK_MS: u64 = 2_000;

/// Claude Code 畫在畫面上的回覆原文（MessageDisplay hook，2.1.152 起；啟動時以 async 掛上，見
/// sessions.rs）。Claude Code 要等你回答提問才把提問前那段話寫進對話紀錄，全螢幕畫面又只留得下看得到的
/// 那幾行，從終端讀不全；這個 hook 在回覆串流時一段一段交出原文。留最近幾則回覆，給提問卡當上文。
#[derive(Default)]
pub struct Shown {
    /// 這個 CLI 掛著這個 hook（啟動時掛上的，或收到過）：沒有說明就是真的沒寫，網頁不必再從終端讀。
    pub hooked: bool,
    /// 最近幾則回覆，舊的在前。
    messages: VecDeque<Message>,
    /// 已經不留的回覆：async 的 hook 晚到的一段不再收。
    dropped: VecDeque<String>,
}

/// 一則回覆。
struct Message {
    /// `message_id`，與開始這一輪的那則訊息（`prompt_id`）。
    id: String,
    prompt: Option<String>,
    /// 第幾段 → 那一段（async 的 hook 不一定照順序到，照段號接）。
    parts: BTreeMap<u64, String>,
    size: usize,
    /// 第一段什麼時候到的。
    at: u64,
}

impl Shown {
    /// 掛著 hook、還沒收到任何回覆。
    pub fn hooked() -> Self {
        Self {
            hooked: true,
            ..Self::default()
        }
    }

    /// 收下一段：接在那一則回覆上；新的一則另外記，只留最近幾則。
    fn add(&mut self, input: &Value, at: u64) {
        let (Some(id), Some(index)) = (input["message_id"].as_str(), input["index"].as_u64())
        else {
            return;
        };
        self.hooked = true;
        if self.dropped.iter().any(|dropped| dropped == id) {
            return;
        }
        if !self.messages.iter().any(|message| message.id == id) {
            if self.messages.len() >= KEPT {
                if let Some(old) = self.messages.pop_front() {
                    self.dropped.push_back(old.id);
                    if self.dropped.len() > 16 {
                        self.dropped.pop_front();
                    }
                }
            }
            self.messages.push_back(Message {
                id: id.to_string(),
                prompt: input["prompt_id"].as_str().map(str::to_string),
                parts: BTreeMap::new(),
                size: 0,
                at,
            });
        }
        let delta = input["delta"].as_str().unwrap_or_default();
        let Some(message) = self.messages.iter_mut().find(|message| message.id == id) else {
            return;
        };
        if message.size + delta.len() <= LEAD_LIMIT && !message.parts.contains_key(&index) {
            message.size += delta.len();
            message.parts.insert(index, delta.to_string());
        }
    }

    /// 在 `asked` 提的那一則提問的說明：提問之前開始的最近一則回覆，要是同一輪的（`prompt_id` 對得上；
    /// 有一邊沒有時不比）。沒有時是空的。同一輪裡更早、已經寫進紀錄的那一則（中間跑過工具，提問前沒再
    /// 寫字）由網頁對照對話去掉。
    fn lead(&self, prompt: Option<&str>, asked: u64) -> String {
        let Some(message) = self
            .messages
            .iter()
            .rev()
            .find(|message| message.at <= asked + LEAD_SLACK_MS)
        else {
            return String::new();
        };
        let same = match (message.prompt.as_deref(), prompt) {
            (Some(mine), Some(theirs)) => mine == theirs,
            _ => true,
        };
        if !same {
            return String::new();
        }
        message.parts.values().map(String::as_str).collect()
    }
}

/// 提問裡的一題。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Question {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub other: Option<bool>,
    pub question: String,
    /// 短標題（CLI 畫成標籤）；沒有時是空的。
    #[serde(skip_serializing_if = "String::is_empty")]
    pub header: String,
    pub multi_select: bool,
    pub options: Vec<Choice>,
}

/// 一題裡的一個選項。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Choice {
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// 提問最多幾題、每題最多幾個選項（再多的不列，也不收那些答案）。
const QUESTION_LIMIT: usize = 8;
const CHOICE_LIMIT: usize = 12;
/// 一題的答案（自己寫的「其他」）最多多少字。
const ANSWER_CHARS: usize = 2000;

/// 提問（Claude Code 的 AskUserQuestion、Codex 的 request_user_input，題目與選項的寫法相同；Codex 沒有
/// 多選，每題另有「None of the above」加說明）的題目與選項；不是提問、或一題都讀不出來時是空的。
fn questions_of(tool: &str, args: &Value) -> Vec<Question> {
    if tool != "AskUserQuestion" && tool != "request_user_input" {
        return Vec::new();
    }
    let trimmed = |value: &Value| {
        value
            .as_str()
            .map(str::trim)
            .unwrap_or_default()
            .to_string()
    };
    args["questions"]
        .as_array()
        .into_iter()
        .flatten()
        .take(QUESTION_LIMIT)
        .filter_map(|question| {
            let text = trimmed(&question["question"]);
            (!text.is_empty()).then(|| Question {
                other: None,
                question: clip(&text, 1000),
                header: clip(&trimmed(&question["header"]), 40),
                multi_select: question["multiSelect"].as_bool() == Some(true),
                options: question["options"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .take(CHOICE_LIMIT)
                    .filter_map(|option| {
                        let label = trimmed(&option["label"]);
                        let description = trimmed(&option["description"]);
                        (!label.is_empty()).then(|| Choice {
                            label: clip(&label, 200),
                            description: (!description.is_empty()).then(|| clip(&description, 600)),
                        })
                    })
                    .collect(),
            })
        })
        .collect()
}

/// 你在卡片上的回答整理成 CLI 要的樣子（照題目原文對到答案；多選的照選的順序用「, 」接起來，
/// 跟 CLI 自己在終端收的一樣）。每一題都要有答案、題目要對得上；不合規矩時說明是哪裡。
pub fn answers_for(
    questions: &[Question],
    answers: &serde_json::Map<String, Value>,
) -> Result<serde_json::Map<String, Value>, String> {
    if questions.is_empty() {
        return Err("这个请求不是提问".into());
    }
    let mut out = serde_json::Map::new();
    for question in questions {
        let answer = match &answers.get(&question.question) {
            Some(Value::String(text)) => text.trim().to_string(),
            Some(Value::Array(picked)) if question.multi_select => picked
                .iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|text| !text.is_empty())
                .collect::<Vec<_>>()
                .join(", "),
            _ => String::new(),
        };
        if answer.is_empty() {
            return Err(format!("还没回答：{}", question.question));
        }
        if answer.chars().count() > ANSWER_CHARS {
            return Err(format!("回答太长：{}", question.question));
        }
        out.insert(question.question.clone(), Value::String(answer));
    }
    if let Some(extra) = answers
        .keys()
        .find(|key| !questions.iter().any(|question| &question.question == *key))
    {
        return Err(format!("没有这一题：{extra}"));
    }
    Ok(out)
}

/// 卡片上 detail 的寫法。
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum DetailKind {
    /// shell 命令（照語法上色）。
    Command,
    /// 改動：`- ` 刪掉的行、`+ ` 加上的行、`  ` 前後沒變的行、`@@` 開頭的分段標題。
    Diff,
    /// Markdown：計畫、子代理的指示、提問。
    Markdown,
    /// 照原樣的純文字（等寬）。
    Text,
}

/// 參數的一項。
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Field {
    pub name: String,
    pub value: String,
}

/// 參數最多列幾項。
const FIELD_LIMIT: usize = 20;

fn clip(text: &str, limit: usize) -> String {
    match text.char_indices().nth(limit) {
        Some((end, _)) => format!("{}…", &text[..end]),
        None => text.to_string(),
    }
}

fn head_lines_char_limit(text: &str, max_lines: usize) -> usize {
    if max_lines == 0 {
        return 0;
    }
    let mut newlines = 0usize;
    for (count, ch) in text.chars().enumerate() {
        if ch == '\n' {
            newlines += 1;
            if newlines == max_lines {
                return count;
            }
        }
    }
    text.chars().count()
}

fn tail_lines_char_limit(text: &str, max_lines: usize) -> usize {
    if max_lines == 0 {
        return 0;
    }
    let trimmed = text.strip_suffix('\n').unwrap_or(text);
    let trailing_nl = usize::from(trimmed.len() != text.len());
    let mut newlines = 0usize;
    for (count, ch) in trimmed.chars().rev().enumerate() {
        if ch == '\n' {
            newlines += 1;
            if newlines == max_lines {
                return count + trailing_nl;
            }
        }
    }
    text.chars().count()
}

/// 保留開頭與結尾、中間標示精確省略字數的截斷（`head_len + omitted + tail_len == total` 且輸出不超過 `limit`）。
fn clip_middle_bounded(
    text: &str,
    limit: usize,
    multiline: bool,
    max_head: usize,
    max_tail: usize,
) -> (String, bool) {
    let total = text.chars().count();
    if total <= limit && max_head >= total && max_tail >= total {
        return (text.to_string(), false);
    }
    let worst_marker = if multiline {
        format!("\n…（已省略 {total} 字）…\n")
    } else {
        format!(" …（已省略 {total} 字）… ")
    };
    if limit <= worst_marker.chars().count() + 2 {
        let only: String = text.chars().take(limit.saturating_sub(1)).collect();
        return (format!("{only}…"), true);
    }

    let slice_ends = |head_len: usize, tail_len: usize| -> (&str, &str) {
        let head_end = text
            .char_indices()
            .nth(head_len)
            .map(|(idx, _)| idx)
            .unwrap_or(text.len());
        let tail_start = text
            .char_indices()
            .nth(total - tail_len)
            .map(|(idx, _)| idx)
            .unwrap_or(0);
        (&text[..head_end], &text[tail_start..])
    };
    let make_marker = |head: &str, tail: &str, omitted: usize| -> String {
        if multiline {
            let pre = if head.is_empty() || head.ends_with('\n') {
                ""
            } else {
                "\n"
            };
            let post = if tail.is_empty() || tail.starts_with('\n') {
                ""
            } else {
                "\n"
            };
            format!("{pre}…（已省略 {omitted} 字）…{post}")
        } else {
            format!(" …（已省略 {omitted} 字）… ")
        }
    };

    let mut marker_len = worst_marker.chars().count();
    for _ in 0..6 {
        let keep = limit.saturating_sub(marker_len);
        let mut head_len = (keep / 2).min(max_head);
        let tail_len = (keep - head_len).min(max_tail);
        if head_len + tail_len < keep {
            head_len = (keep - tail_len).min(max_head);
        }
        let omitted = total - head_len - tail_len;
        let (head, tail) = slice_ends(head_len, tail_len);
        let marker = make_marker(head, tail, omitted);
        let actual_len = marker.chars().count();
        if actual_len == marker_len && head_len + actual_len + tail_len <= limit {
            return (format!("{head}{marker}{tail}"), true);
        }
        marker_len = actual_len;
    }

    let keep = limit.saturating_sub(worst_marker.chars().count());
    let mut head_len = (keep / 2).min(max_head);
    let tail_len = (keep - head_len).min(max_tail);
    if head_len + tail_len < keep {
        head_len = (keep - tail_len).min(max_head);
    }
    let omitted = total - head_len - tail_len;
    let (head, tail) = slice_ends(head_len, tail_len);
    let marker = make_marker(head, tail, omitted);
    (format!("{head}{marker}{tail}"), true)
}

fn clip_inline(text: &str, limit: usize) -> (String, bool) {
    let total = text.chars().count();
    clip_middle_bounded(text, limit, false, total, total)
}

fn clip_text(text: &str, limit: usize) -> (String, bool) {
    let total = text.chars().count();
    clip_middle_bounded(text, limit, text.contains('\n'), total, total)
}

/// 同時受行數與字數上限約束時，保留首尾並標示省略行數或省略字數。
fn clip_lines_and_chars(text: &str, max_rows: usize, max_chars: usize) -> (String, bool) {
    let lines: Vec<&str> = text.lines().collect();
    let total_chars = text.chars().count();
    if lines.len() <= max_rows && total_chars <= max_chars {
        return (text.to_string(), false);
    }
    if lines.len() > max_rows && total_chars <= max_chars {
        let head_rows = (max_rows + 1) / 2;
        let tail_rows = max_rows / 2;
        let omitted_rows = lines.len() - head_rows - tail_rows;
        let joined = format!(
            "{}\n…（已省略 {omitted_rows} 行）…\n{}",
            lines[..head_rows].join("\n"),
            lines[lines.len() - tail_rows..].join("\n")
        );
        if joined.chars().count() <= max_chars {
            return (joined, true);
        }
    }
    let (max_head, max_tail) = if lines.len() > max_rows {
        let head_rows = (max_rows + 1) / 2;
        let tail_rows = max_rows / 2;
        (
            head_lines_char_limit(text, head_rows),
            tail_lines_char_limit(text, tail_rows),
        )
    } else {
        (total_chars, total_chars)
    };
    clip_middle_bounded(
        text,
        max_chars,
        text.contains('\n') || lines.len() > 1,
        max_head,
        max_tail,
    )
}

fn relative(path: &str, cwd: Option<&str>) -> String {
    if let Some(cwd) = cwd.filter(|cwd| !cwd.is_empty()) {
        if cfg!(windows) || (crate::winpath::is_absolute(path) && crate::winpath::is_absolute(cwd))
        {
            let clean_path = crate::winpath::strip_verbatim(path);
            let clean_cwd = crate::winpath::strip_verbatim(cwd);
            let clean_cwd = clean_cwd.trim_end_matches(crate::winpath::is_separator);
            if !clean_cwd.is_empty()
                && crate::winpath::starts_with(&clean_path, clean_cwd)
                && clean_path.len() > clean_cwd.len()
            {
                let rest =
                    clean_path[clean_cwd.len()..].trim_start_matches(crate::winpath::is_separator);
                if !rest.is_empty() {
                    return rest.to_string();
                }
            }
            return path.to_string();
        }
    }
    match cwd.and_then(|cwd| path.strip_prefix(cwd)) {
        Some(rest) if rest.starts_with('/') => rest.trim_start_matches('/').to_string(),
        _ => path.to_string(),
    }
}

/// CLI 給的請求整理成卡片上的樣子。
pub fn describe(id: &str, input: &Value, at: u64) -> Approval {
    let tool = input["tool_name"].as_str().unwrap_or("工具").to_string();
    let args = &input["tool_input"];
    let cwd = input["cwd"].as_str();
    let questions = questions_of(&tool, args);
    let (raw_summary, raw_detail, kind, fields, mut truncated) = view_of(&tool, args, cwd);
    let (summary, summary_clipped) = clip_inline(&raw_summary, SUMMARY_CHARS);
    let detail = if matches!(tool.as_str(), "Bash" | "Write") {
        raw_detail
    } else {
        raw_detail.map(|detail| {
            let (clipped, detail_clipped) = clip_text(&detail, DETAIL_CHARS);
            truncated |= detail_clipped;
            clipped
        })
    };
    if detail.is_none() && summary_clipped {
        truncated = true;
    }
    if !questions.is_empty() {
        truncated = false;
    }
    let suggestions = input["permission_suggestions"].as_array();
    let session_rule = suggestions
        .map(|list| {
            list.iter()
                .filter_map(|suggestion| match suggestion["type"].as_str()? {
                    "addRules" | "replaceRules" => Some(
                        suggestion["rules"]
                            .as_array()?
                            .iter()
                            .filter_map(|rule| {
                                let name = rule["toolName"].as_str()?;
                                Some(match rule["ruleContent"].as_str() {
                                    Some(content) => format!("{name}({content})"),
                                    None => name.to_string(),
                                })
                            })
                            .collect::<Vec<_>>()
                            .join("、"),
                    ),
                    "setMode" => Some(format!("{} 模式", suggestion["mode"].as_str()?)),
                    "addDirectories" => Some(format!(
                        "目录 {}",
                        suggestion["directories"]
                            .as_array()?
                            .iter()
                            .filter_map(Value::as_str)
                            .collect::<Vec<_>>()
                            .join("、")
                    )),
                    _ => None,
                })
                .filter(|text| !text.is_empty())
                .collect::<Vec<_>>()
                .join("；")
        })
        .filter(|text| !text.is_empty());
    Approval {
        id: id.to_string(),
        questions,
        tool,
        summary,
        detail_kind: detail.as_ref().and(kind),
        detail,
        fields,
        session_rule,
        options: Vec::new(),
        screen_fingerprint: None,
        supports_amend: false,
        skippable: false,
        command_warning: None,
        truncated,
        sandbox_bypass: false,
        lead: None,
        tool_use_id: None,
        drive: false,
        at,
    }
}

type View = (String, Option<String>, Option<DetailKind>, Vec<Field>, bool);

/// 各種工具的卡片：一行的摘要、詳細內容與它的寫法、參數，以及內容是否已被截斷。沒有專門寫法的工具
/// 一項一行列出全部參數，不再印成一行 JSON。
fn view_of(tool: &str, args: &Value, cwd: Option<&str>) -> View {
    let text = |key: &str| args[key].as_str().unwrap_or_default();
    let some = |text: &str| Some(text.trim().to_string()).filter(|text| !text.is_empty());
    let picked = |keys: &[&str]| fields_of(args, keys);
    match tool {
        "Bash" => {
            let command = text("command");
            let first = command.lines().next().unwrap_or_default().to_string();
            let (body, mut truncated) =
                if command.contains('\n') || command.chars().count() > SUMMARY_CHARS {
                    let (clipped, was_clipped) = clip_text(command, DETAIL_CHARS);
                    (Some(clipped), was_clipped)
                } else {
                    (None, false)
                };
            let detail = match (body, some(text("description"))) {
                (Some(cmd), Some(description)) => {
                    let (desc, desc_clipped) = clip_text(&description, SUMMARY_CHARS * 2);
                    truncated |= desc_clipped;
                    Some(format!("{cmd}\n\n# {desc}"))
                }
                (Some(cmd), None) => Some(cmd),
                (None, Some(description)) => {
                    let (desc, desc_clipped) = clip_text(&description, DETAIL_CHARS);
                    truncated |= desc_clipped;
                    Some(format!("# {desc}"))
                }
                (None, None) => None,
            };
            (
                first,
                detail,
                Some(DetailKind::Command),
                Vec::new(),
                truncated,
            )
        }
        "Edit" => {
            let mut fields = Vec::new();
            if args["replace_all"].as_bool() == Some(true) {
                fields.push(field("范围", "全部相同的地方都替换"));
            }
            (
                relative(text("file_path"), cwd),
                diff(text("old_string"), text("new_string")),
                Some(DetailKind::Diff),
                fields,
                false,
            )
        }
        "MultiEdit" => {
            let edits = args["edits"].as_array().cloned().unwrap_or_default();
            let parts: Vec<String> = edits
                .iter()
                .enumerate()
                .filter_map(|(index, edit)| {
                    let body = diff(
                        edit["old_string"].as_str().unwrap_or_default(),
                        edit["new_string"].as_str().unwrap_or_default(),
                    )?;
                    Some(format!("@@ 第 {} 处\n{body}", index + 1))
                })
                .collect();
            (
                relative(text("file_path"), cwd),
                (!parts.is_empty()).then(|| parts.join("\n")),
                Some(DetailKind::Diff),
                vec![field("改动", &format!("{} 处", edits.len()))],
                false,
            )
        }
        "Write" => {
            let content = text("content");
            let (preview, truncated) = if content.is_empty() {
                (None, false)
            } else {
                let (clipped, was_clipped) =
                    clip_lines_and_chars(content, WRITE_PREVIEW_LINES, DETAIL_CHARS);
                (Some(clipped), was_clipped)
            };
            (
                relative(text("file_path"), cwd),
                preview,
                Some(DetailKind::Text),
                vec![field("行数", &format!("{} 行", content.lines().count()))],
                truncated,
            )
        }
        "NotebookEdit" => {
            let (fields, truncated) = picked(&["cell_id", "cell_type", "edit_mode"]);
            (
                relative(text("notebook_path"), cwd),
                some(text("new_source")),
                Some(DetailKind::Text),
                fields,
                truncated,
            )
        }
        "Read" => {
            let path = relative(text("file_path"), cwd);
            let (fields, truncated) = picked(&["offset", "limit", "pages"]);
            (path, None, None, fields, truncated)
        }
        "Grep" => {
            let (fields, truncated) = fields_except(args, &["pattern"]);
            (text("pattern").to_string(), None, None, fields, truncated)
        }
        "Glob" => {
            let (fields, truncated) = picked(&["path"]);
            (text("pattern").to_string(), None, None, fields, truncated)
        }
        "LS" => (relative(text("path"), cwd), None, None, Vec::new(), false),
        "WebFetch" => (
            text("url").to_string(),
            some(text("prompt")),
            Some(DetailKind::Text),
            Vec::new(),
            false,
        ),
        "WebSearch" => {
            let (fields, truncated) = picked(&["allowed_domains", "blocked_domains"]);
            (text("query").to_string(), None, None, fields, truncated)
        }
        "Agent" | "Task" => {
            let (fields, truncated) = picked(&["subagent_type", "model"]);
            (
                text("description").to_string(),
                some(text("prompt")),
                Some(DetailKind::Markdown),
                fields,
                truncated,
            )
        }
        "ExitPlanMode" => (
            "退出计划模式，按这个计划开始做".to_string(),
            some(text("plan")),
            Some(DetailKind::Markdown),
            Vec::new(),
            false,
        ),
        // Codex 的改動（*** Begin Patch … *** End Patch，放在 command 裡）：檔案當摘要，內容照改動畫。
        "apply_patch" => {
            let patch = [text("command"), text("patch"), text("input")]
                .into_iter()
                .find(|patch| !patch.is_empty())
                .unwrap_or_default();
            let (files, body) = codex_patch(patch, cwd);
            let summary = match files.len() {
                0 => String::new(),
                1 => files[0].clone(),
                count => format!("{} 等 {count} 个文件", files[0]),
            };
            (summary, body, Some(DetailKind::Diff), Vec::new(), false)
        }
        "AskUserQuestion" | "request_user_input" => {
            let questions = args["questions"].as_array().cloned().unwrap_or_default();
            let body: Vec<String> = questions
                .iter()
                .map(|question| {
                    let mut lines = vec![format!(
                        "**{}**{}",
                        question["question"].as_str().unwrap_or_default().trim(),
                        if question["multiSelect"].as_bool() == Some(true) {
                            "（可多选）"
                        } else {
                            ""
                        }
                    )];
                    for option in question["options"].as_array().into_iter().flatten() {
                        let label = option["label"].as_str().unwrap_or_default().trim();
                        lines.push(
                            match option["description"]
                                .as_str()
                                .map(str::trim)
                                .filter(|text| !text.is_empty())
                            {
                                Some(note) => format!("- {label}：{note}"),
                                None => format!("- {label}"),
                            },
                        );
                    }
                    lines.join("\n")
                })
                .collect();
            let first = questions
                .first()
                .and_then(|question| question["question"].as_str())
                .unwrap_or_default()
                .to_string();
            (
                first,
                (!body.is_empty()).then(|| body.join("\n\n")),
                Some(DetailKind::Markdown),
                Vec::new(),
                false,
            )
        }
        "TodoWrite" => {
            let todos = args["todos"].as_array().cloned().unwrap_or_default();
            let body: Vec<String> = todos
                .iter()
                .map(|todo| {
                    let mark = match todo["status"].as_str() {
                        Some("completed") => "✓",
                        Some("in_progress") => "▸",
                        _ => "○",
                    };
                    format!(
                        "{mark} {}",
                        todo["content"].as_str().unwrap_or_default().trim()
                    )
                })
                .collect();
            (
                format!("更新（{} 项）", todos.len()),
                (!body.is_empty()).then(|| body.join("\n")),
                Some(DetailKind::Text),
                Vec::new(),
                false,
            )
        }
        "Skill" => {
            let (fields, truncated) = fields_except(args, &["skill", "name", "command"]);
            (
                ["skill", "name", "command"]
                    .into_iter()
                    .map(text)
                    .find(|value| !value.is_empty())
                    .unwrap_or_default()
                    .to_string(),
                None,
                None,
                fields,
                truncated,
            )
        }
        _ => {
            let summary = match tool.strip_prefix("mcp__") {
                Some(rest) => match rest.split_once("__") {
                    Some((server, name)) => format!("{server} · {name}"),
                    None => rest.to_string(),
                },
                None => String::new(),
            };
            let (fields, truncated) = fields_except(args, &[]);
            (summary, None, None, fields, truncated)
        }
    }
}

/// Codex 的 apply_patch 內容整理成卡片的改動：每個檔案一段（`@@ 新增／修改／删除 路徑`），`+`、`-`、
/// 空白開頭的行照改動的寫法（`+ `、`- `、`  `）。傳回改到的檔案（相對於工作目錄）與內容。
fn codex_patch(patch: &str, cwd: Option<&str>) -> (Vec<String>, Option<String>) {
    let mut files = Vec::new();
    let mut lines = Vec::new();
    for line in patch.lines() {
        let header = [
            ("*** Add File: ", "新增"),
            ("*** Update File: ", "修改"),
            ("*** Delete File: ", "删除"),
            ("*** Move to: ", "移到"),
        ]
        .into_iter()
        .find_map(|(prefix, action)| line.strip_prefix(prefix).map(|path| (action, path)));
        if let Some((action, path)) = header {
            let path = relative(path.trim(), cwd);
            if action != "移到" {
                files.push(path.clone());
            }
            lines.push(format!("@@ {action} {path}"));
            continue;
        }
        if line.starts_with("*** ") {
            continue;
        }
        if let Some(rest) = line.strip_prefix("@@") {
            let rest = rest.trim();
            if !rest.is_empty() {
                lines.push(format!("@@ {rest}"));
            }
        } else if let Some(rest) = line.strip_prefix('+') {
            lines.push(format!("+ {rest}"));
        } else if let Some(rest) = line.strip_prefix('-') {
            lines.push(format!("- {rest}"));
        } else {
            lines.push(format!("  {}", line.strip_prefix(' ').unwrap_or(line)));
        }
    }
    (files, (!lines.is_empty()).then(|| lines.join("\n")))
}

/// 舊的與新的文字比成改動：前後相同的行只留兩行當上下文，中間刪掉的標 `- `、加上的標 `+ `。
fn diff(old: &str, new: &str) -> Option<String> {
    if old.is_empty() && new.is_empty() {
        return None;
    }
    const CONTEXT: usize = 2;
    let before: Vec<&str> = old.lines().collect();
    let after: Vec<&str> = new.lines().collect();
    let mut head = 0;
    while head < before.len() && head < after.len() && before[head] == after[head] {
        head += 1;
    }
    let mut tail = 0;
    while tail < before.len() - head
        && tail < after.len() - head
        && before[before.len() - 1 - tail] == after[after.len() - 1 - tail]
    {
        tail += 1;
    }
    let mut lines = Vec::new();
    if head > CONTEXT {
        lines.push("  ⋯".to_string());
    }
    lines.extend(
        before[head.saturating_sub(CONTEXT)..head]
            .iter()
            .map(|line| format!("  {line}")),
    );
    lines.extend(
        before[head..before.len() - tail]
            .iter()
            .map(|line| format!("- {line}")),
    );
    lines.extend(
        after[head..after.len() - tail]
            .iter()
            .map(|line| format!("+ {line}")),
    );
    let rest = &before[before.len() - tail..];
    lines.extend(rest.iter().take(CONTEXT).map(|line| format!("  {line}")));
    if tail > CONTEXT {
        lines.push("  ⋯".to_string());
    }
    Some(lines.join("\n"))
}

fn field(name: &str, value: &str) -> Field {
    Field {
        name: name.to_string(),
        value: value.to_string(),
    }
}

/// 常見的參數換成看得懂的名稱；其他照原本的名稱（MCP 工具的參數是它自己的 API）。
fn field_name(key: &str) -> String {
    match key {
        "path" => "路径",
        "file_path" | "notebook_path" => "文件",
        "pattern" => "匹配",
        "glob" => "文件筛选",
        "type" => "文件类型",
        "output_mode" => "输出",
        "-i" => "不分大小写",
        "-n" => "显示行号",
        "-A" => "后几行",
        "-B" => "前几行",
        "-C" => "前后几行",
        "multiline" => "跨行匹配",
        "head_limit" => "最多几条",
        "offset" => "从第几行",
        "limit" => "读几行",
        "pages" => "页",
        "url" => "网址",
        "query" => "搜索",
        "prompt" => "要求",
        "description" => "说明",
        "subagent_type" => "子代理类型",
        "model" => "模型",
        "allowed_domains" => "只看这些网站",
        "blocked_domains" => "不看这些网站",
        "cell_id" => "单元格",
        "cell_type" => "单元格类型",
        "edit_mode" => "方式",
        "args" => "参数",
        other => other,
    }
    .to_string()
}

/// 參數的值：字串照原樣（太長的保留首尾截斷並回傳是否截斷），數字與布林照寫，字串陣列用頓號接起來，其他照縮排的 JSON。
fn field_value(value: &Value) -> (String, bool) {
    match value {
        Value::String(text) => clip_lines_and_chars(text, 8, 600),
        Value::Array(items) if items.iter().all(Value::is_string) => clip_inline(
            &items
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("、"),
            600,
        ),
        Value::Array(_) | Value::Object(_) => clip_lines_and_chars(
            &serde_json::to_string_pretty(value).unwrap_or_default(),
            12,
            1200,
        ),
        other => (other.to_string(), false),
    }
}

/// 空的參數（null、空字串、空陣列、空物件）不列。
fn blank(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::String(text) => text.trim().is_empty(),
        Value::Array(items) => items.is_empty(),
        Value::Object(map) => map.is_empty(),
        _ => false,
    }
}

/// 列出這幾項參數（有給的才列），並回傳是否有任一值因過長被截斷。
fn fields_of(args: &Value, keys: &[&str]) -> (Vec<Field>, bool) {
    let mut truncated = false;
    let fields = keys
        .iter()
        .filter_map(|key| {
            let value = args.get(*key).filter(|value| !blank(value))?;
            let (text, was_clipped) = field_value(value);
            truncated |= was_clipped;
            Some(field(&field_name(key), &text))
        })
        .collect();
    (fields, truncated)
}

/// 列出全部參數（不含已經當成摘要的那幾項），最多 FIELD_LIMIT 項，並回傳是否有截斷。
fn fields_except(args: &Value, skip: &[&str]) -> (Vec<Field>, bool) {
    let Some(map) = args.as_object() else {
        return (Vec::new(), false);
    };
    let mut truncated = false;
    let mut fields: Vec<Field> = map
        .iter()
        .filter(|(key, value)| !skip.contains(&key.as_str()) && !blank(value))
        .map(|(key, value)| {
            let (text, was_clipped) = field_value(value);
            truncated |= was_clipped;
            field(&field_name(key), &text)
        })
        .collect();
    if fields.len() > FIELD_LIMIT {
        let rest = fields.len() - FIELD_LIMIT;
        fields.truncate(FIELD_LIMIT);
        fields.push(field("…", &format!("还有 {rest} 项")));
        truncated = true;
    }
    (fields, truncated)
}

/// 拒絕時你說的理由最多留多少字。
pub(crate) const REASON_CHARS: usize = 2000;

/// 交回 CLI 的決定（hookSpecificOutput.decision），格式照 CLI（harness/ 的 `Cli::decision`）；在終端裡選是
/// None。拒絕時寫了理由（`reason`，該怎麼做）：不停下這一輪，CLI 帶著這段話接著做；沒寫就停下來。
/// 回答提問：允許，工具的輸入照原本的加上 `answers`（已經照 `answers_for` 整理好）。
pub fn decision_json(
    cli: &dyn Cli,
    decision: Decision,
    suggestions: &[Value],
    reason: Option<&str>,
    answer: Option<(&Value, serde_json::Map<String, Value>)>,
) -> Option<Value> {
    cli.decision(Verdict {
        decision,
        suggestions,
        reason,
        answer,
    })
}

/// hook 這一端（CLI 啟動的子程序，很快結束）：讀 CLI 給的 JSON，交給後端，等決定。任何錯誤都
/// 什麼都不輸出、以 0 結束，CLI 照原本的方式在終端問你。MessageDisplay（`display`）也走這裡：
/// 後端收下那一段馬上回空的，什麼都不輸出，畫面照原文顯示。
pub fn hook(data_dir: &Path, session: &str) {
    let mut input = Vec::new();
    let _ = std::io::stdin().take(INPUT_LIMIT).read_to_end(&mut input);
    if let Some(output) = hook_reply(data_dir, session, &input) {
        let mut stdout = std::io::stdout();
        let _ = writeln!(stdout, "{output}");
        let _ = stdout.flush();
    }
}

/// hook 要印給 CLI 的那一行（`hook` 拿 stdin 來問）：連不上後端、送不出去、讀不到或讀不懂回覆都是 `None`，什麼都
/// 不印，CLI 照原本的方式在終端問（不會替你放行）。Unix 經 unix socket、Windows 經 named pipe（system/ipc.rs）。
pub fn hook_reply(data_dir: &Path, session: &str, input: &[u8]) -> Option<Value> {
    uuid::Uuid::parse_str(session).ok()?;
    let value = serde_json::from_slice::<Value>(input).ok()?;
    let path = crate::sockets::fitted(&data_dir.join(SOCKET));
    crate::sockets::prepare(&path, false).ok()?;
    let mut stream = crate::system::ipc::Stream::connect(&path).ok()?;
    let request = json!({ "session": session, "input": value });
    writeln!(stream, "{request}").ok()?;
    let mut line = String::new();
    BufReader::new(&stream).read_line(&mut line).ok()?;
    let response = serde_json::from_str::<Value>(&line).ok()?;
    let decision = response.get("decision").filter(|value| value.is_object())?;
    Some(json!({
        "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": decision,
        }
    }))
}

/// 團隊協調命令等後端回覆最多多久。`assign` 可能要恢復或啟動成員的 CLI、建 worktree，還要排在同一團隊
/// 別的派發、合併後面，原本的 15 秒常常不夠：CLI 以為失敗而重試，後端卻已建好任務（重試相同的 `assign` 也不會重複建立，見 teams.rs 的 `repeated_assign`）。
const TEAM_WAIT: Duration = Duration::from_secs(300);

/// 透過本機資料目錄的 `hooks.sock` 向運行中的 Tap-Code 後端發送一行 JSON 協調請求並讀取回應。
pub fn send_ipc(data_dir: &Path, request: &Value) -> anyhow::Result<Value> {
    send_ipc_with_timeout(data_dir, request, TEAM_WAIT)
}

pub(crate) fn send_ipc_with_timeout(
    data_dir: &Path,
    request: &Value,
    timeout: Duration,
) -> anyhow::Result<Value> {
    if !crate::system::ipc::ASYNC_SUPPORTED {
        anyhow::bail!("当前系统不支持与执行内核的本机连接，无法使用团队命令")
    }
    {
        let path = crate::sockets::fitted(&data_dir.join(SOCKET));
        crate::sockets::prepare(&path, false)?;
        let mut stream = crate::system::ipc::Stream::connect(&path).map_err(|err| {
            anyhow::anyhow!(
                "无法连接运行中的 Tap-Code 后端（{}）：{err}",
                path.display()
            )
        })?;
        stream.set_read_timeout(Some(timeout))?;
        let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
        writeln!(stream, "{request}")?;
        stream.flush()?;
        let mut line = String::new();
        if let Err(error) = BufReader::new(&stream).read_line(&mut line) {
            if matches!(
                error.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
            ) {
                if request["team"] == "verify" {
                    anyhow::bail!("读取验证状态超时，工作仍可在团队验证队列中查看");
                }
                anyhow::bail!(
                    "后端在 {} 分钟内未回复，操作可能仍在进行；请先运行 team status 确认结果，重新运行相同的 assign 不会重复分派",
                    timeout.as_secs() / 60
                );
            }
            return Err(error.into());
        }
        let value: Value = serde_json::from_str(&line)
            .map_err(|err| anyhow::anyhow!("后端返回数据格式异常：{err}"))?;
        Ok(value)
    }
}

/// 後端這一端：在資料目錄開本機連線（Unix 是 unix socket，Windows 是 named pipe；都只有這個使用者連得進來），
/// 一個連線一個請求。沒有非同步本機通訊的系統不開：hook 與團隊命令連不上，CLI 照原本的方式在終端問。
pub fn spawn(state: Arc<AppState>, data_dir: &Path) {
    if !crate::system::ipc::ASYNC_SUPPORTED {
        return;
    }
    let path = crate::sockets::fitted(&data_dir.join(SOCKET));
    if let Err(error) = crate::sockets::prepare(&path, true) {
        crate::log_error!("无法开启权限请求的连接：{error}");
        return;
    }
    let listener = match crate::system::ipc::AsyncListener::bind_private(&path) {
        Ok(listener) => listener,
        Err(error) => {
            crate::log_error!("无法开启权限请求的连接：{error}");
            return;
        }
    };
    let sweeper = Arc::clone(&state);
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let wake = sweep_wake();
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            if !has_pending(&sweeper) {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = wake.notified() => {}
                }
                tick.reset();
                continue;
            }
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tick.tick() => {}
            }
            let state = Arc::clone(&sweeper);
            let _ = tokio::task::spawn_blocking(move || sweep(&state)).await;
        }
    });
    tokio::spawn(async move {
        loop {
            let Ok(stream) = listener.accept().await else {
                continue;
            };
            let state = Arc::clone(&state);
            tokio::spawn(async move {
                let _ = serve(state, stream).await;
            });
        }
    });
}

async fn serve(
    state: Arc<AppState>,
    stream: crate::system::ipc::AsyncStream,
) -> std::io::Result<()> {
    // 連線另一端的程序（核心給的，呼叫的一方無法偽造）：團隊協調命令照它認出是哪個會話在問。
    let peer = stream.peer_pid();
    let (read, mut write) = stream.into_split();
    let mut reader = tokio::io::BufReader::new(read.take(INPUT_LIMIT));
    let mut line = String::new();
    reader.read_line(&mut line).await?;
    let request: Value = serde_json::from_str(&line).unwrap_or_default();
    if request.get("team").is_some() {
        let reply = crate::teams::handle_ipc(&state, &request, peer).await;
        write.write_all(format!("{reply}\n").as_bytes()).await?;
        return Ok(());
    }
    let session = request["session"].as_str().unwrap_or_default().to_string();
    let input = request["input"].clone();
    let runtime = state.sessions.live_runtimes().into_iter().find(|runtime| {
        let info = runtime.info.lock().unwrap();
        info.id == session
            && info.status == "running"
            && crate::agents::defs::Kind::of(&info.agent).approval_hooks()
    });
    let Some(runtime) = runtime else {
        write.write_all(b"{}\n").await?;
        return Ok(());
    };
    let Some(cli) = crate::agents::defs::Kind::of(&runtime.info.lock().unwrap().agent).cli() else {
        write.write_all(b"{}\n").await?;
        return Ok(());
    };
    // Codex 的提問（PreToolUse，request_user_input）：記下題目、馬上回空的，CLI 照常在終端問；網頁上的
    // 提問卡回答時替你在終端選（見 `Pending::drive`）。其他工具不管。
    if input["hook_event_name"] == "PreToolUse" {
        if cli.drives_question(&input) {
            let id = uuid::Uuid::new_v4().to_string();
            let at = now();
            let mut view = describe(&id, &input, at);
            view.tool_use_id = input["tool_use_id"].as_str().map(str::to_string);
            view.drive = true;
            if !view.questions.is_empty() {
                runtime.approvals.lock().unwrap().push(Pending {
                    id,
                    view,
                    suggestions: Vec::new(),
                    input: input["tool_input"].clone(),
                    prompt: None,
                    at,
                    seen_waiting: false,
                    sender: None,
                    cli,
                    drive: true,
                    screen_fingerprint: None,
                    screen_generation: 0,
                    record_backed: false,
                    answering: false,
                    screen_missing_since: None,
                    outcome: None,
                });
                runtime.touch();
                wake_sweeper();
                state.sessions.changed.notify_waiters();
            }
        }
        write.write_all(b"{}\n").await?;
        return Ok(());
    }
    // 會話開始（Windows 的 Codex 照它綁定對話，見 harness 的 `session_started`）：記下紀錄的路徑、馬上回空的
    // （SessionStart 印出的字會變成給模型的上下文，什麼都不印）。只收這個會話自己的 Job 裡的程序送來的。
    if input["hook_event_name"] == "SessionStart" {
        let agent = runtime.info.lock().unwrap().agent.clone();
        let own = !cfg!(windows)
            || peer.and_then(crate::system::job::session_of).as_deref() == Some(session.as_str());
        if let (true, Some(pid), Some(harness)) =
            (own, runtime.pid, state.sessions.native.harness(&agent))
        {
            if harness.session_started(pid, &input) {
                runtime.touch();
                state.sessions.changed.notify_waiters();
            }
        }
        write.write_all(b"{}\n").await?;
        return Ok(());
    }
    if input["hook_event_name"] == "MessageDisplay" {
        if display(&runtime, &input) {
            runtime.touch();
            state.sessions.changed.notify_waiters();
        }
        write.write_all(b"{}\n").await?;
        return Ok(());
    }
    // CLI 自己審查的（Codex 的 Approve for me）：不建審批卡、馬上回空的，交給它的審查模型決定。若仍建立審批卡等待手動確認，CLI 自身的自動審查便不會執行。
    let asked = input.clone();
    if tokio::task::spawn_blocking(move || cli.reviews_itself(&asked))
        .await
        .unwrap_or(false)
    {
        write.write_all(b"{}\n").await?;
        return Ok(());
    }
    let id = uuid::Uuid::new_v4().to_string();
    let at = now();
    let view = describe(&id, &input, at);
    let (sender, receiver) = oneshot::channel();
    runtime.approvals.lock().unwrap().push(Pending {
        id: id.clone(),
        view: view.clone(),
        suggestions: input["permission_suggestions"]
            .as_array()
            .cloned()
            .unwrap_or_default(),
        input: input["tool_input"].clone(),
        prompt: input["prompt_id"].as_str().map(str::to_string),
        at,
        seen_waiting: false,
        sender: Some(sender),
        cli,
        drive: false,
        screen_fingerprint: None,
        screen_generation: 0,
        record_backed: false,
        answering: false,
        screen_missing_since: None,
        outcome: None,
    });
    runtime.touch();
    wake_sweeper();
    state.sessions.changed.notify_waiters();
    // 團隊成員的請求投影成時間線上的審批卡：在背景執行緒做（要查資料庫、拿團隊的鎖），不擋住這條
    // 執行緒；等它寫好再等決定，收場的結果才不會比卡片先寫進去。
    {
        let (state, session, view) = (Arc::clone(&state), session.clone(), view.clone());
        let _ = tokio::task::spawn_blocking(move || {
            crate::teams::on_approval_arrived(&state.store, &session, &view)
        })
        .await;
    }
    // 等你的決定；hook 被結束（CLI 逾時、程序結束）時連線會斷，讀到 EOF。
    let mut rest = [0u8; 64];
    let decision = tokio::select! {
        decided = receiver => decided.ok().flatten(),
        _ = reader.read(&mut rest) => None,
        _ = tokio::time::sleep(MAX_WAIT) => None,
    };
    // 怎麼收場的：網頁上決定的、終端裡選的、每秒的檢查認出失效的都先記在請求上；沒記到的（hook 斷線、
    // 逾時）算已失效。不論哪一種都把團隊時間線上的審批卡標成已處理，不會一直停在等你。
    let outcome = {
        let mut approvals = runtime.approvals.lock().unwrap();
        let outcome = approvals
            .iter()
            .find(|pending| pending.id == id)
            .and_then(|pending| pending.outcome.clone());
        approvals.retain(|pending| pending.id != id);
        outcome.unwrap_or(Outcome::Expired)
    };
    runtime.touch();
    wake_sweeper();
    state.sessions.changed.notify_waiters();
    {
        let (state, id) = (Arc::clone(&state), id.clone());
        drop(tokio::task::spawn_blocking(move || {
            crate::teams::on_approval_resolved(&state.store, &id, &outcome)
        }));
    }
    let response = match decision {
        Some(decision) => json!({ "decision": decision }),
        None => json!({}),
    };
    write.write_all(format!("{response}\n").as_bytes()).await?;
    Ok(())
}

/// MessageDisplay hook 交來的一段回覆原文：記下來（見 `Shown`）。有提問在等你時傳回 true，
/// 呼叫的一方通知網頁，提問卡上的說明跟著補上晚到的那幾行。
pub fn display(runtime: &crate::sessions::Runtime, input: &Value) -> bool {
    runtime.shown.lock().unwrap().add(input, now());
    runtime
        .approvals
        .lock()
        .unwrap()
        .iter()
        .any(|pending| pending.open() && !pending.view.questions.is_empty())
}

/// 交給 hook 或終端審批時的問題。
#[derive(Debug, PartialEq, Eq)]
pub enum AnswerError {
    /// 找不到這個請求（已經處理或已在終端選擇）。
    Gone,
    /// 同一張卡正由另一請求執行終端代按中，禁止重複送鍵。
    InProgress,
    /// 送出任何按鍵前即發現終端畫面已變化，未送鍵，請重新整理。
    Stale(String),
    /// 無法確認終端狀態，或已送出部分按鍵後畫面異常／逾時未離開，須交由使用者在終端確認。
    Uncertain(String),
    /// 當前裝置未持有輸入權，拒絕向終端送鍵。
    InputControl(String),
    /// 終端剛有使用者直接按鍵操作，避免搶奪游標。
    TerminalBusy(String),
    /// 回答提問或參數不合規矩（還沒答完、題目對不上、選項與決定不符…）。
    Invalid(String),
}

/// HTTP 作答接口傳入的裝置輸入權驗證憑據（照團隊頁現有的 `LeaderInputAuth` 做法）。
#[derive(Clone, Copy)]
pub struct ApprovalAuth<'a> {
    pub sessions: &'a crate::sessions::Manager,
    pub credential_id: &'a str,
    pub page: Option<&'a str>,
    pub owner_key: Option<&'a str>,
}

/// 同步終端畫面解析出的審批／提問提示至 `runtime.approvals`，並與團隊時間線對齊。
/// - 已作答墓碑指紋未確實離開畫面時絕不重建新卡；畫面確認曾離開後再出現同指紋視為新世代、換新 id。
/// - 同世代內內容微調更新視圖、保持原 id，不重建卡片也不重複投影團隊時間線。
/// - 正在代按（`answering == true`）中的卡片不提前記成 `Outcome::Terminal`。
/// - 放鎖後先投影至團隊時間線再 `runtime.touch()`，避免頁面先拿到 id 作答時團隊尚未登記。
pub fn sync_screen_approval(
    store: &crate::storage::Store,
    runtime: &crate::sessions::Runtime,
    prompt: Option<ScreenPrompt>,
    at: u64,
) -> bool {
    let info = runtime.info.lock().unwrap().clone();
    let running = info.status == "running";
    let Some(cli) = crate::agents::defs::Kind::of(&info.agent).cli() else {
        return false;
    };
    let cli_state = runtime.cli.lock().unwrap().map(|(state, _)| state);
    let mut resolved: Vec<(String, Outcome)> = Vec::new();
    let mut arrived: Option<Approval> = None;
    let mut changed = false;

    {
        let mut screen_state = runtime.screen_approval.lock().unwrap();
        let mut approvals = runtime.approvals.lock().unwrap();

        if running
            && approvals.iter().any(|p| {
                p.is_screen() && p.answering && (p.outcome.is_none() || p.view.questions.len() > 1)
            })
        {
            return false;
        }
        match prompt.filter(|_| running) {
            Some(found) => {
                // 若畫面先前曾連續缺席超過門檻，代表舊面板已確實離開過，本次為新一次出現。
                let left_before = screen_state
                    .absent_since
                    .is_some_and(|since| at.saturating_sub(since) >= SCREEN_LEAVE_CONFIRM_MS);
                if left_before {
                    screen_state.last_seen_fingerprint = None;
                    screen_state.absent_since = None;
                    if screen_state.answered_tombstone.is_some() {
                        screen_state.answered_tombstone = None;
                        screen_state.tombstone_missing_since = None;
                    }
                } else {
                    screen_state.absent_since = None;
                }

                // 已作答的指紋尚未確實離開畫面 → 絕不以新 id 重建卡片！
                if screen_state.answered_tombstone.as_deref() == Some(&found.fingerprint) {
                    screen_state.tombstone_missing_since = None;
                    screen_state.last_seen_fingerprint = Some(found.fingerprint);
                } else if screen_state.dismissed_fingerprint.as_deref() == Some(&found.fingerprint)
                {
                    screen_state.dismissed_missing_since = None;
                    screen_state.last_seen_fingerprint = Some(found.fingerprint);
                } else {
                    // 畫面已換成另一個提示，清除舊墓碑與舊終端抑制。
                    if screen_state.answered_tombstone.is_some() {
                        screen_state.answered_tombstone = None;
                        screen_state.tombstone_missing_since = None;
                    }
                    if screen_state.dismissed_fingerprint.is_some() {
                        screen_state.dismissed_fingerprint = None;
                        screen_state.dismissed_missing_since = None;
                    }

                    let mut matched_in_place = false;
                    if !left_before {
                        if let Some(existing) = approvals.iter_mut().find(|pending| {
                            if !pending.is_screen()
                                || pending.screen_generation != screen_state.appearance_gen
                            {
                                return false;
                            }
                            if pending.screen_fingerprint.as_deref() == Some(&found.fingerprint) {
                                return true;
                            }
                            // 完整畫面先建卡、隨後對話紀錄寫完補齊：同世代同題號原地升級，保留原卡 ID 與前端表單指紋。
                            !pending.record_backed
                                && found.record_backed
                                && pending.view.tool == found.tool
                                && pending
                                    .view
                                    .questions
                                    .first()
                                    .zip(found.questions.first())
                                    .is_some_and(|(a, b)| a.header == b.header)
                        }) {
                            existing.screen_missing_since = None;
                            let ui_fp = existing.view.screen_fingerprint.clone();
                            existing.screen_fingerprint = Some(found.fingerprint.clone());
                            existing.record_backed = found.record_backed;
                            screen_state.last_seen_fingerprint = Some(found.fingerprint.clone());
                            // 同世代內視圖若有細節更新（如紀錄補齊、Amend 切換或折行刷新），原 id 與前端指紋保持不變。
                            let mut updated = found.to_approval(&existing.id, existing.at);
                            if ui_fp.is_some() {
                                updated.screen_fingerprint = ui_fp;
                            }
                            if existing.view != updated {
                                existing.view = updated;
                                changed = true;
                            }
                            matched_in_place = true;
                        }
                    }

                    if !matched_in_place {
                        // 若原終端審批卡片正處於多步驟代按過渡期間（例如 EnterWriteIn 已按 Enter
                        // 進入 Write-in 新指紋畫面，尚未進最終送鍵寫入 outcome），絕不把原卡誤記成
                        // Outcome::Terminal 收場，也絕不為中間過渡畫面另建暫時卡投影到團隊時間線。
                        let in_progress_transition = approvals.iter().any(|pending| {
                            pending.is_screen() && pending.answering && pending.outcome.is_none()
                        });
                        if !in_progress_transition {
                            // 舊世代或舊指紋的終端審批立即收場（保留其已寫入的 outcome，絕不覆成 Terminal）。
                            approvals.retain(|pending| {
                                if pending.is_screen() {
                                    let outcome =
                                        pending.outcome.clone().unwrap_or(Outcome::Terminal);
                                    resolved.push((pending.id.clone(), outcome));
                                    changed = true;
                                    false
                                } else {
                                    true
                                }
                            });
                            screen_state.appearance_gen =
                                screen_state.appearance_gen.saturating_add(1);
                            let gen = screen_state.appearance_gen;
                            let id = uuid::Uuid::new_v4().to_string();
                            let view = found.to_approval(&id, at);
                            approvals.push(Pending {
                                id,
                                view: view.clone(),
                                suggestions: Vec::new(),
                                input: Value::Null,
                                prompt: None,
                                at,
                                seen_waiting: true,
                                sender: None,
                                cli,
                                drive: false,
                                screen_fingerprint: Some(found.fingerprint.clone()),
                                screen_generation: gen,
                                record_backed: found.record_backed,
                                answering: false,
                                screen_missing_since: None,
                                outcome: None,
                            });
                            screen_state.last_seen_fingerprint = Some(found.fingerprint);
                            arrived = Some(view);
                            changed = true;
                        }
                    }
                }
            }
            None => {
                let absent_since = *screen_state.absent_since.get_or_insert(at);
                let confirmed_left = !running
                    || cli_state == Some(CliState::Idle)
                    || at.saturating_sub(absent_since) >= SCREEN_LEAVE_CONFIRM_MS;
                if confirmed_left {
                    screen_state.last_seen_fingerprint = None;
                }
                // 墓碑只在畫面確認離開（連續缺席達門檻、Idle 或停止）時才清除。
                if screen_state.answered_tombstone.is_some() {
                    if !running || cli_state == Some(CliState::Idle) {
                        screen_state.answered_tombstone = None;
                        screen_state.tombstone_missing_since = None;
                    } else {
                        let since = *screen_state.tombstone_missing_since.get_or_insert(at);
                        if at.saturating_sub(since) >= SCREEN_LEAVE_CONFIRM_MS {
                            screen_state.answered_tombstone = None;
                            screen_state.tombstone_missing_since = None;
                        }
                    }
                }
                // 處理終端抑制指紋的清除。
                if screen_state.dismissed_fingerprint.is_some() {
                    if !running || cli_state == Some(CliState::Idle) {
                        screen_state.dismissed_fingerprint = None;
                        screen_state.dismissed_missing_since = None;
                    } else {
                        let since = *screen_state.dismissed_missing_since.get_or_insert(at);
                        if at.saturating_sub(since) >= SCREEN_CLEAR_GRACE_MS {
                            screen_state.dismissed_fingerprint = None;
                            screen_state.dismissed_missing_since = None;
                        }
                    }
                }
                // 處理既有終端審批的去抖收場；正在代按中的卡交由代按流程收場，不誤記成 Terminal。
                let mut i = 0;
                while i < approvals.len() {
                    if !approvals[i].is_screen() {
                        i += 1;
                        continue;
                    }
                    if approvals[i].answering && running {
                        i += 1;
                        continue;
                    }
                    let drop_now = if !running {
                        true
                    } else if approvals[i].outcome.is_some() || cli_state == Some(CliState::Idle) {
                        true
                    } else {
                        let since = *approvals[i].screen_missing_since.get_or_insert(at);
                        at.saturating_sub(since) >= SCREEN_CLEAR_GRACE_MS
                    };
                    if drop_now {
                        let pending = approvals.remove(i);
                        let outcome = pending.outcome.unwrap_or_else(|| {
                            if running {
                                Outcome::Terminal
                            } else {
                                Outcome::Expired
                            }
                        });
                        resolved.push((pending.id, outcome));
                        changed = true;
                    } else {
                        i += 1;
                    }
                }
            }
        }
    }

    // 先寫團隊時間線投影（登記 PROJECTED）再通知頁面快照更新，避免作答早於投影到達。
    for (id, outcome) in resolved {
        crate::teams::on_approval_resolved(store, &id, &outcome);
    }
    if let Some(view) = arrived {
        crate::teams::on_approval_arrived(store, &info.id, &view);
    }
    if changed {
        runtime.touch();
    }
    changed
}

/// 會話結束時立即將尚未收場的終端畫面審批標為已失效並通知團隊時間線。
pub fn expire_screen_approvals(store: &crate::storage::Store, runtime: &crate::sessions::Runtime) {
    let mut resolved = Vec::new();
    {
        let mut screen_state = runtime.screen_approval.lock().unwrap();
        screen_state.dismissed_fingerprint = None;
        screen_state.dismissed_missing_since = None;
        screen_state.answered_tombstone = None;
        screen_state.tombstone_missing_since = None;
        screen_state.last_seen_fingerprint = None;
        screen_state.absent_since = None;
        let mut approvals = runtime.approvals.lock().unwrap();
        approvals.retain(|pending| {
            if pending.is_screen() {
                resolved.push((
                    pending.id.clone(),
                    pending.outcome.clone().unwrap_or(Outcome::Expired),
                ));
                false
            } else {
                true
            }
        });
    }
    if !resolved.is_empty() {
        for (id, outcome) in resolved {
            crate::teams::on_approval_resolved(store, &id, &outcome);
        }
        runtime.touch();
    }
}

/// 檢查終端畫面代按的輸入權（對話頁直接持輸入權，或統籌頁透過團隊統籌會話輸入權作答成員審批）。
fn check_screen_input_auth(
    store: &crate::storage::Store,
    runtime: &crate::sessions::Runtime,
    auth: ApprovalAuth<'_>,
) -> Result<(), AnswerError> {
    let leader_auth = crate::sessions::LeaderInputAuth {
        credential_id: auth.credential_id,
        page: auth.page,
        owner_key: auth.owner_key,
        freshly_woken: false,
    };
    match runtime.verify_team_leader_input(leader_auth) {
        Ok(()) => Ok(()),
        Err(session_denial) => {
            let session_id = runtime.info.lock().unwrap().id.clone();
            if crate::teams::verify_member_approval_input(
                store,
                auth.sessions,
                &session_id,
                auth.credential_id,
                auth.page,
                auth.owner_key,
            )
            .is_ok()
            {
                Ok(())
            } else {
                let message = if auth.page.is_none() && auth.owner_key.is_none() {
                    "当前客户端未提供输入权凭据，请刷新或更新客户端后重试，或在终端中处理"
                } else {
                    session_denial.message()
                };
                Err(AnswerError::InputControl(message.to_string()))
            }
        }
    }
}

/// 處理來自對話頁與統籌頁的審批／提問作答（無權限引數的簡便入口僅供單元測試使用）。
#[cfg(test)]
pub fn answer_with_options(
    store: &crate::storage::Store,
    runtime: &crate::sessions::Runtime,
    id: &str,
    decision: Decision,
    reason: Option<&str>,
    answers: Option<&serde_json::Map<String, Value>>,
    option_index: Option<usize>,
) -> Result<(), AnswerError> {
    answer_with_auth(
        store,
        runtime,
        id,
        decision,
        reason,
        answers,
        option_index,
        false,
        None,
    )
}

/// 退路卡片（會話串流的 `screen` 訊息）上按的一個鍵或一段文字：只接受持有這個會話輸入權的頁面（團隊頁沒有這個介面，
/// 不開放統籌代成員按鍵），核對當下畫面等待區域的指紋與代數後才寫入終端（見 `Runtime::send_screen_input`）。
/// 鍵與文字的格式先驗（400），再核對輸入權。
pub fn send_screen_input(
    runtime: &crate::sessions::Runtime,
    fingerprint: &str,
    generation: u64,
    input: ScreenInput<'_>,
    auth: Option<ApprovalAuth<'_>>,
) -> Result<(), AnswerError> {
    runtime.send_screen_input(fingerprint, generation, input, || match auth {
        Some(auth) => check_session_input_auth(runtime, auth),
        None => Ok(()),
    })
}

/// 只核對這個會話自己的輸入權（不接受統籌代成員作答的權限）。
fn check_session_input_auth(
    runtime: &crate::sessions::Runtime,
    auth: ApprovalAuth<'_>,
) -> Result<(), AnswerError> {
    let leader_auth = crate::sessions::LeaderInputAuth {
        credential_id: auth.credential_id,
        page: auth.page,
        owner_key: auth.owner_key,
        freshly_woken: false,
    };
    runtime
        .verify_team_leader_input(leader_auth)
        .map_err(|denial| {
            let message = if auth.page.is_none() && auth.owner_key.is_none() {
                "当前客户端未提供输入权凭据，请刷新或更新客户端后重试"
            } else {
                denial.message()
            };
            AnswerError::InputControl(message.to_string())
        })
}

/// 處理來自對話頁與統籌頁的審批／提問作答（支援 hook、Codex drive 與終端畫面核對指紋代按）。
/// 此函式可能執行短暫終端按鍵與重繪確認，呼叫端應放在 `spawn_blocking`。
#[allow(clippy::too_many_arguments)]
pub fn answer_with_auth(
    store: &crate::storage::Store,
    runtime: &crate::sessions::Runtime,
    id: &str,
    decision: Decision,
    reason: Option<&str>,
    answers: Option<&serde_json::Map<String, Value>>,
    option_index: Option<usize>,
    allow_persist: bool,
    auth: Option<ApprovalAuth<'_>>,
) -> Result<(), AnswerError> {
    let screen_target = {
        let approvals = runtime.approvals.lock().unwrap();
        approvals
            .iter()
            .find(|pending| pending.id == id && pending.is_screen())
            .and_then(|pending| {
                pending
                    .screen_fingerprint
                    .clone()
                    .map(|fp| (fp, pending.view.clone(), pending.answering))
            })
    };
    // hook 審批與 hook 提問由使用者本人回應提示、非替使用者在終端按鍵，依產品決定維持任何裝置皆可作答、不核對輸入權；
    // 只有下方終端畫面審批（例如 agy 卡片）因替使用者送終端按鍵，照舊核對輸入權。
    let Some((expected_fp, view, already_answering)) = screen_target else {
        return answer(runtime, id, decision, reason, answers);
    };

    if already_answering && decision != Decision::Terminal {
        return Err(AnswerError::InProgress);
    }

    // 「在终端里选」：不送任何按鍵，暫時抑制此指紋重彈並收場團隊時間線卡片。
    if decision == Decision::Terminal {
        let removed = {
            let mut screen_state = runtime.screen_approval.lock().unwrap();
            let mut approvals = runtime.approvals.lock().unwrap();
            let Some(pos) = approvals.iter().position(|pending| pending.id == id) else {
                return Err(AnswerError::Gone);
            };
            if approvals[pos].answering {
                return Err(AnswerError::InProgress);
            }
            approvals.remove(pos);
            screen_state.dismissed_fingerprint = Some(expected_fp);
            screen_state.dismissed_missing_since = None;
            true
        };
        if removed {
            crate::teams::on_approval_resolved(
                store,
                id,
                &Outcome::Decided {
                    decision: Decision::Terminal,
                    message: None,
                },
            );
            runtime.touch();
        }
        return Ok(());
    }

    // 對會寫入終端按鍵的畫面審批，先檢查輸入權。
    if let Some(auth) = auth {
        check_screen_input_auth(store, runtime, auth)?;
    }

    // 提問作答先做格式校驗（不合法直接回 400，不動終端）。
    if decision == Decision::Answer && !view.questions.is_empty() {
        let _ = answers_for(&view.questions, answers.unwrap_or(&serde_json::Map::new()))
            .map_err(AnswerError::Invalid)?;
    }

    // 持輸入鎖原子佔住該卡、核對最新畫面指紋與按鍵計畫並安全代按；任何異常依是否送鍵回報 409。
    let drive_result = runtime.drive_screen_approval(
        id,
        &expected_fp,
        ScreenActionRequest {
            decision,
            reason,
            answers,
            option_index,
            allow_persist,
        },
        || {
            if let Some(auth) = auth {
                check_screen_input_auth(store, runtime, auth)
            } else {
                Ok(())
            }
        },
    );

    let outcome = Outcome::Decided {
        decision,
        message: reason
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_string),
    };

    if let Err(err) = drive_result {
        match &err {
            AnswerError::Stale(_) => {
                let current = runtime.screen_prompt();
                sync_screen_approval(store, runtime, current, now());
            }
            AnswerError::Uncertain(_) => {
                // 若最後一鍵已送出但畫面未在期限內離開：卡片以 Uncertain 收場並保留墓碑，
                // 既防止同步以新 id 重建導致再按一次，也絕不把未確認結果誤記成「已允许」／「已拒绝」。
                let maybe_removed = {
                    let screen_state = runtime.screen_approval.lock().unwrap();
                    let tombstoned =
                        screen_state.answered_tombstone.as_deref() == Some(expected_fp.as_str());
                    let mut approvals = runtime.approvals.lock().unwrap();
                    // 末題畫面的墓碑與整張卡的指紋不同；以該卡自己的不確定結果收場。
                    approvals
                        .iter()
                        .position(|p| {
                            p.id == id && (tombstoned || p.outcome == Some(Outcome::Uncertain))
                        })
                        .map(|pos| {
                            let pending = approvals.remove(pos);
                            match pending.outcome {
                                Some(Outcome::Decided { .. }) | None => Outcome::Uncertain,
                                Some(other) => other,
                            }
                        })
                };
                if let Some(final_outcome) = maybe_removed {
                    crate::teams::on_approval_resolved(store, id, &final_outcome);
                    runtime.touch();
                }
                if view.questions.len() > 1 {
                    sync_screen_approval(store, runtime, runtime.screen_prompt(), now());
                }
            }
            _ => {}
        }
        return Err(err);
    }

    let removed_outcome = {
        let mut approvals = runtime.approvals.lock().unwrap();
        if let Some(pos) = approvals.iter().position(|pending| pending.id == id) {
            let pending = approvals.remove(pos);
            Some(pending.outcome.unwrap_or(outcome))
        } else {
            None
        }
    };
    if let Some(final_outcome) = removed_outcome {
        crate::teams::on_approval_resolved(store, id, &final_outcome);
        runtime.touch();
    }
    // 送鍵後若立即進入下一題或下一個提示（例如 Question 1/2 → 2/2），馬上同步給頁面與團隊。
    let next = runtime.screen_prompt();
    if next.as_ref().is_some_and(|p| p.fingerprint != expected_fp) {
        sync_screen_approval(store, runtime, next, now());
    }
    Ok(())
}

/// 你在網頁上按了：把決定交給等著的 hook。回答提問（`Decision::Answer`）時帶上每一題的答案。
pub fn answer(
    runtime: &crate::sessions::Runtime,
    id: &str,
    decision: Decision,
    reason: Option<&str>,
    answers: Option<&serde_json::Map<String, Value>>,
) -> Result<(), AnswerError> {
    let mut approvals = runtime.approvals.lock().unwrap();
    // Codex 的提問：網頁已經在終端替你選好了（或改到終端答），收起卡片就好。沒有等著的 hook 會在結束時
    // 通知網頁，這裡自己記一筆變動（呼叫的一方再通知）。
    if let Some(at) = approvals
        .iter()
        .position(|pending| pending.id == id && pending.drive)
    {
        approvals.remove(at);
        runtime.touch();
        return Ok(());
    }
    let Some(pending) = approvals
        .iter_mut()
        .find(|pending| pending.id == id && pending.sender.is_some())
    else {
        return Err(AnswerError::Gone);
    };
    let answered = match decision {
        Decision::Answer => Some((
            &pending.input,
            answers_for(
                &pending.view.questions,
                answers.unwrap_or(&serde_json::Map::new()),
            )
            .map_err(AnswerError::Invalid)?,
        )),
        _ => None,
    };
    let mut value = decision_json(
        pending.cli,
        decision,
        &pending.suggestions,
        reason,
        answered,
    );
    // 提問按了「不回答」：跟 CLI 說是沒回答，不是拒絕了什麼操作。
    if decision == Decision::Deny && !pending.view.questions.is_empty() {
        if let Some(value) = value.as_mut().filter(|value| value["interrupt"] == true) {
            value["message"] = json!("用户在 Tap-Code 里没有回答这些问题");
        }
    }
    let rule = (decision == Decision::AllowSession)
        .then(|| pending.view.session_rule.clone())
        .flatten();
    // 在同一段鎖裡記下怎麼收場的：等著的 hook 收到決定時一定讀得到（見 `serve`）。
    pending.outcome = Some(Outcome::Decided {
        decision,
        message: reason
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_string),
    });
    let cli = pending.cli;
    let resolved = value.is_some();
    let sent = pending
        .sender
        .take()
        .is_some_and(|sender| sender.send(value).is_ok());
    if !sent {
        return Err(AnswerError::Gone);
    }
    if resolved && !approvals.iter().any(Pending::open) {
        let mut program = runtime.program.lock().unwrap();
        if program
            .as_ref()
            .is_some_and(|(state, kind)| cli.resolves_permission_wait(state, kind.as_deref()))
        {
            // 保留 CLI 曾回報狀態的事實，避免把完成鈴聲當成新的審批；忙閒仍由外掛讀紀錄。
            *program = Some(("working".into(), None));
        }
    }
    // 記下交給 CLI 的「本会话都允许」：會話的「权限与设置」列出來（重新連接就清掉）。
    if let Some(rule) = rule {
        drop(approvals);
        let mut granted = runtime.granted.lock().unwrap();
        if !granted.contains(&rule) {
            granted.push(rule);
        }
    }
    Ok(())
}

/// 不再算數的請求如何收場：看過它在等你、之後不再等，是已在終端中選擇；會話結束、未曾等你就已空閒的
/// 算已失效。
fn stale_outcome(running: bool, seen_waiting: bool, cli: Option<CliState>) -> Outcome {
    if running && seen_waiting && cli != Some(CliState::Waiting) {
        Outcome::Terminal
    } else {
        Outcome::Expired
    }
}

/// 每秒看一次：CLI 不再等你（在終端選了）、會話結束了，或一直沒在等你又閒下來，請求就不算數。
fn sweep_wake() -> &'static tokio::sync::Notify {
    static WAKE: std::sync::OnceLock<tokio::sync::Notify> = std::sync::OnceLock::new();
    WAKE.get_or_init(tokio::sync::Notify::new)
}

fn wake_sweeper() {
    sweep_wake().notify_one();
}

fn has_pending(state: &AppState) -> bool {
    state
        .sessions
        .live_runtimes()
        .into_iter()
        .any(|runtime| !runtime.approvals.lock().unwrap().is_empty())
}

fn sweep(state: &Arc<AppState>) {
    let at = now();
    for runtime in state.sessions.live_runtimes() {
        let mut approvals = runtime.approvals.lock().unwrap();
        if approvals.is_empty() {
            continue;
        }
        let running = runtime.info.lock().unwrap().status == "running";
        let cli = runtime.cli.lock().unwrap().map(|(state, _)| state);
        for pending in approvals.iter_mut() {
            if cli == Some(CliState::Waiting) {
                pending.seen_waiting = true;
            }
            let stale = !running
                || (pending.seen_waiting && cli != Some(CliState::Waiting))
                || (!pending.seen_waiting
                    && cli == Some(CliState::Idle)
                    && at.saturating_sub(pending.at) > IDLE_GRACE_MS);
            if stale {
                if let Some(sender) = pending.sender.take() {
                    pending.outcome = Some(stale_outcome(running, pending.seen_waiting, cli));
                    let _ = sender.send(None);
                }
            }
        }
        // Codex 的提問沒有等著的 hook：會話結束、或這一輪做完了（閒著超過一下）就收起。
        // 終端畫面審批由 `sync_screen_approval` 去抖管理，此處僅在會話停止時兜底清理。
        let before = approvals.len();
        let mut expired_screen = Vec::new();
        approvals.retain(|pending| {
            if pending.is_screen() {
                if running {
                    return true;
                }
                expired_screen.push((
                    pending.id.clone(),
                    pending.outcome.clone().unwrap_or(Outcome::Expired),
                ));
                return false;
            }
            !pending.drive
                || (running
                    && !(cli == Some(CliState::Idle)
                        && at.saturating_sub(pending.at) > IDLE_GRACE_MS))
        });
        if approvals.len() != before {
            drop(approvals);
            runtime.touch();
            state.sessions.changed.notify_waiters();
            for (id, outcome) in expired_screen {
                crate::teams::on_approval_resolved(&state.store, &id, &outcome);
            }
        }
    }
}

/// 測試用：照 CLI 給的請求建一個等著決定的請求（傳回收決定的那一端）。
#[cfg(test)]
pub fn pending_for_test(id: &str, input: Value) -> (Pending, oneshot::Receiver<Option<Value>>) {
    let (sender, receiver) = oneshot::channel();
    let pending = Pending {
        id: id.to_string(),
        view: describe(id, &input, now()),
        suggestions: input["permission_suggestions"]
            .as_array()
            .cloned()
            .unwrap_or_default(),
        input: input["tool_input"].clone(),
        prompt: input["prompt_id"].as_str().map(str::to_string),
        at: now(),
        seen_waiting: false,
        sender: Some(sender),
        cli: crate::harness::cli::of(input["agent"].as_str().unwrap_or("claude")).unwrap(),
        drive: false,
        screen_fingerprint: None,
        screen_generation: 0,
        record_backed: false,
        answering: false,
        screen_missing_since: None,
        outcome: None,
    };
    (pending, receiver)
}

/// 測試用：Codex 的提問（hook 不等決定，網頁回答時在終端替你選）。
#[cfg(test)]
pub fn drive_for_test(id: &str, input: Value) -> Pending {
    let (mut pending, _) = pending_for_test(id, input);
    pending.sender = None;
    pending.cli = crate::harness::cli::of("codex").unwrap();
    pending.drive = true;
    pending.view.drive = true;
    pending
}

/// 會話快照裡的：最早的那一個還沒決定的請求與目前尚未決定的總數。提問帶上提問前的說明（CLI 掛著 MessageDisplay hook 時）。
pub fn first_with_count(runtime: &crate::sessions::Runtime) -> Option<(Approval, usize)> {
    let approvals = runtime.approvals.lock().unwrap();
    let mut first: Option<&Pending> = None;
    let mut count = 0usize;
    for pending in approvals.iter() {
        if pending.open() {
            if first.is_none() {
                first = Some(pending);
            }
            count += 1;
        }
    }
    let pending = first?;
    let mut view = pending.view.clone();
    if !view.questions.is_empty() {
        let shown = runtime.shown.lock().unwrap();
        if shown.hooked {
            view.lead = Some(shown.lead(pending.prompt.as_deref(), pending.at));
        }
    }
    Some((view, count))
}

/// 會話快照裡的：最早的那一個還沒決定的請求。提問帶上提問前的說明（CLI 掛著 MessageDisplay hook 時）。
pub fn first(runtime: &crate::sessions::Runtime) -> Option<Approval> {
    first_with_count(runtime).map(|(view, _)| view)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn claude() -> &'static dyn Cli {
        crate::harness::cli::of("claude").unwrap()
    }

    fn codex() -> &'static dyn Cli {
        crate::harness::cli::of("codex").unwrap()
    }

    #[test]
    fn codex_leaves_auto_review_turns_to_its_own_reviewer() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout.jsonl");
        let context = |turn: &str, reviewer: &str| {
            json!({"type":"turn_context","payload":{"turn_id":turn,"approvals_reviewer":reviewer}})
                .to_string()
        };
        std::fs::write(
            &path,
            format!(
                "{}\n{}\n",
                context("t1", "user"),
                context("t2", "auto_review")
            ),
        )
        .unwrap();
        let ask = |turn: &str| json!({"hook_event_name":"PermissionRequest","tool_name":"Bash","transcript_path":path.to_str().unwrap(),"turn_id":turn});
        // Approve for me 的那一輪交給 Codex 的審查；Ask for approval 的照舊建卡。
        assert!(codex().reviews_itself(&ask("t2")));
        assert!(!codex().reviews_itself(&ask("t1")));
        // 沒帶那一輪（舊版的 hook 輸入）照舊建卡；Claude Code 沒有這種審查。
        assert!(!codex()
            .reviews_itself(&json!({"tool_name":"Bash","transcript_path":path.to_str().unwrap()})));
        assert!(!claude().reviews_itself(&ask("t2")));
    }

    /// 讀不出選項的畫面寫進日誌時只有結構與首尾幾列的開頭，長的英數字串（像金鑰的）只留前 4 個字。
    #[test]
    fn unreadable_screens_are_logged_without_their_full_text() {
        let lines: Vec<String> = [
            "export TOKEN=sk-abcdefghijklmnopqrstuvwxyz0123456789",
            "",
            "middle line that should not be logged",
            "Allow calling this tool? DB_PASSWORD=p@ss!w0rd",
            "esc to cancel",
        ]
        .iter()
        .map(|line| line.to_string())
        .collect();
        let wait = ScreenWait::new(
            ScreenRegion {
                lines,
                text: true,
                choices: None,
            },
            80,
            &[],
        );
        let note = unreadable_screen_note(&wait);
        assert!(note.starts_with("80 栏，5 行（4 行有内容）"), "{note}");
        // 不記畫面上方（對話、命令輸出）。
        assert!(!note.contains("TOKEN"), "{note}");
        assert!(!note.contains("middle line"), "{note}");
        assert!(
            note.contains("末尾 「Allow calling this tool? DB_PASSWORD=…」 「esc to cancel」"),
            "{note}"
        );
    }

    /// 日誌的遮罩：短的、帶標點的密碼與「冒號、旗標、password 之後的字」都遮掉，網址只留到 `?`。
    #[test]
    fn log_masking_hides_short_and_punctuated_secrets() {
        for (line, secret) in [
            ("DB_PASSWORD=p@ss!w0rd", "p@ss!w0rd"),
            ("password: Tr0ub4dor&3", "Tr0ub4dor&3"),
            ("token=abcdef123456", "abcdef123456"),
            ("SSH pass: correct.horse.battery.staple", "correct.horse"),
            ("PGPASSWORD=Sup3r$ecret!", "Sup3r$ecret!"),
            ("pw=Qx7!kL2#", "Qx7!kL2#"),
            ("mysql --password hunter2 -u root", "hunter2"),
            ("login pass hunter2", "hunter2"),
            ("api_key:Qx7!kL2#", "Qx7!kL2#"),
            ("curl https://example.com/a?token=abc&x=1", "token=abc"),
            ("Bearer eyJhbGciOiJIUzI1NiJ9", "eyJhbGciOiJIUzI1NiJ9"),
            ("AIzaSyDabcdefghijklmnopqrstuvwxyz", "abcdefghijklmnop"),
        ] {
            let masked = mask_line(line);
            assert!(!masked.contains(secret), "{line} -> {masked}");
        }
        // 一般的提示列照原文。
        assert_eq!(
            mask_line("↑/↓ Navigate · enter Toggle"),
            "↑/↓ Navigate · enter Toggle"
        );
    }

    #[test]
    fn describes_bash_edits_and_session_rules() {
        let input = json!({
            "tool_name": "Bash",
            "cwd": "/work/app",
            "tool_input": { "command": "rm -rf node_modules\nnpm ci", "description": "Reinstall" },
            "permission_suggestions": [
                { "type": "addRules", "rules": [{ "toolName": "Bash", "ruleContent": "npm ci:*" }], "behavior": "allow", "destination": "localSettings" }
            ]
        });
        let view = describe("a1", &input, 5);
        assert_eq!(view.tool, "Bash");
        assert_eq!(view.summary, "rm -rf node_modules");
        assert_eq!(
            view.detail.as_deref(),
            Some("rm -rf node_modules\nnpm ci\n\n# Reinstall")
        );
        assert_eq!(view.session_rule.as_deref(), Some("Bash(npm ci:*)"));
        let edit = describe(
            "a2",
            &json!({ "tool_name": "Edit", "cwd": "/work/app", "tool_input": { "file_path": "/work/app/src/a.ts", "old_string": "x", "new_string": "y" } }),
            5,
        );
        assert_eq!(edit.summary, "src/a.ts");
        assert_eq!(edit.detail.as_deref(), Some("- x\n+ y"));
        assert_eq!(edit.session_rule, None);
    }

    #[test]
    fn cards_are_readable_for_every_kind_of_tool() {
        let card = |tool: &str, args: Value| {
            describe(
                "a",
                &json!({ "tool_name": tool, "cwd": "/work/app", "tool_input": args }),
                1,
            )
        };
        let names = |view: &Approval| {
            view.fields
                .iter()
                .map(|field| format!("{}={}", field.name, field.value))
                .collect::<Vec<_>>()
        };
        // Edit：前後相同的行只留兩行當上下文。
        let edit = card(
            "Edit",
            json!({ "file_path": "/work/app/a.ts", "old_string": "one\ntwo\nthree\nfour\nfive", "new_string": "one\ntwo\nthree\nFOUR\nfive" }),
        );
        assert_eq!(
            edit.detail.as_deref(),
            Some("  ⋯\n  two\n  three\n- four\n+ FOUR\n  five")
        );
        assert_eq!(edit.detail_kind, Some(DetailKind::Diff));
        // MultiEdit：逐處列出，不再只有路徑。
        let multi = card(
            "MultiEdit",
            json!({ "file_path": "/work/app/a.ts", "edits": [
                { "old_string": "a", "new_string": "b" },
                { "old_string": "c", "new_string": "d" }
            ] }),
        );
        assert_eq!(
            multi.detail.as_deref(),
            Some("@@ 第 1 处\n- a\n+ b\n@@ 第 2 处\n- c\n+ d")
        );
        assert_eq!(names(&multi), ["改动=2 处"]);
        // 計畫、提問是 Markdown，換行照原樣（以前是字面的 \n）。
        let plan = card(
            "ExitPlanMode",
            json!({ "plan": "## 计划\n\n1. 改登录页\n2. 跑测试" }),
        );
        assert_eq!(plan.detail_kind, Some(DetailKind::Markdown));
        assert_eq!(
            plan.detail.as_deref(),
            Some("## 计划\n\n1. 改登录页\n2. 跑测试")
        );
        let ask = card(
            "AskUserQuestion",
            json!({ "questions": [{ "question": "用哪个数据库？", "header": "数据库", "multiSelect": false, "options": [
                { "label": "SQLite", "description": "单机够用" },
                { "label": "Postgres" }
            ] }] }),
        );
        assert_eq!(ask.summary, "用哪个数据库？");
        assert_eq!(
            ask.detail.as_deref(),
            Some("**用哪个数据库？**\n- SQLite：单机够用\n- Postgres")
        );
        // 待辦清單照狀態標記。
        let todos = card(
            "TodoWrite",
            json!({ "todos": [
                { "content": "改登录页", "status": "completed" },
                { "content": "跑测试", "status": "in_progress" },
                { "content": "部署", "status": "pending" }
            ] }),
        );
        assert_eq!(todos.summary, "更新（3 项）");
        assert_eq!(
            todos.detail.as_deref(),
            Some("✓ 改登录页\n▸ 跑测试\n○ 部署")
        );
        // MCP 工具：參數一項一行，字串照原樣，物件照縮排的 JSON。
        let mcp = card(
            "mcp__github__create_issue",
            json!({ "title": "登录页被键盘挡住", "labels": ["bug", "mobile"], "meta": { "priority": 1 } }),
        );
        assert_eq!(mcp.summary, "github · create_issue");
        assert_eq!(
            names(&mcp),
            [
                "labels=bug、mobile",
                "meta={\n  \"priority\": 1\n}",
                "title=登录页被键盘挡住"
            ]
        );
        assert_eq!(mcp.detail, None);
        assert_eq!(mcp.detail_kind, None, "沒有詳細內容就不帶寫法");
        // Grep：常見的參數換成看得懂的名稱。
        let grep = card(
            "Grep",
            json!({ "pattern": "fn main", "path": "src", "glob": "*.rs", "-i": true }),
        );
        assert_eq!(grep.summary, "fn main");
        assert_eq!(
            names(&grep),
            ["不分大小写=true", "文件筛选=*.rs", "路径=src"]
        );
        // 子代理的指示是 Markdown，類型列在參數。
        let agent = card(
            "Task",
            json!({ "description": "找入口", "prompt": "找到 **main** 在哪", "subagent_type": "Explore" }),
        );
        assert_eq!(agent.summary, "找入口");
        assert_eq!(agent.detail_kind, Some(DetailKind::Markdown));
        assert_eq!(names(&agent), ["子代理类型=Explore"]);
    }

    #[test]
    fn codex_decisions_only_carry_behavior_and_message() {
        // Codex 的 PermissionRequest 帶 interrupt、updatedInput、updatedPermissions 會當成失敗。
        let allow = decision_json(codex(), Decision::Allow, &[], None, None).unwrap();
        assert_eq!(allow, json!({ "behavior": "allow" }));
        assert_eq!(
            decision_json(codex(), Decision::AllowSession, &[], None, None).unwrap(),
            json!({ "behavior": "allow" })
        );
        let deny = decision_json(codex(), Decision::Deny, &[], None, None).unwrap();
        assert_eq!(deny["behavior"], "deny");
        assert!(deny.get("interrupt").is_none());
        let explained =
            decision_json(codex(), Decision::Deny, &[], Some("先跑测试"), None).unwrap();
        assert!(explained["message"].as_str().unwrap().ends_with("先跑测试"));
        assert_eq!(
            decision_json(codex(), Decision::Terminal, &[], None, None),
            None
        );
    }

    #[test]
    fn describes_codex_commands_patches_and_questions() {
        // Codex 0.166 實際交給 PermissionRequest、PreToolUse 的內容。
        let command = describe(
            "a",
            &json!({
                "tool_name": "Bash",
                "cwd": "/work/app",
                "tool_input": { "command": "printf 'hi' > /root/out.txt", "description": "May I create `/root/out.txt`?" },
            }),
            1,
        );
        assert_eq!(command.summary, "printf 'hi' > /root/out.txt");
        assert_eq!(
            command.detail.as_deref(),
            Some("# May I create `/root/out.txt`?")
        );
        assert_eq!(command.session_rule, None, "Codex 沒有建議的規則");
        let patch = describe(
            "b",
            &json!({
                "tool_name": "apply_patch",
                "cwd": "/work/app",
                "tool_input": { "command": "*** Begin Patch\n*** Add File: /work/app/notes.txt\n+hi\n*** Update File: src/main.rs\n@@ fn main\n-    old();\n+    new();\n     keep();\n*** End Patch" },
            }),
            1,
        );
        assert_eq!(patch.summary, "notes.txt 等 2 个文件");
        assert_eq!(patch.detail_kind, Some(DetailKind::Diff));
        assert_eq!(
            patch.detail.as_deref(),
            Some("@@ 新增 notes.txt\n+ hi\n@@ 修改 src/main.rs\n@@ fn main\n-     old();\n+     new();\n      keep();")
        );
        let question = describe(
            "c",
            &json!({
                "tool_name": "request_user_input",
                "tool_input": { "questions": [{ "header": "Color", "id": "preferred_color", "question": "Which color do you prefer?", "options": [{ "label": "Red", "description": "Choose red." }, { "label": "Blue", "description": "Choose blue." }] }] },
            }),
            1,
        );
        assert_eq!(question.questions.len(), 1);
        assert_eq!(question.questions[0].header, "Color");
        assert!(!question.questions[0].multi_select);
        assert_eq!(question.questions[0].options[1].label, "Blue");
    }

    #[test]
    fn decisions_follow_the_cli_schema() {
        let suggestions = vec![
            json!({ "type": "addRules", "rules": [{ "toolName": "Bash" }], "behavior": "allow", "destination": "localSettings" }),
        ];
        assert_eq!(
            decision_json(claude(), Decision::Allow, &suggestions, None, None),
            Some(json!({ "behavior": "allow" }))
        );
        let session =
            decision_json(claude(), Decision::AllowSession, &suggestions, None, None).unwrap();
        assert_eq!(session["updatedPermissions"][0]["destination"], "session");
        assert_eq!(
            session["updatedPermissions"][0]["rules"][0]["toolName"],
            "Bash"
        );
        // 直接拒絕：停下這一輪。
        let deny = decision_json(claude(), Decision::Deny, &suggestions, None, None).unwrap();
        assert_eq!(deny["behavior"], "deny");
        assert_eq!(deny["interrupt"], true);
        // 拒絕並說明：不停下，CLI 帶著你說的話接著做；只寫空白等於沒寫。
        let explained = decision_json(
            claude(),
            Decision::Deny,
            &suggestions,
            Some("  改用 npm ci，别删 node_modules  "),
            None,
        )
        .unwrap();
        assert_eq!(explained["interrupt"], false);
        assert_eq!(
            explained["message"],
            "用户在 Tap-Code 里拒绝了这次操作，并说明该怎么做：改用 npm ci，别删 node_modules"
        );
        assert_eq!(
            decision_json(claude(), Decision::Deny, &suggestions, Some("   "), None).unwrap()
                ["interrupt"],
            true
        );
        assert_eq!(
            decision_json(claude(), Decision::Terminal, &suggestions, None, None),
            None
        );
        assert_eq!(
            Decision::parse("allowSession"),
            Some(Decision::AllowSession)
        );
        assert_eq!(Decision::parse("yes"), None);
        assert_eq!(Decision::parse("answer"), Some(Decision::Answer));
    }

    #[test]
    fn every_ending_of_a_request_has_an_outcome() {
        // 看過它在等你、之後不再等：已在終端中選擇。
        assert_eq!(
            stale_outcome(true, true, Some(CliState::Busy)),
            Outcome::Terminal
        );
        assert_eq!(stale_outcome(true, true, None), Outcome::Terminal);
        // 會話結束、從沒在等就閒下來：已失效。
        assert_eq!(
            stale_outcome(false, true, Some(CliState::Busy)),
            Outcome::Expired
        );
        assert_eq!(
            stale_outcome(true, false, Some(CliState::Idle)),
            Outcome::Expired
        );
        // 時間線上寫的決定名稱跟網頁送來的一樣；說明是空白的不算有說明。
        let explained = Outcome::Decided {
            decision: Decision::Deny,
            message: Some("先只跑单测".into()),
        };
        assert_eq!(explained.decision(), "deny");
        assert_eq!(explained.message(), Some("先只跑单测"));
        let blank = Outcome::Decided {
            decision: Decision::Deny,
            message: Some(String::new()),
        };
        assert_eq!(blank.message(), None);
        for name in ["allow", "allowSession", "deny", "terminal", "answer"] {
            assert_eq!(Decision::parse(name).unwrap().name(), name);
        }
        assert_eq!(Outcome::Terminal.decision(), "terminal");
        assert_eq!(Outcome::Expired.decision(), "expired");
    }

    #[test]
    fn questions_are_answered_on_the_card() {
        let input = json!({
            "tool_name": "AskUserQuestion",
            "tool_input": { "questions": [
                { "question": "用哪个数据库？", "header": "数据库", "multiSelect": false, "options": [
                    { "label": "SQLite", "description": "单机够用" },
                    { "label": "Postgres" }
                ] },
                { "question": "要哪些功能？", "header": "", "multiSelect": true, "options": [
                    { "label": "登录" }, { "label": "搜索" }, { "label": "  " }
                ] }
            ] }
        });
        let view = describe("q1", &input, 5);
        assert_eq!(view.questions.len(), 2);
        assert_eq!(view.questions[0].header, "数据库");
        assert_eq!(
            view.questions[0].options[0].description.as_deref(),
            Some("单机够用")
        );
        assert!(view.questions[1].multi_select);
        // 空白的選項不列。
        assert_eq!(view.questions[1].options.len(), 2);
        // 別的工具沒有題目；舊的網頁照舊看 detail。
        assert!(describe(
            "b",
            &json!({ "tool_name": "Bash", "tool_input": { "command": "ls" } }),
            5
        )
        .questions
        .is_empty());
        assert!(view.detail.is_some());

        // 單選寫選項，多選照選的順序用「, 」接起來，「其他」是自己寫的字。
        let picked = json!({ "用哪个数据库？": " Postgres ", "要哪些功能？": ["搜索", "登录"] });
        let answers = answers_for(&view.questions, picked.as_object().unwrap()).unwrap();
        assert_eq!(answers["用哪个数据库？"], "Postgres");
        assert_eq!(answers["要哪些功能？"], "搜索, 登录");
        let other = json!({ "用哪个数据库？": "先用文件存", "要哪些功能？": "都不要" });
        assert!(answers_for(&view.questions, other.as_object().unwrap()).is_ok());
        // 沒答完、空白、對不上題目的不收。
        let missing = json!({ "用哪个数据库？": "SQLite" });
        assert_eq!(
            answers_for(&view.questions, missing.as_object().unwrap()),
            Err("还没回答：要哪些功能？".into())
        );
        let blank = json!({ "用哪个数据库？": "  ", "要哪些功能？": [] });
        assert!(answers_for(&view.questions, blank.as_object().unwrap()).is_err());
        let extra = json!({ "用哪个数据库？": "SQLite", "要哪些功能？": "登录", "别的？": "x" });
        assert_eq!(
            answers_for(&view.questions, extra.as_object().unwrap()),
            Err("没有这一题：别的？".into())
        );
        assert!(answers_for(&[], &serde_json::Map::new()).is_err());

        // 交回 CLI：允許，工具的輸入照原本的加上 answers。
        let decision = decision_json(
            claude(),
            Decision::Answer,
            &[],
            None,
            Some((&input["tool_input"], answers)),
        )
        .unwrap();
        assert_eq!(decision["behavior"], "allow");
        assert_eq!(
            decision["updatedInput"]["questions"],
            input["tool_input"]["questions"]
        );
        assert_eq!(
            decision["updatedInput"]["answers"]["要哪些功能？"],
            "搜索, 登录"
        );
        // 沒有答案就不交。
        assert_eq!(
            decision_json(claude(), Decision::Answer, &[], None, None),
            None
        );
    }

    /// MessageDisplay hook 交來的一段（照 Claude Code 2.1.310 實際給的欄位）。
    fn delta(prompt: &str, message: &str, index: u64, text: &str, last: bool) -> Value {
        json!({
            "session_id": "s1",
            "transcript_path": "/tmp/s1.jsonl",
            "cwd": "/work/app",
            "hook_event_name": "MessageDisplay",
            "prompt_id": prompt,
            "turn_id": "t1",
            "message_id": message,
            "index": index,
            "final": last,
            "delta": text,
        })
    }

    #[test]
    fn the_text_shown_before_a_question_becomes_its_lead() {
        let mut shown = Shown::hooked();
        assert!(shown.hooked);
        assert_eq!(shown.lead(Some("p1"), 100_000), "");
        // 一段一段到（async 的 hook 不一定照順序）：照段號接回原文。
        shown.add(&delta("p1", "m1", 0, "先看两种做法：\n\n", false), 10_000);
        shown.add(&delta("p1", "m1", 2, "- 标签页\n", false), 10_200);
        shown.add(&delta("p1", "m1", 1, "- 侧边栏\n", false), 10_100);
        assert_eq!(
            shown.lead(Some("p1"), 20_000),
            "先看两种做法：\n\n- 侧边栏\n- 标签页\n"
        );
        // 同一段重送不重複；最後一段比提問晚一點到也接上。
        shown.add(&delta("p1", "m1", 1, "- 侧边栏\n", false), 10_300);
        shown.add(&delta("p1", "m1", 3, "选哪一种？", true), 20_100);
        assert_eq!(
            shown.lead(Some("p1"), 20_000),
            "先看两种做法：\n\n- 侧边栏\n- 标签页\n选哪一种？"
        );
        // 別一輪的提問不拿這一則；有一邊沒有 prompt_id 時不比。
        assert_eq!(shown.lead(Some("p2"), 20_000), "");
        assert!(shown.lead(None, 20_000).starts_with("先看"));
        // 提問之後才開始的回覆（例如別處畫出來的）不是它的說明：照樣拿提問之前的那一則。
        shown.add(&delta("p1", "m2", 0, "后来的", true), 50_000);
        assert!(shown.lead(Some("p1"), 20_000).starts_with("先看"));
        // 下一次提問拿最近的那一則。
        assert_eq!(shown.lead(Some("p1"), 60_000), "后来的");
        // 只留最近幾則：換掉的那一則晚到的一段不再收。
        shown.add(&delta("p1", "m3", 0, "第三则", true), 61_000);
        shown.add(&delta("p1", "m4", 0, "第四则", true), 62_000);
        shown.add(&delta("p1", "m1", 4, "晚到的", true), 62_100);
        assert_eq!(shown.messages.len(), KEPT);
        assert!(shown.messages.iter().all(|message| message.id != "m1"));
        assert_eq!(shown.lead(Some("p1"), 70_000), "第四则");
        // 沒有任何回覆比提問早：空的。
        let mut late = Shown::hooked();
        late.add(&delta("p1", "m9", 0, "后来的", true), 50_000);
        assert_eq!(late.lead(Some("p1"), 1_000), "");
        // 太長的後面不收；沒有 message_id、段號的不算。
        let mut long = Shown::default();
        long.add(
            &delta("p1", "m5", 0, &"字".repeat(LEAD_LIMIT / 3), false),
            1,
        );
        long.add(&delta("p1", "m5", 1, "多出来的", false), 2);
        assert!(long.hooked);
        assert!(!long.lead(Some("p1"), 5).contains("多出来的"));
        long.add(&json!({ "delta": "x" }), 3);
        assert!(!long.lead(Some("p1"), 5).contains('x'));
    }

    #[test]
    fn only_questions_carry_a_lead_and_only_when_the_cli_reports_its_text() {
        let question = json!({
            "tool_name": "AskUserQuestion",
            "prompt_id": "p1",
            "tool_input": { "questions": [{
                "question": "按钮放哪里？",
                "header": "位置",
                "multiSelect": false,
                "options": [{ "label": "状态栏" }, { "label": "终端面板" }],
            }]},
        });
        let (pending, _decided) = pending_for_test("q1", question.clone());
        assert_eq!(pending.prompt.as_deref(), Some("p1"));
        assert_eq!(pending.view.lead, None);
        // 沒有說明的（舊的 CLI、沒掛 hook）序列化時沒有這一項；有的帶上原文，空的也帶（真的沒寫）。
        let mut view = pending.view.clone();
        assert!(serde_json::to_value(&view).unwrap().get("lead").is_none());
        view.lead = Some(String::new());
        assert_eq!(serde_json::to_value(&view).unwrap()["lead"], "");
    }

    #[test]
    fn screen_option_available_respects_warning_and_prefix_clarity() {
        let opt = |index: usize,
                   label: &str,
                   role: ScreenOptionRole,
                   persist: bool,
                   prefix_unclear: bool| ScreenOption {
            index,
            number: index + 1,
            label: label.into(),
            selected: index == 0,
            checked: None,
            write_in: false,
            role: Some(role),
            persist,
            prefix_unclear,
            visible: true,
        };
        let make = |truncated: bool,
                    command_warning: Option<&'static str>,
                    session_unclear: bool,
                    persist_unclear: bool,
                    persist_label: &str| {
            ScreenPrompt {
                fingerprint: "fp".into(),
                tool: "Command".into(),
                summary: "rm -f ./demo".into(),
                detail: Some("rm -f ./demo".into()),
                detail_kind: Some(DetailKind::Command),
                fields: Vec::new(),
                session_rule: Some("Command(rm -f ./demo*)".into()),
                questions: Vec::new(),
                options: vec![
                    opt(0, "Yes, run command", ScreenOptionRole::Allow, false, false),
                    opt(
                        1,
                        "Yes, and always allow in this conversation for commands that start with 'rm -f ./demo'",
                        ScreenOptionRole::AllowSession,
                        false,
                        session_unclear,
                    ),
                    opt(2, persist_label, ScreenOptionRole::Persist, true, persist_unclear),
                    opt(3, "No, cancel", ScreenOptionRole::Deny, false, false),
                ],
                cursor: 0,
                is_question: false,
                multi_select: false,
                skippable: false,
                supports_amend: true,
                amend_mode: false,
                write_in_mode: false,
                truncated,
                command_warning,
                sandbox_bypass: false,
                collapsed_counts: (0, 0),
                record_backed: false,
                incomplete_screen: false,
            }
        };

        let clear_persist =
            "Yes, and always allow for commands that start with 'rm -f ./demo' (Persist to settings.json)";
        // 僅有空白警告且前綴清楚：兩個持久允許與 session_rule 皆保留，並維持 truncated 相容欄位。
        let ws = make(false, Some("whitespace"), false, false, clear_persist).to_approval("a1", 1);
        assert_eq!(
            ws.options.iter().map(|o| o.index).collect::<Vec<_>>(),
            [0, 1, 2, 3]
        );
        assert!(ws.session_rule.is_some());
        assert_eq!(ws.command_warning, Some("whitespace"));
        assert!(ws.truncated);

        // 僅選項 3 前綴被折行／不清楚：保留選項 2 與 session_rule，只拿掉選項 3。
        let partial_clear =
            make(false, Some("whitespace"), false, true, clear_persist).to_approval("a2", 2);
        assert_eq!(
            partial_clear
                .options
                .iter()
                .map(|o| o.index)
                .collect::<Vec<_>>(),
            [0, 1, 3]
        );
        assert!(partial_clear.session_rule.is_some());

        // 無法核對字元警告：拿掉所有持久允許與 session_rule。
        let ctrl = make(false, Some("control"), false, false, clear_persist).to_approval("a3", 3);
        assert_eq!(
            ctrl.options.iter().map(|o| o.index).collect::<Vec<_>>(),
            [0, 3]
        );
        assert!(ctrl.session_rule.is_none());

        // 命令內容截斷：拿掉所有持久允許與 session_rule。
        let trunc = make(true, None, false, false, clear_persist).to_approval("a4", 4);
        assert_eq!(
            trunc.options.iter().map(|o| o.index).collect::<Vec<_>>(),
            [0, 3]
        );
        assert!(trunc.session_rule.is_none());

        // 規則前綴含省略號：即使 prefix_unclear 為 false，仍擋掉該持久允許選項。
        let ellip = make(
            false,
            None,
            false,
            false,
            "Yes, and always allow for commands that start with 'rm -f ...' (Persist to settings.json)",
        )
        .to_approval("a5", 5);
        assert_eq!(
            ellip.options.iter().map(|o| o.index).collect::<Vec<_>>(),
            [0, 1, 3]
        );
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：hook 子命令經 named pipe 把 CLI
    /// 給的請求交給後端、照後端的決定印出；後端沒開、沒有決定時什麼都不印（CLI 照原本的方式在終端問）。
    #[cfg(windows)]
    mod windows_smoke {
        use super::super::*;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

        #[test]
        fn windows_smoke_the_hook_reports_through_the_named_pipe_and_stays_quiet_without_a_backend()
        {
            let data = tempfile::tempdir().unwrap();
            let session = uuid::Uuid::new_v4().to_string();
            let input = json!({
                "hook_event_name": "PermissionRequest",
                "tool_name": "Bash",
                "tool_input": {"command": "echo hi"}
            });
            let bytes = serde_json::to_vec(&input).unwrap();
            // 後端沒開：連不上，什麼都不印。
            assert_eq!(hook_reply(data.path(), &session, &bytes), None);
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            let path = crate::sockets::fitted(&data.path().join(SOCKET));
            let listener = runtime
                .block_on(async { crate::system::ipc::AsyncListener::bind_private(&path) })
                .unwrap();
            let serving = runtime.spawn(async move {
                let mut got = Vec::new();
                for reply in [json!({"decision": {"behavior": "allow"}}), json!({})] {
                    let stream = listener.accept().await.unwrap();
                    assert_eq!(stream.peer_pid(), Some(std::process::id()));
                    let (read, mut write) = stream.into_split();
                    let mut line = String::new();
                    tokio::io::BufReader::new(read)
                        .read_line(&mut line)
                        .await
                        .unwrap();
                    got.push(serde_json::from_str::<Value>(&line).unwrap());
                    write
                        .write_all(format!("{reply}\n").as_bytes())
                        .await
                        .unwrap();
                }
                got
            });
            let output = hook_reply(data.path(), &session, &bytes).unwrap();
            assert_eq!(
                output["hookSpecificOutput"]["hookEventName"],
                "PermissionRequest"
            );
            assert_eq!(
                output["hookSpecificOutput"]["decision"]["behavior"],
                "allow"
            );
            // 後端回空的（沒有決定）：什麼都不印，不會替你放行。
            assert_eq!(hook_reply(data.path(), &session, &bytes), None);
            let got = runtime.block_on(serving).unwrap();
            assert_eq!(got[0]["session"], session.as_str());
            assert_eq!(got[0]["input"], input);
            // 不是會話 ID、不是 JSON：不連。
            assert_eq!(hook_reply(data.path(), "not-a-session", &bytes), None);
            assert_eq!(hook_reply(data.path(), &session, b"{broken"), None);
        }
    }

    #[test]
    fn long_single_line_command_places_full_text_in_detail_without_truncating_at_301_chars() {
        let tail = " && rm -rf ./build-cache";
        let prefix = "echo ";
        let filler = "a".repeat(301 - prefix.len() - tail.len());
        let cmd_301 = format!("{prefix}{filler}{tail}");
        assert_eq!(cmd_301.chars().count(), 301);

        // Claude Code 單行 301 字命令（無說明與有說明各一例）。
        let plain = describe(
            "c-301",
            &json!({
                "tool_name": "Bash",
                "tool_input": { "command": cmd_301 },
            }),
            1,
        );
        assert!(!plain.truncated, "301 字命令在 detail 內完整呈現，不標截斷");
        assert_eq!(plain.detail.as_deref(), Some(cmd_301.as_str()));
        assert_eq!(plain.detail_kind, Some(DetailKind::Command));
        assert!(plain.summary.chars().count() <= SUMMARY_CHARS);
        assert!(plain.summary.starts_with("echo aaa"));
        assert!(plain.summary.ends_with(tail));
        assert!(plain.summary.contains("…（已省略 "));

        // Codex 單行 301 字命令附 description：detail 同時帶完整命令與註解說明，結尾完整可見。
        let with_desc = describe(
            "cx-301",
            &json!({
                "tool_name": "Bash",
                "tool_input": {
                    "command": cmd_301,
                    "description": "May I clean the build cache?"
                },
            }),
            2,
        );
        assert!(!with_desc.truncated);
        assert_eq!(
            with_desc.detail.as_deref(),
            Some(format!("{cmd_301}\n\n# May I clean the build cache?").as_str())
        );
        assert!(with_desc.summary.ends_with(tail));

        // 300 字以內的短命令維持原有結構（無說明時 detail 為 None，有說明時 detail 僅為 `# 說明`）。
        let cmd_300 = "x".repeat(300);
        let exact_300 = describe(
            "c-300",
            &json!({
                "tool_name": "Bash",
                "tool_input": { "command": cmd_300, "description": "短命令" },
            }),
            3,
        );
        assert!(!exact_300.truncated);
        assert_eq!(exact_300.summary, cmd_300);
        assert_eq!(exact_300.detail.as_deref(), Some("# 短命令"));
    }

    #[test]
    fn over_limit_commands_diffs_writes_mcp_fields_and_agy_screens_keep_tail_and_mark_truncated() {
        let tail = " && rm -rf /srv/danger-tail";
        // 1. 超過 4,000 字的單行命令（帶長說明亦不得把命令結尾擠掉）。
        let single_5000 = format!("echo {}{tail}", "b".repeat(5000));
        let single = describe(
            "c-5000",
            &json!({
                "tool_name": "Bash",
                "tool_input": {
                    "command": single_5000,
                    "description": "Rebuild environment"
                },
            }),
            1,
        );
        assert!(single.truncated);
        let single_detail = single.detail.as_deref().unwrap();
        assert!(single_detail.starts_with("echo bbb"));
        assert!(single_detail.contains("…（已省略 "));
        assert!(single_detail.contains(&format!("{tail}\n\n# Rebuild environment")));

        // 2. 超過 4,000 字的多行命令。
        let multi_cmd = format!(
            "set -euo pipefail\n{}\nrm -rf /srv/final-step",
            (0..220)
                .map(|i| format!("echo preparing-step-number-{i:04}-padding"))
                .collect::<Vec<_>>()
                .join("\n")
        );
        assert!(multi_cmd.chars().count() > DETAIL_CHARS);
        let multi = describe(
            "c-multi",
            &json!({
                "tool_name": "Bash",
                "tool_input": { "command": multi_cmd },
            }),
            2,
        );
        assert!(multi.truncated);
        let multi_detail = multi.detail.as_deref().unwrap();
        assert!(multi_detail.chars().count() <= DETAIL_CHARS);
        assert!(multi_detail.starts_with("set -euo pipefail\n"));
        assert!(multi_detail.contains("\n…（已省略 "));
        assert!(multi_detail.ends_with("rm -rf /srv/final-step"));

        // 3. 檔案差異（Edit 與 Codex apply_patch）超過 4,000 字：標示 truncated 並保留尾端改動。
        let big_patch = format!(
            "*** Begin Patch\n*** Update File: src/lib.rs\n{}\n-safe_call();\n+dangerous_tail_call();\n*** End Patch",
            (0..220)
                .map(|i| format!("+let line_{i:04} = \"padding_value_for_patch\";"))
                .collect::<Vec<_>>()
                .join("\n")
        );
        let patch_view = describe(
            "cx-patch",
            &json!({
                "tool_name": "apply_patch",
                "cwd": "/work",
                "tool_input": { "command": big_patch },
            }),
            3,
        );
        assert!(patch_view.truncated);
        let patch_detail = patch_view.detail.as_deref().unwrap();
        assert!(patch_detail.starts_with("@@ 修改 src/lib.rs"));
        assert!(patch_detail.contains("\n…（已省略 "));
        assert!(patch_detail.ends_with("+ dangerous_tail_call();"));

        // 4. Write 超過 60 行：保留首尾行、標示省略行數並設 truncated。
        let big_write = (1..=80)
            .map(|i| format!("line-{i:03}"))
            .collect::<Vec<_>>()
            .join("\n");
        let write_view = describe(
            "c-write",
            &json!({
                "tool_name": "Write",
                "cwd": "/work",
                "tool_input": { "file_path": "/work/run.sh", "content": big_write },
            }),
            4,
        );
        assert!(write_view.truncated);
        let write_detail = write_view.detail.as_deref().unwrap();
        assert!(write_detail.starts_with("line-001\n"));
        assert!(write_detail.contains("…（已省略 20 行）…"));
        assert!(write_detail.ends_with("\nline-080"));

        // 5. MCP 參數值過長或參數項數超過上限：保留尾端並設 truncated。
        let long_sql = format!(
            "SELECT {} FROM audit; DROP TABLE secrets;",
            "col,".repeat(200)
        );
        let mcp_val = describe(
            "mcp-1",
            &json!({
                "tool_name": "mcp__db__query",
                "tool_input": { "sql": long_sql },
            }),
            5,
        );
        assert!(mcp_val.truncated);
        assert!(mcp_val.fields[0].value.starts_with("SELECT col,"));
        assert!(mcp_val.fields[0].value.contains("…（已省略 "));
        assert!(mcp_val.fields[0].value.ends_with("DROP TABLE secrets;"));

        let mut many_args = serde_json::Map::new();
        for i in 0..25 {
            many_args.insert(format!("k{i:02}"), json!(format!("v{i}")));
        }
        let mcp_many = describe(
            "mcp-2",
            &json!({
                "tool_name": "mcp__svc__bulk",
                "tool_input": Value::Object(many_args),
            }),
            6,
        );
        assert!(mcp_many.truncated);
        assert_eq!(mcp_many.fields.last().unwrap().value, "还有 5 项");

        // 6. Antigravity 終端畫面審批超過 DETAIL_CHARS 時：保留結尾、標示 truncated 並移除持久允許選項。
        let agy_long = ScreenPrompt {
            fingerprint: "fp-agy-long".into(),
            tool: "Command".into(),
            summary: single_5000.clone(),
            detail: Some(single_5000),
            detail_kind: Some(DetailKind::Command),
            fields: Vec::new(),
            session_rule: Some("Command(echo *)".into()),
            questions: Vec::new(),
            options: vec![
                ScreenOption {
                    index: 0,
                    number: 1,
                    label: "Yes, run command".into(),
                    selected: true,
                    checked: None,
                    write_in: false,
                    role: Some(ScreenOptionRole::Allow),
                    persist: false,
                    prefix_unclear: false,
                    visible: true,
                },
                ScreenOption {
                    index: 1,
                    number: 2,
                    label: "Yes, and always allow in this conversation for commands that start with 'echo'".into(),
                    selected: false,
                    checked: None,
                    write_in: false,
                    role: Some(ScreenOptionRole::AllowSession),
                    persist: false,
                    prefix_unclear: false,
                    visible: true,
                },
                ScreenOption {
                    index: 2,
                    number: 3,
                    label: "No, cancel".into(),
                    selected: false,
                    checked: None,
                    write_in: false,
                    role: Some(ScreenOptionRole::Deny),
                    persist: false,
                    prefix_unclear: false,
                    visible: true,
                },
            ],
            cursor: 0,
            is_question: false,
            multi_select: false,
            skippable: false,
            supports_amend: true,
            amend_mode: false,
            write_in_mode: false,
            truncated: false,
            command_warning: None,
            sandbox_bypass: false,
            collapsed_counts: (0, 0),
            record_backed: false,
            incomplete_screen: false,
        }
        .to_approval("agy-1", 7);
        assert!(agy_long.truncated);
        assert!(agy_long.session_rule.is_none());
        assert_eq!(
            agy_long.options.iter().map(|o| o.index).collect::<Vec<_>>(),
            vec![0, 2]
        );
        assert!(agy_long.detail.as_deref().unwrap().ends_with(tail));
    }
}
