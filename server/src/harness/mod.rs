//! CLI 的紀錄外掛：每一種 CLI 自己寫的紀錄（Claude Code 的逐字稿與程序登記、Codex 的 rollout…）怎麼找、
//! 怎麼讀，各是一個外掛，這個資料夾底下一個 CLI 一個資料夾，照同一個介面 [`Harness`] 接上 Tap-Code。
//! 核心只認得這個介面：對話視圖、忙閒、子代理、用量與花費、主題、搜尋、歷史、回退、背景命令都照它問，
//! 不分是哪一種 CLI。
//!
//! - CLI 改了紀錄的格式：只改它自己的資料夾（`claude/`、`codex/`），其他地方不用動。
//! - 接一種新的 CLI：新增子模組實作 `Harness`，在 [`Harnesses::new`] 登記一行。
//!   沒實作的部分就沒有那個功能（例如沒寫 `subagents`，子代理那一頁就是空的），不會壞掉。
//!
//! 啟動與設定（啟動、恢復的參數，配置，Tap-Code 的 hook，設定檔，自訂命令，模型清單，登入狀態，測試配置）
//! 在另一個介面 [`cli::Cli`]，同一個資料夾裡的 `cli.rs` 實作，在 [`cli::CLIS`] 登記。

pub mod agy;
pub mod claude;
pub mod cli;
pub mod codex;
pub mod compact;
pub mod ui_cards;

use crate::{
    follow::Targets,
    images::Image,
    queue::CliState,
    rewinds::Lines,
    subagents::Subagent,
    transcript::{self, Background, Limit, Limits, LineParser, Page, Paused, Status, Window},
    usage,
};
use std::{
    collections::HashMap,
    io,
    path::{Path, PathBuf},
};

/// CLI 與模型服務斷線重連中的進度（隨會話快照 `cli.reconnecting` 送出，收到後續正常事件或回合結束後清除）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CliReconnecting {
    /// 目前第幾次重試（從 1 起算）；若上游訊息未帶次數則省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attempt: Option<u32>,
    /// 總重試次數（例如 5）；若上游訊息未帶總數則省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_attempts: Option<u32>,
}

/// CLI 狀態以外的細節，隨會話快照送出：停下來等的子代理、Workflow 還有幾個，或模型閒著、
/// 只剩背景命令在跑（Claude Code 的 `shell`，例如開著的開發伺服器），或停在啟動時的選擇畫面，
/// 或與模型服務斷線重連中的進度。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CliDetail {
    /// 輸入暫時受阻但沒有可操作選項時，鎖屏通知使用外掛提供的說明。
    pub wait_notice: Option<&'static str>,
    pub agents: u64,
    pub workflows: u64,
    pub shells: bool,
    /// 啟動時在等你選什麼（信任這個資料夾⋯，見 startup.rs）；這時狀態是 `Waiting`。
    pub prompt: Option<crate::startup::Prompt>,
    /// 處於等待狀態但前端可短暫延後顯示「去终端处理」的起始時間（毫秒）：例如剛收到確認等待訊號
    /// 尚未讀到畫面卡片，或啟動初期短暫登入中。後端輸入閘門仍以 `CliState::Waiting` 嚴格擋住插入。
    pub wait_grace_since: Option<u64>,
    /// CLI 與模型服務斷線重連中（例如 Codex 的 `Reconnecting... 2/5`）；恢復正常事件或回合結束後清除。
    pub reconnecting: Option<CliReconnecting>,
}

/// 執行中的程序自己記下的這一刻（程序登記、以寫入模式開著的紀錄檔）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Live {
    /// 程序現在寫的那一段對話（換了對話時跟著換，例如 /clear、/new）。
    pub conversation: Option<String>,
    /// 那段對話的紀錄檔（知道時）。
    pub path: Option<PathBuf>,
    /// CLI 自己說的狀態（`idle`、`busy`、`waiting`…，照它寫的原樣）與寫下的時間。
    pub status: Option<String>,
    pub status_at: Option<u64>,
}

/// 會話那邊幫外掛看的：程序、綁著的對話，以及外掛自己看不到的（終端畫面、上次讀過的結果）。
pub trait Probe {
    fn pid(&self) -> u32;
    /// 會話建立的時間（毫秒）：程序登記比這早很多的是上一個程序留下的。
    fn created_at(&self) -> u64;
    fn last_entered_at(&self) -> u64 {
        0
    }
    /// 本次程序的啟動時間（毫秒）；重新連接與部署後恢復會更新，用於區分啟動期短暫狀態。
    fn started_at(&self) -> u64 {
        self.created_at()
    }
    /// 追蹤「等待工具確認但尚未出現畫面審批卡」的首次開始時間（毫秒）；未處於該狀態時清除。
    fn confirm_wait_since(&mut self, pending: bool, at: u64) -> Option<u64> {
        pending.then_some(at)
    }
    /// 會話綁著的對話。
    fn bound(&self) -> Option<String>;
    /// CLI 第一次記下了自己（啟動完了，之後不再看啟動畫面）。
    fn registered(&mut self);
    /// 本會話的 statusLine 回報；預設不提供，舊外掛保持原有讀法。
    fn statusline(&self) -> Option<serde_json::Value> {
        None
    }
    /// 終端畫面停在啟動時的選擇（信任這個資料夾⋯）：CLI 還沒記下自己時才看。
    fn startup_prompt(&mut self) -> Option<crate::startup::Prompt>;
    /// CLI 在終端裡回報的最新狀態（OSC 7501 的 `state`：idle、working、done、blocked…）；沒回報過是 None。
    fn program_state(&mut self) -> Option<String>;
    /// 這段對話是不是停下來等子代理（見 [`Harness::paused`]；會話記著上次讀的結果，紀錄沒變就不再讀）。
    fn paused(&mut self, conversation: &str) -> Option<Paused>;
    /// 終端畫面上正在等待的原生審批或提問提示（無審批 hook 時由外掛解析）；預設無。
    fn screen_prompt(&mut self) -> Option<crate::approvals::ScreenPrompt> {
        None
    }
    /// 終端畫面的等待區域快照（快取命中時不重放）；供外掛在 statusLine 報等你但無結構化面板時，
    /// 核對畫面是否仍有面板提示列／選項或已回到主輸入框與工作列。預設無。
    fn screen_wait(&mut self) -> Option<crate::approvals::ScreenWait> {
        None
    }
    /// 終端畫面上顯示的斷線重連進度（不持久化 stream_error 的 CLI 由外掛從畫面狀態列解析）；預設無。
    fn screen_reconnecting(&mut self) -> Option<CliReconnecting> {
        None
    }
    /// 會話目前是否仍有尚未收場的終端畫面審批（含短暫重畫去抖期間），供外掛穩定等待狀態。
    fn has_open_screen_approval(&self) -> bool {
        false
    }
    /// 目前時間（毫秒）；提供預設實作方便單元測試以固定時鐘驗證去抖。
    fn now_ms(&self) -> u64 {
        crate::storage::now()
    }
}

/// 頁面在看一段對話時，要盯哪些檔案（見 [`Harness::watch`]）。
pub struct Watch<'a> {
    /// 執行中的程序（會話在跑時）。
    pub pid: Option<u32>,
    pub created_at: u64,
    /// 會話綁著的對話。
    pub conversation: Option<&'a str>,
    /// CLI 啟動的目錄。
    pub cwd: Option<&'a str>,
    pub running: bool,
    /// 這段對話開過的子代理（還在跑的要盯它們自己的紀錄）。
    pub agents: &'a [Subagent],
}

/// 對話裡的一張圖（見 [`Harness::image`]）。
pub struct ImageRequest<'a> {
    /// 事件的 uuid（Codex 的是那一行的位置 `@位置`）。
    pub anchor: &'a str,
    /// 工具結果裡的圖：那次工具呼叫的 ID。
    pub tool: Option<&'a str>,
    /// 第幾張。
    pub index: usize,
    /// 回覆裡以 Markdown 引用的本機圖檔。
    pub src: Option<&'a str>,
    /// 會話的專案目錄（上傳的圖、相對路徑照它找）。
    pub project: Option<&'a Path>,
}

/// 紀錄檔首：歷史清單、搜尋照這個寫。
#[derive(Clone, Default)]
pub struct Head {
    pub cwd: Option<String>,
    pub created_at: Option<u64>,
    /// 你的第一句話。
    pub prompt: Option<String>,
    /// 不是你自己開的對話（子代理、自動審查），不列進歷史。
    pub hidden: bool,
    /// 檔首已確定不會再變（找到第一句話，或已讀滿檔首的上限）；之後只要重讀檔尾。
    pub settled: bool,
}

/// 原生紀錄中最近一次壓縮摘要的讀取狀態（見 [`Harness::latest_compact_summary`]）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CompactSummaryStatus {
    Available,
    NotFound,
    Unsupported,
    Unreadable,
}

/// 原生會話紀錄中最近一次壓縮摘要與後續未涵蓋輪數（離線唯讀，不喚醒 CLI、不發送模型請求）。
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompactSummary {
    pub status: CompactSummaryStatus,
    pub text: Option<String>,
    /// 摘要事件自身的 UTC Unix 毫秒時間（不以檔案修改時間代替）。
    pub at: Option<u64>,
    /// 自該摘要之後真實使用者回合的數量（不含摘要本身、續接提示、工具結果或其他分支）。
    ///
    /// - `count_exact == true` 時為精確值（`Some(n)`）。
    /// - `count_exact == false` 時：`Some(n)`（`n >= 1`）為目前活躍分支真實輪數的下限（不混入其他分支）；
    ///   無法保證非零下限時為 `None` 或 `Some(0)`，呈現層一律顯示「后续轮数未知」（不填假 0）。
    pub uncovered_turns: Option<u64>,
    /// `uncovered_turns` 是否為精確計數。
    pub count_exact: bool,
    /// 摘要正文是否因來源已截斷或長度上限而被截短。
    pub truncated: bool,
}

impl CompactSummary {
    pub fn unsupported() -> Self {
        Self {
            status: CompactSummaryStatus::Unsupported,
            text: None,
            at: None,
            uncovered_turns: None,
            count_exact: false,
            truncated: false,
        }
    }

    pub fn not_found() -> Self {
        Self {
            status: CompactSummaryStatus::NotFound,
            text: None,
            at: None,
            uncovered_turns: None,
            count_exact: false,
            truncated: false,
        }
    }

    pub fn unreadable() -> Self {
        Self {
            status: CompactSummaryStatus::Unreadable,
            text: None,
            at: None,
            uncovered_turns: None,
            count_exact: false,
            truncated: false,
        }
    }
}

/// 紀錄裡「用完額度」的那一句（見 [`Harness::limit_hits`]）。
#[derive(Debug, Clone, PartialEq)]
pub struct LimitHit {
    /// 哪個時間窗（`five_hour`、`seven_day`…）。
    pub kind: String,
    /// 重設的時間（Unix 秒）；算不出來時沒有。
    pub resets_at: Option<u64>,
    /// 這一句寫下的時間（毫秒）。
    pub at: u64,
}

/// 外掛的版本、已核對的 CLI 版本、支援的內容與更新記錄（見 [`Harness::about`]），顯示於設定 → Agent 的
/// 「对话解析」。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct About {
    /// 外掛的版本：讀取方式改變（新的紀錄寫法、新的事件）時加一。
    pub version: u32,
    /// 最後以真實紀錄核對過的 CLI 版本（`--version` 印出的數字）：該版本寫入的紀錄可正確讀取。
    pub checked: &'static str,
    /// 支援的內容（鍵見 [`ABILITIES`]）。
    pub abilities: &'static [&'static str],
    /// 每一版的變更（新的在前），顯示於設定頁的「更新记录」。
    pub changes: &'static [(u32, &'static str)],
}

/// 外掛可支援的內容，設定頁依此順序列出並勾選外掛支援的項目：對話、思考、子代理、忙閒狀態（排隊、完成提醒）、
/// 等待子代理、後台命令、用量與費用、額度、圖片、歷史對話、對話名稱、回退（隱藏 /rewind 捨棄的分支）。
pub const ABILITIES: &[&str] = &[
    "conversation",
    "thinking",
    "subagents",
    "state",
    "paused",
    "backgrounds",
    "usage",
    "limits",
    "images",
    "history",
    "titles",
    "rewinds",
];

impl About {
    /// 版本卡使用的資料：外掛版本、已核對的 CLI 版本（`checked`，取內建版本與設定頁核對版本中較新者）；已安裝
    /// 的 CLI（`installed`）較新時 `newer` 為真，無法讀取已安裝版本時視為不較新。
    pub fn status(&self, checked: &str, installed: Option<&str>) -> serde_json::Value {
        let newer = installed.is_some_and(|installed| {
            crate::agents::releases::compare(installed, checked) == std::cmp::Ordering::Greater
        });
        serde_json::json!({ "version": self.version, "checked": checked, "newer": newer })
    }
}

/// 體檢時紀錄種類的分類（見 [`Harness::kinds`]）：外掛讀取的、刻意略過的；兩份清單都沒有的為未識別。
#[derive(Debug, Clone, Copy, Default)]
pub struct Kinds {
    pub read: &'static [&'static str],
    pub skipped: &'static [&'static str],
}

/// 一個 CLI 的紀錄外掛。`id`、`about`、`find`、`head`、`watch`、`parser`、`rounds_line` 一定要寫，其他沒寫
/// 的就沒有那個功能（預設什麼都沒有、看不出來）。
pub trait Harness: Send + Sync {
    /// 會話記的 CLI 的 ID（`claude`、`codex`），也是用量、歷史、子代理清單上標的是哪一種。
    fn id(&self) -> &'static str;

    /// 指定擴充提問所用的會話紀錄，讓核心在檔案不變時重用結果。
    fn question_record(
        &self,
        _info: &crate::storage::SessionInfo,
        _line: Option<&serde_json::Value>,
    ) -> Option<PathBuf> {
        None
    }
    /// 此 CLI 的提問卡片是否必須與會話紀錄檔尾尚未作答的提問呼叫核對並補齊完整題目與選項。
    fn uses_question_record(&self) -> bool {
        false
    }
    /// 讀取會話紀錄檔尾最後一筆完整的步驟 JSON，供核心按檔案戳記快取。
    fn read_question_record_tail(&self, _path: &Path) -> Option<serde_json::Value> {
        None
    }
    /// 以快取的紀錄檔尾步驟核對當下終端提問畫面並補齊完整題目與選項；核對不符或紀錄尚未寫好時傳回 `false`。
    fn resolve_question_card(
        &self,
        _record: Option<&serde_json::Value>,
        _card: &mut crate::approvals::ScreenPrompt,
    ) -> bool {
        true
    }

    /// 外掛的版本與已核對的 CLI 版本：讀取方式改變時版本加一；以新版 CLI 寫入的真實紀錄核對後，更新已核對的版本。
    fn about(&self) -> About;

    // ───── 體檢與維護（設定 → Agent →「对话解析」，見 checkup.rs） ─────

    /// 一行紀錄屬於哪幾種（`assistant`、`assistant / thinking`、`system / turn_duration` 等）；能判斷寫入的 CLI
    /// 版本時寫入 `version`（版本只記在檔首時，之後的行沿用）。未實作的外掛依頂層的 `type` 分類。
    fn census(
        &self,
        line: &serde_json::Value,
        _version: &mut Option<String>,
        add: &mut dyn FnMut(String),
    ) {
        if let Some(kind) = line["type"].as_str() {
            add(kind.to_string());
        }
    }

    /// 體檢的種類清單：外掛讀取的、刻意略過的；兩份清單都沒有的為未識別（通常為 CLI 新增，可能需要修改外掛）。
    fn kinds(&self) -> Kinds {
        Kinds::default()
    }

    /// 各 CLI 交給 statusLine 的方案額度；外掛辨識自身來源，共用彙整不依 CLI ID 分支。
    fn statusline_limits(&self, _value: &serde_json::Value) -> Vec<Limit> {
        Vec::new()
    }

    /// statusLine 中比紀錄更即時的模型與上下文；來源格式由外掛辨識，核心只合併共用狀態。
    fn statusline_status(&self, _value: &serde_json::Value) -> Option<Status> {
        None
    }

    /// 原生 statusLine 能確認背景工作已結束時，由外掛清除紀錄中的殘留；核心不解讀來源格式。
    fn reconcile_backgrounds(
        &self,
        list: Vec<Background>,
        _statusline: Option<&serde_json::Value>,
        _created_at: u64,
    ) -> Vec<Background> {
        list
    }

    /// 紀錄的位置（顯示於設定頁）。
    fn roots(&self) -> Vec<PathBuf> {
        Vec::new()
    }

    /// 清除外掛自身保存的解析結果（圖片所在行、子代理統計等），之後依紀錄重新讀取（「清除解析缓存」）。
    fn forget(&self) {
        crate::transcript::clear_shared_cache();
    }

    // ───── 紀錄在哪 ─────

    /// 照對話 ID 找紀錄檔；`cwd` 是 CLI 啟動的目錄（Claude Code 依它分資料夾，先找那裡）。
    fn find(&self, conversation: &str, cwd: Option<&str>) -> Option<PathBuf>;

    /// 紀錄檔還沒建立時會出現在哪（頁面先盯著那裡，等它出現）。
    fn expected(&self, _conversation: &str, _cwd: Option<&str>) -> Option<PathBuf> {
        None
    }

    /// 所有的紀錄檔（用量、搜尋照這份掃）；子代理自己的紀錄標著 `sidechain`。
    fn files(&self) -> Vec<usage::Found> {
        Vec::new()
    }

    /// 「接着之前的对话」要列的紀錄檔與對話 ID。`project` 有值時只要那個專案的：篩得掉的先篩掉，
    /// 之後還會照檔首的工作目錄再篩一次。
    fn history_files(&self, _project: Option<&str>) -> Vec<(PathBuf, String)> {
        Vec::new()
    }

    /// 紀錄檔首：工作目錄、建立時間、你的第一句話。
    fn head(&self, path: &Path, len: u64) -> Head;

    /// 最近在這種 CLI 裡用過的工作目錄與最後用的時間（毫秒）：新增專案時建議的資料夾。
    fn recent_cwds(&self) -> Vec<(String, u64)> {
        Vec::new()
    }

    /// 紀錄檔尾寫著對話的標題（歷史清單照它寫；沒有的 CLI 寫第一句話）。
    fn titled(&self) -> bool {
        false
    }

    // ───── 執行中的程序 ─────

    /// 執行中的程序自己記下的：在寫哪一段對話、紀錄檔、它說自己在做什麼。還沒記下任何東西時是 `None`。
    fn live(&self, _pid: u32, _created_at: u64) -> Option<Live> {
        None
    }

    /// CLI 的 SessionStart hook 交來的（`input` 是 hook 的輸入）：記下這個程序（`pid`）在寫哪一份紀錄，之後 `live`
    /// 照它（Windows 讀不到別的程序開著的檔案時用）。收下了傳回 `true`。
    fn session_started(&self, _pid: u32, _input: &serde_json::Value) -> bool {
        false
    }

    /// 有些 CLI 第一則輸入前會明確回報尚無對話；與讀不到狀態不同。
    fn statusline_without_conversation(
        &self,
        _value: &serde_json::Value,
        _created_at: u64,
    ) -> bool {
        false
    }

    /// CLI 透過單一會話的 statusLine 明確回報目前對話；不能依同目錄猜測綁定。
    fn statusline_live(&self, _value: &serde_json::Value, _created_at: u64) -> Option<Live> {
        None
    }

    /// 看得出這種 CLI 在忙、空著還是在等你（`state`）：會話欄的狀態、排隊送出、做完的通知。
    fn tracks_state(&self) -> bool {
        false
    }

    /// 這一刻忙不忙（排隊的訊息要等它空下來才送）。看不出來時是 `Unknown`。
    fn state(&self, _probe: &mut dyn Probe) -> (CliState, CliDetail) {
        (CliState::Unknown, CliDetail::default())
    }

    /// 紀錄檔尾：這一輪還在跑嗎（沒有程序登記的 CLI 照這個寫忙閒；看不出來是 `None`）。
    fn turn_running(&self, _path: &Path) -> Option<bool> {
        None
    }

    /// 紀錄檔尾：這一輪停下來等子代理（或背景的工作），還沒做完。
    fn paused(&self, _path: &Path) -> Option<Paused> {
        None
    }

    /// 背景跑著的命令（照紀錄找；還在不在由核心照程序看）。
    fn backgrounds(&self, _path: &Path) -> Vec<Background> {
        Vec::new()
    }

    /// 頁面在看這段對話時要盯哪些檔案（紀錄檔、程序登記、子代理的紀錄…）；傳回找到的對話。
    fn watch(&self, watch: &Watch, targets: &mut Targets) -> Option<String>;

    /// 這段對話一句話都還沒說（新會話開了沒用，離開時可以丟掉）。預設：還沒對上紀錄就是還沒說
    /// （Codex 到第一輪開始才寫紀錄）；紀錄一開就寫的 CLI 要看紀錄裡有沒有真正的提問。
    fn blank(&self, conversation: Option<&str>, _cwd: Option<&str>) -> io::Result<bool> {
        Ok(conversation.is_none())
    }

    // ───── 對話視圖 ─────

    /// 一行紀錄 → 對話事件；`cwd` 用來把路徑寫短。
    fn parser(&self, cwd: Option<String>) -> Box<dyn LineParser>;

    /// 依視窗讀（最新、往後、往前一頁）。預設照 `parser` 用共用的讀法；有回退分支這類要特別處理的自己寫。
    fn read(
        &self,
        path: &Path,
        window: Window,
        limits: &Limits,
        cwd: Option<&str>,
    ) -> io::Result<Page> {
        transcript::read_with(path, window, limits, self.parser(cwd.map(String::from)))
    }

    /// 回退與一輪的開頭：一行一行看，記在 `lines`（見 rewinds.rs）。
    fn rounds_line(&self, lines: &mut Lines, offset: u64, raw: &[u8]);

    /// 還沒有紀錄時 CLI 會用的設定（對話視圖的選項列先顯示這些）；`args` 是啟動參數。
    fn defaults(&self, _args: &[String]) -> Option<Status> {
        None
    }

    /// 紀錄裡出現過的工作目錄（找檔案、預覽用）。
    fn cwds(&self, _path: &Path) -> Vec<PathBuf> {
        Vec::new()
    }

    /// 某一則事件那時的工作目錄；`anchor` 是事件的 uuid。
    fn cwd_at(&self, _path: &Path, _anchor: &str) -> Option<PathBuf> {
        None
    }

    /// 對話裡的一張圖（你貼的圖、工具結果裡的截圖、回覆裡引用的圖檔）。
    fn image(&self, _path: &Path, _request: &ImageRequest) -> Option<Image> {
        None
    }

    // ───── 子代理 ─────

    /// 這段對話開過的子代理（新的在前）；`live` 是 CLI 還在跑（沒在跑的不算進行中）。
    fn subagents(&self, _path: &Path, _live: bool) -> Vec<Subagent> {
        Vec::new()
    }

    /// 子代理的過程（跟主對話一樣的事件）。
    fn subagent(
        &self,
        _path: &Path,
        _id: &str,
        _window: Window,
        _cwd: Option<&str>,
    ) -> io::Result<Page> {
        Err(io::ErrorKind::NotFound.into())
    }

    /// 子代理自己的紀錄檔（預覽它的過程時盯著）。
    fn subagent_file(&self, _path: &Path, _id: &str) -> Option<PathBuf> {
        None
    }

    // ───── 用量與花費 ─────

    /// 只看行首（最多 512 位元組）決定要不要整行；不要的行不解析，省下大部分時間。
    fn usage_wanted(&self, _prefix: &[u8]) -> bool {
        true
    }

    /// 一行紀錄裡的用量、模型、標題、工作目錄，記到 `source`。
    fn usage_line(
        &self,
        _source: &mut usage::Source,
        _line: &[u8],
        _fallback: u64,
        _clock: &mut usage::Clock,
    ) {
    }

    /// 對話的名稱（CLI 另外記的，優先於紀錄裡的標題）：對話 ID → 名稱。
    fn names(&self) -> Option<HashMap<String, String>> {
        None
    }

    // ───── 額度 ─────

    /// 會寫入額度或限額訊息的紀錄目錄；只透過 statusLine 回報的外掛不必監看對話。
    fn quota_record_root(&self) -> Option<PathBuf> {
        None
    }

    /// 紀錄裡最新的額度（時間、各時間窗）：CLI 把額度寫在紀錄裡的才有（Codex 的 rate_limits）。
    fn limits(&self, _path: &Path) -> Option<(u64, Vec<Limit>)> {
        None
    }

    /// 紀錄檔尾「用完額度」的那一句（Claude Code 的 API 錯誤訊息）：每個時間窗最新的一句。
    fn limit_hits(&self, _path: &Path, _len: u64) -> Vec<LimitHit> {
        Vec::new()
    }

    /// 最近寫過的紀錄檔，不一定是 Tap-Code 開的（額度也看它們，例如 Codex 最近兩天的 rollout）。
    fn recent(&self) -> Vec<PathBuf> {
        Vec::new()
    }

    // ───── 壓縮摘要（統籌交接離線讀取） ─────

    /// 唯讀讀取原生會話紀錄（`path`）中最近一次壓縮摘要與其後未涵蓋的使用者回合數；預設回傳不支援。
    /// 單次反向搜尋上限為 64 MiB（僅於產生交接包時呼叫一次），超出範圍仍未找到時回傳 `NotFound`
    /// （對應說明「在可读取的记录范围内未找到摘要」）；存在更新但未寫完或損壞的摘要時回傳 `Unreadable`。
    fn latest_compact_summary(&self, _path: &Path) -> CompactSummary {
        CompactSummary::unsupported()
    }
}

/// 登記的外掛（照會話記的 CLI 找）。
pub struct Harnesses {
    list: Vec<Box<dyn Harness>>,
}

impl Harnesses {
    /// 內建的外掛。接新的 CLI：在這裡加一行。
    pub fn new(claude_dir: &Path, codex_dir: &Path) -> Self {
        Self {
            list: vec![
                Box::new(claude::Claude::new(claude_dir)),
                Box::new(codex::Codex::new(codex_dir)),
                Box::new(agy::Antigravity::new(
                    &claude_dir
                        .parent()
                        .unwrap_or_else(|| Path::new(""))
                        .join(".gemini/antigravity-cli"),
                )),
            ],
        }
    }

    /// 指定 Antigravity 原生資料目錄；保留既有建構子的測試與外掛相容性。
    pub fn with_agy(self, directory: &Path) -> Self {
        self.with_agy_profiles(directory, None)
    }

    /// 指定 Antigravity 原生資料目錄與獨立帳號設定檔根目錄（供多帳號摘要資料庫查找）。
    pub fn with_agy_profiles(mut self, directory: &Path, profiles_root: Option<&Path>) -> Self {
        self.list.retain(|harness| harness.id() != "agy");
        self.list
            .push(Box::new(agy::Antigravity::with_profiles_root(
                directory,
                profiles_root,
            )));
        self
    }

    /// 會話記的 CLI 的外掛；讀不到紀錄的 CLI（終端、加進來的其他 CLI）沒有。
    pub fn of(&self, agent: &str) -> Option<&dyn Harness> {
        self.list
            .iter()
            .find(|harness| harness.id() == agent)
            .map(|harness| harness.as_ref())
    }

    pub fn all(&self) -> impl Iterator<Item = &dyn Harness> {
        self.list.iter().map(|harness| harness.as_ref())
    }
}

/// 各 CLI 對話解析的版本，照內建的順序：「claude:4,codex:4」。發佈時記進 release.json 的 parsers
/// （`tap-code-server parsers`），「关于与更新」照它寫新版本的對話解析改了沒有。
pub fn parser_versions() -> String {
    Harnesses::new(Path::new(""), Path::new(""))
        .all()
        .map(|harness| format!("{}:{}", harness.id(), harness.about().version))
        .collect::<Vec<_>>()
        .join(",")
}

/// 讀 `parser_versions` 寫的那一行：每個 CLI 的 ID 與版本；讀不懂的略過。
pub fn parse_parser_versions(text: &str) -> Vec<(String, u32)> {
    text.split(',')
        .filter_map(|item| {
            let (id, version) = item.trim().split_once(':')?;
            Some((id.to_string(), version.parse().ok()?))
        })
        .filter(|(id, _)| !id.is_empty())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parser_versions_are_written_and_read_back() {
        let text = parser_versions();
        let read = parse_parser_versions(&text);
        let harnesses = Harnesses::new(Path::new(""), Path::new(""));
        let expected: Vec<(String, u32)> = harnesses
            .all()
            .map(|harness| (harness.id().to_string(), harness.about().version))
            .collect();
        assert_eq!(read, expected);
        assert!(read.iter().all(|(_, version)| *version > 0));
        assert_eq!(
            parse_parser_versions("a:5, b:x,:3,other"),
            vec![("a".to_string(), 5)]
        );
        assert!(parse_parser_versions("").is_empty());
    }

    #[test]
    fn a_cli_newer_than_the_checked_version_is_flagged() {
        let about = About {
            version: 2,
            checked: "0.164.0",
            abilities: &[],
            changes: &[],
        };
        let checked = about.checked;
        assert_eq!(about.status(checked, Some("0.165.0"))["newer"], true);
        assert_eq!(about.status(checked, Some("0.164.0"))["newer"], false);
        assert_eq!(about.status(checked, Some("0.99.0"))["newer"], false);
        // 設定頁核對過較新的版本時，以該版本比較。
        assert_eq!(about.status("0.165.0", Some("0.165.0"))["newer"], false);
        // 讀不出裝著的版本時不提醒。
        let unknown = about.status(checked, None);
        assert_eq!(unknown["newer"], false);
        assert_eq!(unknown["version"], 2);
        assert_eq!(unknown["checked"], "0.164.0");
    }

    #[test]
    fn every_plugin_says_which_cli_version_it_was_checked_against() {
        let dir = std::env::temp_dir();
        let harnesses = Harnesses::new(&dir, &dir);
        let ids: Vec<_> = harnesses.all().map(|harness| harness.id()).collect();
        assert_eq!(ids, ["claude", "codex", "agy"]);
        for harness in harnesses.all() {
            let about = harness.about();
            assert!(about.version >= 1, "{}", harness.id());
            // 寫的是 `--version` 印出來的那種數字，比得了大小。
            assert_eq!(
                crate::agents::checks::version_of(about.checked).as_deref(),
                Some(about.checked),
                "{}",
                harness.id()
            );
        }
    }

    #[test]
    fn default_harness_reports_compact_summary_as_unsupported_with_null_fields() {
        struct Dummy;
        impl Harness for Dummy {
            fn id(&self) -> &'static str {
                "dummy"
            }
            fn about(&self) -> About {
                About {
                    version: 1,
                    checked: "1.0.0",
                    abilities: &[],
                    changes: &[],
                }
            }
            fn find(&self, _: &str, _: Option<&str>) -> Option<PathBuf> {
                None
            }
            fn head(&self, _: &Path, _: u64) -> Head {
                Head::default()
            }
            fn watch(&self, _: &Watch, _: &mut Targets) -> Option<String> {
                None
            }
            fn parser(&self, _: Option<String>) -> Box<dyn LineParser> {
                unimplemented!()
            }
            fn rounds_line(&self, _: &mut Lines, _: u64, _: &[u8]) {}
        }

        let summary = Dummy.latest_compact_summary(Path::new("/nonexistent"));
        assert_eq!(summary, CompactSummary::unsupported());
        let json = serde_json::to_value(&summary).unwrap();
        assert_eq!(
            json,
            serde_json::json!({
                "status": "unsupported",
                "text": null,
                "at": null,
                "uncoveredTurns": null,
                "countExact": false,
                "truncated": false,
            })
        );
    }
}
