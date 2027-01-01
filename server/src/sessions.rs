use crate::{
    agents::{
        self,
        defs::{self, Kind},
        Agent,
    },
    harness::{Harness, Probe},
    holder,
    native::Native,
    queue::{CliState, Queue},
    replay::{Frame, Journal},
    review::Review,
    signals::{Scanner, Signal},
    storage::{now, SessionInfo, Store},
    transcript::{self, Transcript, Window},
};
use anyhow::{bail, Context, Result};
use portable_pty::{ChildKiller, MasterPty, PtySize};
use rusqlite::OptionalExtension;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex,
    },
};
use tokio::sync::{broadcast, Notify};
use uuid::Uuid;

/// 附屬終端：右側欄「终端」分頁在會話底下開的 shell。
mod checks;
mod companion;
pub mod directory;
/// 重新連接：Agent 設定改了之後，用新的設定接著同一段對話重開 CLI。
pub mod reconnect;
mod ui_cards;

/// CLI 狀態以外的細節（定義在紀錄外掛的介面，見 harness/）。
pub use crate::harness::CliDetail;
pub use checks::{agent_jobs_revision, parsers_revision};
pub use ui_cards::{CardAgent, PLUGIN as CARDS_PLUGIN};

/// 空下來這麼久以內又接著工作，算同一截（會話欄的「工作中 · X」不從頭算，空著的這幾秒也算進去）。
const STREAK_GAP: u64 = 15_000;

/// 退路卡片送出一個輸入後，終端還沒有任何輸出時，同一份畫面多久之內不接受下一個輸入（見 `Runtime::send_screen_input`）。
const SCREEN_INPUT_SETTLE_MS: u64 = 1_500;
/// 卡片上的選項送出前或送到一半時畫面變了（頁面照這句提示，重新顯示最新的選項）。
const SCREEN_CHOICE_CHANGED: &str = "画面已变化，请重新选择";

/// 一段工作：從你交給它一件事開始，到它做完、你再送新的話為止（見 `Runtime::observe_cli`）。
/// 中間空下來一陣子、沒人送東西又自己接著做（背景命令跑完、子代理回報、排好的喚醒）也還是同一段，
/// 只是空著的時間不算，前面幾截做了多久記在 `banked`。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Streak {
    /// 現在這一截從什麼時候開始、最近一次還在工作是什麼時候。
    pub start: u64,
    pub last: u64,
    /// 同一段工作裡前面幾截一共做了多久。
    pub banked: u64,
}

impl Streak {
    /// 到最近一次還在工作為止，這一段一共做了多久。
    pub fn worked(&self) -> u64 {
        self.banked + self.last.saturating_sub(self.start)
    }
}

/// CLI 還停在啟動時的選擇畫面時送不進訊息（貼進去會被畫面吃掉，回車還會選中目前的選項）。
pub const STARTUP_PROMPT: &str = "CLI 还停在启动时的选择（例如是否信任这个文件夹），先选好再发送";

/// 上一次看對話紀錄檔尾巴的結果：同一段對話、檔案沒變（大小、修改時間）就不再讀。
#[derive(Debug, Clone, Default)]
struct PauseCheck {
    conversation: Option<String>,
    path: Option<PathBuf>,
    len: u64,
    modified: Option<std::time::SystemTime>,
    paused: Option<transcript::Paused>,
}

/// 會話欄第二行的「正在做什麼」（見 `Manager::observe_step`）：讀到的最新一步，與判斷對話紀錄檔
/// 有沒有變的快取（檔案沒變就不再讀）。
#[derive(Default)]
pub struct StepState {
    pub step: Option<transcript::Step>,
    /// 還在跑的背景命令（見 `transcript::backgrounds`），與上次照程序看它們還在不在的時間。
    pub tasks: Vec<transcript::Background>,
    checked: u64,
    conversation: Option<String>,
    path: Option<PathBuf>,
    len: u64,
    modified: Option<std::time::SystemTime>,
}

/// CLI 開沒開括號粘貼（多行的訊息整段貼進去、不會被拆成好幾次送出）記在會話的回放資料夾裡的這個檔。
const PASTE_FILE: &str = "paste";

/// 後端重啟、接回保管程序拿著的 CLI 時，它開沒開括號粘貼：CLI 只在啟動時開一下（`CSI ? 2004 h`），新的後端
/// 看不到那一下，所以照上一個後端記下來的。沒記到的（記這個之前就在跑的會話）照 CLI 的習慣：全螢幕的
/// TUI（Claude Code、Codex）一啟動就開、跑著的時候一直開著。
fn restored_paste(root: &Path, agent: &str) -> bool {
    match std::fs::read(root.join(PASTE_FILE)).as_deref() {
        Ok(b"1") => true,
        Ok(b"0") => false,
        _ => Kind::of(agent).pastes(),
    }
}

/// 照 CLI 的程序樹看背景命令還在不在跑：還在跑的命令（CLI 開的子程序）一直開著它的輸出檔。
/// 看不出輸出檔的照留著；CLI 重新啟動後，舊的程序開的那些就不在了。
fn running_backgrounds(
    list: Vec<transcript::Background>,
    pid: Option<u32>,
) -> Vec<transcript::Background> {
    let Some(root) = pid.filter(|_| !list.is_empty()) else {
        return list;
    };
    let outputs: std::collections::HashSet<&Path> = list
        .iter()
        .filter_map(|task| task.output.as_deref())
        .collect();
    let open: std::collections::HashSet<PathBuf> = crate::system::process_tree(root)
        .into_iter()
        .filter(|child| *child != root)
        .flat_map(|child| crate::system::open_files(child, |path| outputs.contains(path)))
        .map(|(path, _)| path)
        .collect();
    list.into_iter()
        .filter(|task| task.output.as_ref().is_none_or(|path| open.contains(path)))
        .collect()
}

/// 由原生紀錄外掛依 statusLine 校正歷史背景工作；核心只看外掛提供的存活結果。
fn reconcile_statusline_backgrounds(
    harness: &dyn Harness,
    list: Vec<transcript::Background>,
    statusline: Option<&Value>,
    created_at: u64,
) -> Vec<transcript::Background> {
    harness.reconcile_backgrounds(list, statusline, created_at)
}

#[derive(Default)]
struct HeldAck {
    persisted: AtomicU64,
}

/// 後端關閉時等待所有受保管會話送出最後 `ACK` 的總時間上限，避免異常保管程序拖住停機。
const SHUTDOWN_ACK_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(400);

/// CLI 狀態的細節與判斷時用的快取（見 `Manager::cli_view`）。
#[derive(Default)]
pub struct CliExtra {
    pub detail: CliDetail,
    check: PauseCheck,
}

#[derive(Clone)]
pub enum Event {
    Output(Frame),
    Control,
    Status,
    /// PTY 改成這個大小：跟輸出一樣在回放的鎖裡送出（見 `Runtime::apply_size`），頁面收到的順序跟回放裡記的一樣。
    Resize {
        cols: u16,
        rows: u16,
    },
    Error(String),
    /// 連著的頁面變了（來了、走了、看不看這個會話）：各頁面的「设备」跟著更新。
    Devices,
    /// 在「设备」裡把某個頁面斷開（連線 ID）：那個頁面不再自動重連，要它自己按重新連接。
    Kick(String),
    /// 同一頁已重新連上，這條舊連線（連線 ID）是那一頁網路斷掉時留下的：直接斷開，不送訊息（頁面早已不聽這一條）。
    Replaced(String),
    /// 退路卡片的等待區域變了（原文、代數，或 CLI 開始、不再等你）：連著這個會話的頁面照 `Runtime::screen_message`
    /// 收到最新的一份。畫面原文只經這個會話自己的串流送，不放進會話清單。
    Screen,
}

/// 連著會話的一個頁面（見 stream.rs）：哪台裝置、正在看沒有。誰在輸入看 `Runtime::controller`。
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Attendee {
    /// 連線的 ID（`attached` 給頁面的 attachmentId）：頁面拿來認出自己。
    pub id: String,
    /// 登入用的憑據（裝置或 token）：同一台裝置的幾個頁面一樣。
    pub device: String,
    /// 裝置的名稱（登入時取的，或 token 的名稱）。
    pub name: String,
    /// 連線時的瀏覽器（User-Agent），前端照它畫圖示、寫是什麼裝置。
    pub agent: Option<String>,
    /// 頁面自己說是什麼（Tap-Code 应用、主屏幕 App、Safari…，見 stream.rs 的 `Auth`）；舊的頁面沒說。
    pub client: Option<String>,
    /// 這個頁面正在看這個會話（分頁選中、頁面在前景）。
    pub active: bool,
    /// 連上的時間。
    pub since: u64,
    /// 頁面帶的識別碼（見 stream.rs 的 `Auth`）：同一個串流重新連線時一樣，新開的串流換新的；舊的頁面沒帶。
    /// 只在同一個憑據裡比對（見 `Runtime::attend`），不交給頁面。
    #[serde(skip)]
    pub page: Option<String>,
    /// 安裝端產生的亂數，只用來認回同一憑據的裝置，不揭露給其他裝置。
    #[serde(skip)]
    pub owner_key: Option<String>,
}

#[derive(PartialEq, Eq)]
enum ControlOwner {
    Device(String, String),
    Page(String, String),
}
impl ControlOwner {
    /// 這個控制裝置登入用的憑據。
    fn credential(&self) -> &str {
        match self {
            Self::Device(credential, _) | Self::Page(credential, _) => credential,
        }
    }
}
impl Attendee {
    fn owner(&self) -> Option<ControlOwner> {
        if let Some(key) = &self.owner_key {
            Some(ControlOwner::Device(self.device.clone(), key.clone()))
        } else {
            self.page
                .as_ref()
                .map(|page| ControlOwner::Page(self.device.clone(), page.clone()))
        }
    }
}
/// 經另一台後端（設定的「服务器」）轉過來的頁面是哪一台裝置（見 servers.rs 的 `relay`）。那台後端登入這裡用的是同一把
/// 憑據，經它轉過來的每一台裝置在 `Attendee::device` 都一樣；照這一筆分開算台數、寫名稱，並寫出經哪台中轉。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Relayed {
    /// 中轉那台給的原裝置識別（它那邊憑據的單向雜湊）：同一台裝置經同一台中轉時一樣。
    pub device: String,
    /// 原裝置在中轉那台的名稱（登入時取的或 token 的名稱）；沒給時照中轉那台的憑據名稱。
    pub name: Option<String>,
    /// 中轉那台在這裡的名稱（它的憑據名稱）。
    pub via: String,
}

#[derive(Default)]
struct Attendance {
    connected: Vec<Attendee>,
    // 保留的是控制裝置，而不是可以寫入終端的連線 ID；舊 socket 始終不能寫。
    last_owner: Option<ControlOwner>,
    // 被明確斷開的控制端不能靠重連立即自動取回，仍可由使用者操作接管。
    dismissed: Option<ControlOwner>,
    // 經中轉的頁面（照連線 ID）：只影響「设备」怎麼寫與 HTTP 輸入照哪一台核對，輸入權仍照連線 ID。
    relayed: HashMap<String, Relayed>,
    // 輸入權保留給離線的那一台時，它若是經中轉的，記下原裝置識別（HTTP 輸入照它認出保留的那一台）。
    reserved_relay: Option<String>,
}

/// 經 HTTP 寫進 CLI 或修改佇列的操作（待發送佇列的排入／修改／刪除／現在插入／重送、啟動時的信任畫面）是誰送的：
/// 已驗證的憑據、中轉那台給的原裝置識別（`servers::RELAY_DEVICE` 標頭），與頁面帶的識別碼（會話串流登入時的 `page`、`ownerKey`）。
#[derive(Clone, Copy, Debug)]
pub struct HttpInputAuth<'a> {
    pub credential_id: &'a str,
    pub relay_device: Option<&'a str>,
    pub page: Option<&'a str>,
    pub owner_key: Option<&'a str>,
}
/// 只記錄可觀察的事實：最後一次輸出的時間，以及 CLI 自己送出的響鈴或通知。
#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Activity {
    pub last_output_at: Option<u64>,
    pub attention: Option<Attention>,
}
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Attention {
    pub at: u64,
    pub kind: &'static str,
    pub title: Option<String>,
    pub message: Option<String>,
}

/// 團隊發送接口用於核對統籌輸入權的非公開頁面識別（與 `Runtime::attend` 比對規則一致，不採用公開於裝置清單的 `attachmentId`）。
#[derive(Clone, Copy, Debug)]
pub struct LeaderInputAuth<'a> {
    pub credential_id: &'a str,
    pub page: Option<&'a str>,
    pub owner_key: Option<&'a str>,
    /// 本次請求是否剛把統籌從待啟動或已結束狀態喚醒；若是，僅在尚未被其他連線接管或保留時放行首則訊息。
    pub freshly_woken: bool,
}

/// 團隊發送接口送給執行中統籌會話時，因未持有輸入權而拒絕的原因。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LeaderControlDenial {
    /// 另一個連線正握著輸入權。
    Occupied,
    /// 輸入權保留在暫時離線的控制裝置。
    Reserved,
    /// 目前沒有任何裝置持有輸入權（需先在這台取得輸入權）。
    Unclaimed,
}

impl LeaderControlDenial {
    pub fn message(self) -> &'static str {
        match self {
            Self::Occupied => "输入权属于其他设备，请先切换到这台",
            Self::Reserved => "控制权保留在另一台设备，请先切换到这台",
            Self::Unclaimed => "当前设备尚未取得输入权，请先切换到这台",
        }
    }
}

impl std::fmt::Display for LeaderControlDenial {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for LeaderControlDenial {}

/// 送一則訊息失敗：原因，與失敗前是不是可能已經寫進 CLI 一部分（貼了一部分，或貼上了、回車
/// 沒按成）。可能寫進一部分的不能直接重送，否則 CLI 可能把同一件事做兩次。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendFailure {
    pub reason: String,
    pub partial: bool,
}

impl SendFailure {
    /// 給人看的說明。
    pub fn message(&self) -> String {
        if self.partial {
            format!(
                "{}（可能已经写进一部分，先到终端看一下再决定要不要重发）",
                self.reason
            )
        } else {
            self.reason.clone()
        }
    }
}

/// 完整重建後保留的終端畫面與對應狀態：後續小量新輸出直接增量餵入，避免退回 64 KiB 檔尾造成狀態來回跳動。
struct RebuiltScreen {
    screen: crate::startup::Screen,
    seq: u64,
    stamp: (usize, Option<crate::replay::Resize>),
    cols: u16,
    rows: u16,
}

/// 終端畫面審批解析快取：輸出序號、尺寸紀錄與目前視窗大小皆未變時直接復用上次結果，避免重複重放畫面。
#[derive(Default)]
struct ScreenPromptCache {
    /// 局部重畫可能未包含輸入框。即使快取鍵沒變，停筆滿一秒仍須補讀一次。
    retry_when_quiet: bool,
    /// 完整重建後留存的增量畫面（遇缺口、尺寸變更或單次增量超過 64 KiB 時丟棄）。
    rebuilt: Option<RebuiltScreen>,
    #[cfg(test)]
    full_replays: usize,
    /// `(輸出序號, 尺寸紀錄, 視窗大小, 終端輸入次數)`：有新輸出、改了大小或終端收到輸入都重新解析。
    key: Option<(u64, usize, Option<crate::replay::Resize>, u16, u16, u64)>,
    prompt: Option<crate::approvals::ScreenPrompt>,
    /// 同一份畫面上的等待區域原文（退路卡片，見 `Cli::screen_wait_region`）。
    wait: Option<crate::approvals::ScreenWait>,
    /// 上一次解析出的等待區域指紋、它那時的終端輸入次數與代數（見 `ScreenWait::generation`）。
    wait_fp: Option<String>,
    wait_inputs: u64,
    wait_generation: u64,
    /// 這一段等你已記過讀不出選項的日誌（每一段等你只記一筆，不再等你時重設，見 `Runtime::note_unreadable_screen`）：
    /// 逐字打字、重畫都會換指紋，照指紋去重會一個字記一行。
    unreadable_noted: bool,
    /// 終端畫面重連狀態解析快取（以 `(輸出序號, 尺寸紀錄, 視窗大小)` 為鍵）。
    reconnecting_key: Option<(u64, usize, Option<crate::replay::Resize>, u16, u16)>,
    reconnecting: Option<crate::harness::CliReconnecting>,
}

#[derive(PartialEq, Eq)]
struct QuestionFileStamp(PathBuf, u64, std::time::SystemTime);
impl QuestionFileStamp {
    fn of(path: PathBuf) -> Option<Self> {
        let m = std::fs::metadata(&path).ok()?;
        Some(Self(path, m.len(), m.modified().ok()?))
    }
}

/// 畫面上的提問還對不上會話紀錄時，第 `done` 次重查之後要等多久再查一次；`None` 是不再定時重查，
/// 等終端有新輸出才重新開始。紀錄通常在一秒內寫好：前 5 秒查得密，之後放慢，約一分鐘後停止，
/// 避免紀錄一直無法判斷時（例如同一則回覆有兩個提問）整段等待期間都在讀檔。
fn record_recheck_wait(done: u32) -> Option<std::time::Duration> {
    match done {
        0..=24 => Some(std::time::Duration::from_millis(200)),
        25..=35 => Some(std::time::Duration::from_secs(5)),
        _ => None,
    }
}

#[derive(Default)]
struct QuestionCache {
    status: Option<(QuestionFileStamp, Value)>,
    // 快取會話紀錄檔尾最後一筆完整的步驟 JSON（路徑、長度與修改時間未變時不重複讀檔）；
    // 每次仍依最新終端畫面的可見選項、游標與收合範圍逐項核對並補齊。
    record: Option<(QuestionFileStamp, Option<Value>)>,
    #[cfg(test)]
    reads: usize,
}

pub struct Runtime {
    pub info: Mutex<SessionInfo>,
    pub journal: Mutex<Journal>,
    pub controller: Mutex<Option<String>>,
    /// 連著這個會話的頁面（見 `Attendee`）。
    attendees: Mutex<Attendance>,
    pub events: broadcast::Sender<Event>,
    pub disk_error: Mutex<Option<String>>,
    pub activity: Mutex<Activity>,
    pub revision: AtomicU64,
    /// 只有「最後輸出時間」變了（CLI 一直在輸出）：事件連線只送時間，不送整份會話。
    pub pulse: AtomicU64,
    /// 最後一次有輸出的時間，包括照新尺寸的重畫（`activity` 的不算重畫）：送訊息時等回顯、等剛啟動
    /// 的 CLI 安頓用。
    pub output_at: AtomicU64,
    /// 上一次 PTY 尺寸真的變了的時間：之後一小段輸出是 CLI 照新尺寸重畫（見 `observe`）。
    pub resized_at: AtomicU64,
    /// 目前 PTY 的欄列數；旁觀的頁面依此原尺寸顯示，避免換行錯亂。
    pub size: Mutex<(u16, u16)>,
    /// 執行中子程序的 PID；用來讀取 Claude Code 自己的程序登記。
    pub pid: Option<u32>,
    /// 本會話啟動時使用的獨立帳號設定檔目錄（預設帳號或無帳號隔離時為 `None`）。
    pub profile_dir: Option<PathBuf>,
    /// 從子程序啟動時取得；接回舊保管程序時不能用現時 PID 補記。
    guard_root: Option<crate::memory_guard::targets::StartupRoot>,
    guard_version: Option<String>,
    /// 使用者自訂的名稱；CLI 改終端標題不會蓋掉它。
    pub name: Mutex<Option<String>>,
    /// 對話主題（CLI 給對話取的標題，或第一句話），見 `topics`。
    pub topic: Mutex<Option<String>>,
    /// 目標與驗收（見 review.rs），各裝置共用。
    pub review: Mutex<Option<Review>>,
    /// 程序樹裡正在聽的連接埠（開發伺服器）：後端看到變了才更新，隨會話快照推送，頁面不必輪詢。
    pub ports: Mutex<Vec<crate::devproxy::Port>>,
    /// 置頂的時間（毫秒）；沒置頂是 `None`。
    pub pinned: Mutex<Option<u64>>,
    /// 隱藏的時間（毫秒）；沒隱藏是 `None`。隱藏時會先結束進程，見 `Manager::hide`。
    pub hidden: Mutex<Option<u64>>,
    /// CLI 目前開著括號粘貼（後端替你送出排隊的訊息時照著用）。
    pub bracketed: AtomicBool,
    /// CLI 自己回報的最新狀態與種類（OSC 7501，Codex 0.166 起，見 signals.rs）；沒回報過的 CLI 是 None。
    pub program: Mutex<Option<(String, Option<String>)>>,
    /// 看到過 Claude Code 的程序登記（進到輸入畫面了）：之後不再看啟動時的選擇畫面。
    pub registered: AtomicBool,
    /// 登記就緒前是否曾看到啟動選擇畫面（例如信任此資料夾）：僅在過了啟動畫面時推進 `ready` 重算重畫等待。
    saw_startup_prompt: AtomicBool,
    /// 是否接續既有對話（恢復、分叉、重新連接或後端重啟接回）：全新會話不必等 2.5 秒的歷史重畫安靜期。
    resumed: bool,
    /// 尚未取得即時對話證據時，這次啟動明確指定的對話仍可供去重；證據出現後永久關閉備援。
    trust_launch_binding: AtomicBool,
    /// 這次執行裡 CLI 忙過（做過一輪）：統籌會話等各方案做完時看這個（見 queue.rs 的 `release_briefs`）。
    pub worked: AtomicBool,
    /// 這一段工作（見 `observe_cli`）：會話欄的「工作中 · X」照它算，不會每換一次狀態（等子代理、
    /// 等你確認、排著的下一則開了新的一輪、它自己接著做）就從頭算；做完了是「完成了 · 用时 X」。
    pub streak: Mutex<Option<Streak>>,
    /// 最近一次有人往 CLI 送出東西（寫進去的內容帶回車：你在終端按的、輸入卡送的、排隊輪到的）的時間：
    /// 空下來之後有沒有人交給它新的事，見 `observe_cli`。
    pub entered: AtomicU64,
    /// 第一次看到程序登記的時間：過了啟動時的選擇畫面（例如你剛信任這個資料夾），CLI 才開始載入、
    /// 重畫恢復的對話，送訊息從這時起等它安頓（見 `wait_started`）。
    ready: AtomicU64,
    /// 程序啟動的時間（毫秒）；沒有程序（已結束）時是 0。剛啟動的 CLI 還在載入、重畫對話，
    /// 送訊息要等它安頓下來（見 `wait_started`）。
    started: u64,
    /// 正在送（或等著送）的訊息有幾則：佇列在有的時候不送下一則。
    pub sending: AtomicUsize,
    /// 這個會話的輸入只有這一個入口：一則訊息（粘貼、等回顯、回車）整段做完才放行下一個輸入，
    /// 排隊、插入當前回合、頁面送出的訊息與頁面直接送來的按鍵都經過這裡，不會互相插進中間。
    input_gate: Mutex<()>,
    /// 工作中送出、等這一輪結束再送的訊息（見 `queue`）。
    pub queue: Mutex<Queue>,
    /// CLI 目前的狀態與開始的時間（毫秒）；判斷不出來時是 `None`。
    pub cli: Mutex<Option<(CliState, u64)>>,
    /// CLI 狀態的細節（等幾個子代理、背景命令）與判斷用的快取。
    pub cli_extra: Mutex<CliExtra>,
    /// 對話紀錄裡最新的一步（會話欄寫「正在做什麼」），見 `Manager::observe_step`。
    pub step: Mutex<StepState>,
    /// 是我們結束它的（结束、隐藏、删除、重新连接）：程序結束時馬上記成結束，不必等著看後端是不是
    /// 也在關（見讀取執行緒的收尾）。
    pub ending: AtomicBool,
    /// 讀取執行緒已收屍或收到保管程序的結束通知時立即寫入退出碼（早於本機終端 500 毫秒停機觀察窗與資料庫更新）。
    reaped_exit: std::sync::OnceLock<Option<u32>>,
    /// 為節省記憶體而休眠結束：程序退出保存狀態時一併標記 `hibernated = true`。
    pub hibernating: AtomicBool,
    /// 保管程序拿著這個 CLI（見 holder.rs）：調大小、後端要關時斷開都經它；本機開的終端沒有。
    pub held: Mutex<Option<Arc<holder::Link>>>,
    /// 已寫入回放與已向保管程序回報確認的輸出位元組位置（供合併確認與優雅停機前補齊）。
    held_ack: HeldAck,
    /// 多條串流可能各自換上不同的游標。即使其中一條已離開，積壓的輸出仍須保留這些分界。
    pub(crate) merge_after: AtomicU64,
    /// 你看過這個會話到哪一刻（後端時鐘，各裝置共用）：之後 CLI 做完一輪就算「有新回复」。
    pub seen: Mutex<Option<u64>>,
    /// CLI 經 PermissionRequest hook 交來、等你在網頁上決定的權限請求（見 approvals.rs）。
    pub approvals: Mutex<Vec<crate::approvals::Pending>>,
    /// 終端畫面審批的輔助狀態（抑制指紋、已作答墓碑、面板出現世代）。
    pub screen_approval: Mutex<crate::approvals::ScreenApprovalState>,
    /// 終端畫面審批解析快取（以 `(journal.latest, size_stamp, cols, rows)` 為鍵）。
    question_cache: Mutex<QuestionCache>,
    screen_record_source: Option<(Arc<Native>, PathBuf)>,
    screen_cache: Mutex<ScreenPromptCache>,
    /// 最近一次完成解析的等待區域快取副本，供 async 路徑在 `screen_cache` 正在重建時非阻塞沿用。
    last_screen_wait: Mutex<Option<crate::approvals::ScreenWait>>,
    /// 首次收到 `tool_confirmation_pending` 且尚未見到畫面審批卡的時間（毫秒，0 表示未等待）。
    confirm_wait_since: AtomicU64,
    /// 最近一次由使用者在終端直接按鍵輸入（`input_with_ticket`）的時間（毫秒），供代按避開終端操作衝突。
    terminal_input_at: AtomicU64,
    /// 寫進終端的次數（任何來源：終端、輸入卡、卡片代按、退路卡片的按鍵）：退路卡片的等待區域照它換代。
    inputs: AtomicU64,
    /// 送出最終確認按鍵後等待畫面離開的上限（毫秒，預設 1200，測試可覆寫驗證逾時行為）。
    screen_leave_timeout_ms: AtomicU64,
    /// 送出最終確認按鍵前要求終端輸出安靜的最短時間（毫秒，預設 100）。
    screen_quiet_ms: AtomicU64,
    /// CLI 經 MessageDisplay hook 交來的最近一則回覆原文：提問卡的上文（見 approvals.rs 的 `Shown`）。
    pub shown: Mutex<crate::approvals::Shown>,
    /// 啟動時掛上的 Tap-Code hook（statusline、approvals、display、questions；見 `launched_hooks`）。
    pub hooks: Vec<String>,
    /// 在網頁上選「本会话都允许」交給 CLI 的規則（只在這個程序裡有效，CLI 結束就沒了）。
    pub granted: Mutex<Vec<String>>,
    /// 這個程序用什麼 Agent 設定啟動的，與重新連接走到哪裡（見 reconnect.rs）。
    pub reconnect: Mutex<reconnect::State>,
    /// 最後一次寫進 CLI 的時間（打字、送訊息）：剛有輸入時不自己重新連接。
    pub input_at: AtomicU64,
    /// CLI 的輸入框裡可能有還沒送出的字（在終端裡打了字，或只貼上沒按回車）：排定的重新連接先等著，
    /// 不把它們丟掉。按了回車或 Ctrl+C 就沒有了。
    pub typing: AtomicBool,
    /// 正在看終端畫面的頁面各自剛好塞得下的欄列數；PTY 取其中最寬的那一個（見 `view`）。
    views: Mutex<HashMap<String, (u16, u16)>>,
    /// 目前決定 PTY 尺寸的頁面。
    owner: Mutex<Option<String>>,
    writer: Mutex<Option<Box<dyn Write + Send>>>,
    master: Mutex<Option<Box<dyn MasterPty + Send>>>,
    killer: Mutex<Option<Box<dyn ChildKiller + Send + Sync>>>,
}
pub struct Manager {
    pub live: Mutex<HashMap<String, Arc<Runtime>>>,
    /// 會話新增、結束或需要注意時喚醒工作區事件連線，不必等下一次輪詢。
    pub changed: Arc<Notify>,
    /// 新訊息入列或 CLI 剛登記就緒時立即喚醒待發送佇列迴圈，不必等下一秒計時器。
    pub queue_wake: Arc<Notify>,
    /// 清單本身變了（改名、刪除已結束的會話）：工作區事件改送整份清單。
    pub catalog: AtomicU64,
    /// 已結束的會話某一筆變了（例如對話主題）：工作區事件只送那一筆，不必整份清單重送。
    pub touched: broadcast::Sender<String>,
    /// 原生 CLI 的設定目錄與快取。
    pub native: Arc<Native>,
    root: PathBuf,
    store: Arc<Store>,
    launch: Mutex<()>,
    /// 正在移除中的項目 ID：移除全程（含釋放 `launch` 鎖後清理團隊關聯期間）拒絕在該項目建立或接替會話。
    removing_projects: Mutex<HashSet<String>>,
    /// 改目標與驗收時一次一個（兩台同時勾條件時不互相蓋掉）。
    review_gate: Mutex<()>,
    /// 加、改、移除設定 → Agent 裡的 CLI 時一次一個（讀了清單改完再寫回去）。
    agents_gate: Mutex<()>,
    /// 設定 → Agent 的「更新」跑到哪裡（每個 CLI 一筆，見 checks.rs）。
    updates: Arc<Mutex<HashMap<String, checks::UpdateJob>>>,
    /// 查過的新版本（每個 CLI 與頻道一筆，見 checks.rs）。
    releases: Mutex<HashMap<String, checks::ReleaseCheck>>,
    /// 裝著的版本：照程序檔的修改時間記著，更新後自己重查。
    versions: Mutex<HashMap<PathBuf, (std::time::SystemTime, String)>>,
    /// 對話解析最近一次的體檢（每個 CLI 一份，見 checkup.rs）。
    censuses: Mutex<HashMap<String, crate::checkup::Census>>,
    /// 「清快取重读」按過幾次（每個 CLI，存在設定表）：併進逐字稿的解析版本號，頁面手上的事件跟著重讀。
    epochs: Mutex<HashMap<String, u32>>,
    /// 後端正在關（部署、重啟）：被它結束的 CLI 不記成結束，下次啟動時標成這次重啟停掉的。
    stopping: Arc<AtomicBool>,
    /// 保管程序（tap-code-server 自己）：有的話新開的 CLI 交給它拿著，後端重啟時不跟著結束
    /// （見 holder.rs）；測試與舊的部署沒有，照舊在後端裡開終端。
    holder: Option<PathBuf>,
    /// 這個後端看著結束或刪掉的會話與時間：結束滿 `REAP_AFTER` 才收掉它留下的程式（見
    /// `reap_leftovers`）。刪掉的會話資料庫裡沒有了，記在這裡才認得。
    ended: Arc<Mutex<HashMap<String, std::time::Instant>>>,
    /// 已保存的主會話目錄快照快取（以 `(sessions_catalog_revision, data_version)` 為鍵），省去每次 `list()` 全掃 6 張表與反序列化。
    stored_catalog_cache: std::sync::RwLock<Option<((u64, i64), Arc<Vec<(String, Value)>>)>>,
    /// 「互动式卡片」插件是否在作用（見 ui_cards.rs）；插件由 `AppState` 持有，建好之後才接上。
    ui_cards_active: std::sync::OnceLock<Box<dyn Fn() -> bool + Send + Sync>>,
}

/// 要更新對話主題的會話（見 `Manager::topic_targets`）。
pub struct TopicTarget {
    pub id: String,
    pub agent: String,
    pub agent_session_id: String,
    pub project: Option<String>,
    pub topic: Option<String>,
}

#[derive(Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Launch {
    #[serde(default)]
    pub project_id: String,
    pub agent: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub title: Option<String>,
    pub cols: Option<u16>,
    pub rows: Option<u16>,
    /// 建立會話的同一次請求一併排入的首則訊息，啟動後就緒即自動送出。
    #[serde(default, alias = "firstMessage")]
    pub initial_prompt: Option<String>,
    /// 恢復時帶上原會話 ID，讓清單把同一段工作只顯示一次。
    #[serde(default)]
    pub replaces: Option<String>,
    /// 在新的 git worktree 裡工作（見 `worktree`）；恢復時省略，沿用原會話的 worktree。
    #[serde(default)]
    pub worktree: Option<crate::worktree::Request>,
    /// 從哪個會話分叉（CLI 自己的 --fork-session、codex fork）：沿用它的 worktree（CLI 的對話紀錄
    /// 照目錄分），但不像 `replaces` 那樣取代它，原會話照舊留在清單裡。
    #[serde(default)]
    pub fork_of: Option<String>,
    /// 附屬終端的主會話：只由 `open_shell` 設定，不從請求讀（見 `companion`）。
    #[serde(skip)]
    pub parent: Option<String>,
    /// 多個方案比較的哪一組、第幾個方案（見 storage::Compare）；恢復時省略，沿用原會話的。
    #[serde(default)]
    pub compare: Option<crate::storage::Compare>,
    /// 用設定 → Agent 的哪一組配置；省略時恢復、分叉沿用原會話的，其他用預設的。
    #[serde(default)]
    pub profile: Option<String>,
    /// 派工：從哪個會話派出來的（要是還在的會話）；恢復時省略，沿用原會話的。
    #[serde(default)]
    pub origin: Option<String>,
    /// 交叉審查：審查哪個會話的改動。在那個會話的 worktree（沒有時是專案目錄）裡開；沒指定 `origin`
    /// 時掛在它底下。恢復時省略，沿用原會話的。
    #[serde(default)]
    pub review_of: Option<String>,
    /// 定時任務開的：只由排程設定，不從請求讀（見 automations.rs）；恢復時沿用原會話的。
    #[serde(skip)]
    pub automation: Option<String>,
    /// 順便問：從 `origin` 分叉出來、唯讀地問一件事（頁面的 aside.ts）。要跟 `origin` 一起給才算；
    /// 恢復時省略，沿用原會話的。
    #[serde(default)]
    pub aside: bool,
    /// 遠端執行：來源擁有端內核標識（`A.backendId`）。恢復、重連、分叉時省略則沿用原會話。
    #[serde(default)]
    pub owner_backend_id: Option<String>,
    /// 遠端執行：來源擁有端本地項目 ID（`A.projectId`）。
    #[serde(default)]
    pub owner_project_id: Option<String>,
    /// 遠端執行：共享資料夾 ID（`A.shareId`）。
    #[serde(default)]
    pub pool_share_id: Option<String>,
    /// 遠端執行：執行端副本 ID（`B.replicaId`）。
    #[serde(default)]
    pub pool_replica_id: Option<String>,
}

/// 在 worktree 建立後若會話未能順利進入 `Started`，離開作用域時自動收回剛建立的 worktree。
struct CreatedWorktreeGuard {
    armed: Option<(PathBuf, crate::worktree::Worktree)>,
}

impl CreatedWorktreeGuard {
    fn new(project: PathBuf, worktree: crate::worktree::Worktree) -> Self {
        Self {
            armed: Some((project, worktree)),
        }
    }

    fn worktree(&self) -> Option<crate::worktree::Worktree> {
        self.armed.as_ref().map(|(_, wt)| wt.clone())
    }

    fn disarm(&mut self) {
        self.armed = None;
    }
}

impl Drop for CreatedWorktreeGuard {
    fn drop(&mut self) {
        if let Some((project, worktree)) = self.armed.take() {
            crate::worktree::discard(&project, &worktree);
        }
    }
}

enum LaunchOutcome {
    Started(SessionInfo),
    Existing(SessionInfo),
    Checked,
}

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum LaunchPhase {
    #[default]
    Start,
    ReconnectCheck,
    ReconnectStart,
}

#[derive(Clone, Default)]
struct LaunchOptions {
    context_window: Option<Option<u64>>,
    directory: Option<PathBuf>,
    extra_env: Vec<(String, String)>,
    reserved_id: Option<String>,
    initial_team: Option<crate::teams::SessionTeam>,
    from_http: bool,
    reuse_native: bool,
    phase: LaunchPhase,
}

#[derive(Debug)]
pub(crate) struct NativeConflict(String);

impl std::fmt::Display for NativeConflict {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "该对话已在会话「{}」中运行，请先结束该会话", self.0)
    }
}

impl std::error::Error for NativeConflict {}

fn window_flag(agent: &str) -> Option<(&'static str, &'static str)> {
    Kind::of(agent).cli()?.context_window_flag()
}
fn window_env(agent: &str) -> Option<&'static str> {
    Kind::of(agent).cli()?.context_window_env()
}
fn supports_live_window(agent: &str) -> bool {
    window_flag(agent).is_some() || window_env(agent).is_some()
}
pub(crate) fn window_arg(agent: &str, args: &[String]) -> Option<u64> {
    Kind::of(agent).cli()?.window_overrides(args).last()?.1
}
pub(crate) fn check_window(window: Option<u64>) -> Result<()> {
    anyhow::ensure!(
        window.is_none_or(|w| (32000..=10000000).contains(&w)),
        "上下文大小超出允许范围"
    );
    Ok(())
}
pub(crate) fn set_window_args(agent: &str, args: &mut Vec<String>, window: Option<u64>) {
    if let Some(cli) = Kind::of(agent).cli() {
        for (span, _) in cli.window_overrides(args).into_iter().rev() {
            args.drain(span);
        }
    }
    if let (Some(w), Some((flag, prefix))) = (window, window_flag(agent)) {
        args.splice(0..0, [flag.to_owned(), format!("{prefix}{w}")]);
    }
}
fn reuse_session(info: SessionInfo) -> SessionInfo {
    crate::log_info!("会话已由其他操作恢复，沿用 {}", info.id);
    info
}

/// 會話欄「选择多个」之後一次處理的動作（`POST /sessions/batch`）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BatchAction {
    Hide,
    Unhide,
    Pin,
    Unpin,
    Delete,
    Terminate,
    /// 接著原來的對話重新開（後端重啟停掉的、自己結束的），見 `Manager::restore`。
    Restore,
}

/// 一次處理多個會話的結果：成功的會話 ID，與失敗的會話和原因。
#[derive(Debug, Default, PartialEq, Serialize)]
pub struct BatchOutcome {
    pub done: Vec<String>,
    pub failed: Vec<BatchFailure>,
}

#[derive(Debug, PartialEq, Serialize)]
pub struct BatchFailure {
    pub id: String,
    pub error: String,
}

/// 移除專案時單一會話刪除失敗的明細。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ProjectRemoveFailure {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub error: String,
}

/// 移除專案部分失敗：可刪會話均已刪除，未能刪除的會話使專案保留於資料庫並回報明細。
#[derive(Clone, Debug)]
pub struct ProjectRemoveIncomplete {
    pub project_id: String,
    pub project_name: String,
    pub removed: Vec<String>,
    pub failed: Vec<ProjectRemoveFailure>,
}

impl ProjectRemoveIncomplete {
    pub fn summary_message(&self) -> String {
        let mut items = Vec::new();
        for item in self.failed.iter().take(3) {
            let short = item.id.chars().take(8).collect::<String>();
            match item.title.as_deref().filter(|t| !t.is_empty()) {
                Some(title) => items.push(format!("「{title}」（{short}）：{}", item.error)),
                None => items.push(format!("{short}：{}", item.error)),
            }
        }
        if self.failed.len() > 3 {
            items.push(format!("等 {} 个", self.failed.len()));
        }
        let detail = items.join("；");
        if self.removed.is_empty() {
            format!(
                "项目「{}」中有 {} 个会话未能删除（{}），项目尚未移除",
                self.project_name,
                self.failed.len(),
                detail
            )
        } else {
            format!(
                "项目「{}」已删除 {} 个会话，仍有 {} 个会话未能删除（{}），项目尚未移除",
                self.project_name,
                self.removed.len(),
                self.failed.len(),
                detail
            )
        }
    }
}

#[derive(Debug)]
pub enum RemoveProjectError {
    NotFound,
    Incomplete(ProjectRemoveIncomplete),
    Other(anyhow::Error),
}

impl std::fmt::Display for RemoveProjectError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotFound => f.write_str("项目不存在"),
            Self::Incomplete(incomplete) => f.write_str(&incomplete.summary_message()),
            Self::Other(error) => write!(f, "{error}"),
        }
    }
}

impl std::error::Error for RemoveProjectError {}

impl From<anyhow::Error> for RemoveProjectError {
    fn from(error: anyhow::Error) -> Self {
        Self::Other(error)
    }
}

/// 同時開著的會話最多幾個（附屬終端另算，見 `companion`）。
const SESSION_LIMIT: usize = 16;

/// 佔著名額的會話：執行中，或還有頁面連著的（附屬終端不算）。`except` 是要被取代的那一個（恢復、
/// 重新連接）：新的接替它，不另外佔一個。
fn occupied(live: &HashMap<String, Arc<Runtime>>, except: Option<&str>) -> usize {
    live.iter()
        .filter(|(id, _)| Some(id.as_str()) != except)
        .filter(|(_, session)| {
            let info = session.info.lock().unwrap();
            info.parent.is_none() && (info.status == "running" || Arc::strong_count(session) > 1)
        })
        .count()
}

/// Tap-Code 自己的執行檔：照啟動時的路徑（部署腳本經 `current` 連結啟動，換版本、清掉舊版本時路徑
/// 仍然有效），不是絕對路徑時才用 `current_exe`（已解開連結，指到某一版的資料夾）。保管程序、hook
/// 命令與團隊成員的 `TAP_CODE_SERVER` 都照它。
pub fn server_program() -> Option<PathBuf> {
    std::env::args()
        .next()
        .map(PathBuf::from)
        .filter(|path| path.is_absolute() && path.is_file())
        .or_else(|| std::env::current_exe().ok())
}

/// 終端機會話使用服務使用者自己的殼層。
fn shell_program() -> String {
    if cfg!(windows) {
        let search = std::env::var_os("PATH")
            .map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
            .unwrap_or_default();
        return pick_windows_shell(agents::find("pwsh", &search), std::env::var("COMSPEC").ok());
    }
    pick_shell(std::env::var("SHELL").ok(), crate::account::login_shell())
}

/// Windows 的終端用哪個殼層：裝了 PowerShell 7（`pwsh`，在 PATH 上）就用它，不然用 `COMSPEC`（通常是
/// cmd.exe），都沒有才用 cmd.exe。不用內建的 Windows PowerShell 5.1：PowerShell 7 的行編輯與終端相容較好，
/// 沒裝時 cmd.exe 一定在。
fn pick_windows_shell(pwsh: Option<PathBuf>, comspec: Option<String>) -> String {
    pwsh.map(|path| path.to_string_lossy().into_owned())
        .or_else(|| {
            comspec
                .map(|shell| shell.trim().to_string())
                .filter(|shell| !shell.is_empty())
        })
        .unwrap_or_else(|| "cmd.exe".into())
}

/// 終端用哪個殼層：服務的環境有 `SHELL` 就用它；沒有（systemd 的系統服務沒設 `User=` 時不給）就用使用者資料庫裡的
/// 登入殼層；找不到可以執行的才用 /bin/sh。以前直接落到 /bin/sh：Debian 上是 dash，沒有行編輯與命令歷史，按 ↑ 只印出
/// `^[[A`，叫不出上一條命令。
fn pick_shell(env: Option<String>, login: Option<String>) -> String {
    [env, login]
        .into_iter()
        .flatten()
        .map(|shell| shell.trim().to_string())
        .find(|shell| !shell.is_empty() && available(shell))
        .unwrap_or_else(|| "/bin/sh".into())
}
pub fn available(program: &str) -> bool {
    let file = |path: &Path| {
        if !path.is_file() {
            return false;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            path.metadata()
                .is_ok_and(|m| m.permissions().mode() & 0o111 != 0)
        }
        #[cfg(not(unix))]
        {
            true
        }
    };
    let path = Path::new(program);
    if path.is_absolute() {
        return file(path);
    }
    std::env::var_os("PATH").is_some_and(|paths| {
        std::env::split_paths(&paths).any(|dir| {
            if file(&dir.join(program)) {
                return true;
            }
            #[cfg(windows)]
            {
                return ["exe", "cmd", "bat"]
                    .iter()
                    .any(|ext| file(&dir.join(format!("{program}.{ext}"))));
            }
            #[cfg(not(windows))]
            {
                false
            }
        })
    })
}

impl Manager {
    pub fn new(root: PathBuf, store: Arc<Store>, native: Arc<Native>) -> Self {
        Self {
            live: Mutex::new(HashMap::new()),
            changed: Arc::new(Notify::new()),
            queue_wake: Arc::new(Notify::new()),
            catalog: AtomicU64::new(0),
            touched: broadcast::channel(256).0,
            native,
            root,
            store,
            launch: Mutex::new(()),
            removing_projects: Mutex::new(HashSet::new()),
            review_gate: Mutex::new(()),
            agents_gate: Mutex::new(()),
            updates: Arc::new(Mutex::new(HashMap::new())),
            releases: Mutex::new(HashMap::new()),
            versions: Mutex::new(HashMap::new()),
            censuses: Mutex::new(HashMap::new()),
            epochs: Mutex::new(HashMap::new()),
            stopping: Arc::new(AtomicBool::new(false)),
            holder: None,
            ended: Arc::new(Mutex::new(HashMap::new())),
            stored_catalog_cache: std::sync::RwLock::new(None),
            ui_cards_active: std::sync::OnceLock::new(),
        }
    }

    /// 新開的 CLI 交給保管程序拿著（`binary` 是 tap-code-server 自己），後端重啟時不跟著結束。
    pub fn with_holder(mut self, binary: PathBuf) -> Self {
        self.holder = Some(binary);
        self
    }

    /// 存 statusLine 資料的目錄（資料目錄下的 statusline/）。
    pub fn statusline_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(|data| data.join("statusline"))
    }

    /// 這個會話最近一次 statusLine 收到的資料（模型、上下文、思考強度、額度、花費）。
    pub fn statusline(&self, id: &str) -> Option<Value> {
        Uuid::parse_str(id).ok()?;
        let text =
            std::fs::read_to_string(self.statusline_dir()?.join(format!("{id}.json"))).ok()?;
        let mut value: Value = serde_json::from_str(&text).ok()?;
        for cli in crate::harness::cli::CLIS {
            cli.normalize_statusline(&mut value);
        }
        Some(value)
    }

    /// hook 命令與團隊協調命令的開頭要用的：Tap-Code 自己的執行檔（見 `server_program`）與資料目錄（絕對路徑）。
    /// 各 CLI 照自己的格式組 hook 命令（`Cli::attach_hooks`）；團隊說明裡的協調命令照收命令的會話用的殼層組
    /// （teams.rs 的 `command_base`），照抄就能跑，不靠 CLI 的環境變數。
    pub(crate) fn hook_server(&self) -> Option<crate::cmdline::Server> {
        let program = server_program()?;
        let data = crate::winpath::strip_verbatim_path(self.root.parent()?.canonicalize().ok()?);
        Some(crate::cmdline::Server::new(&program, &data))
    }

    /// 會話用的是哪一個 CLI（執行中的照它記著的，不然照資料庫）。
    pub(crate) fn agent_of(&self, id: &str) -> Option<String> {
        if let Some(runtime) = self.live_runtime(id) {
            return Some(runtime.info.lock().unwrap().agent.clone());
        }
        self.store.session(id).ok().map(|info| info.agent)
    }

    /// 這次啟動要掛的 Tap-Code hook（`agents::hooks` 的 ID）：設定裡沒關掉、這一版 CLI 也掛得上的。
    fn wanted_hooks(&self, agent: &str, program: &str, cwd: &Path) -> Vec<&'static str> {
        let all = agents::hooks::of(agent);
        if all.is_empty() {
            return Vec::new();
        }
        let off = self.hooks_off(agent);
        let version = all.iter().any(|hook| hook.since.is_some()).then(|| {
            cli_version(
                Path::new(program),
                agents::child_path(Path::new(program), &self.native.search_list()).as_ref(),
                cwd,
            )
        });
        all.iter()
            .filter(|hook| !off.iter().any(|id| id == hook.id))
            .filter(|hook| hook_fits(hook, version.clone().flatten().as_deref()))
            .map(|hook| hook.id)
            .collect()
    }

    /// 設定 → Agent →「Tap-Code 的 hook」關掉的那幾個。
    fn hooks_off(&self, agent: &str) -> Vec<String> {
        let saved = self
            .store
            .setting(&agents::hooks::off_key(agent))
            .ok()
            .flatten();
        agents::hooks::parse_off(agent, saved.as_deref())
    }

    /// 解析 CLI 執行檔：仍可執行的自訂路徑優先，否則照命令找（加進來時寫了絕對路徑就用它），
    /// 再不然取搜尋清單中的第一個。
    pub fn agent(&self, id: &str) -> Result<Agent> {
        let added = self.added_agents();
        let kind = Kind::of(id);
        let name = defs::name_of(id, &added);
        let interrupt = defs::interrupt_of(id, &added);
        if kind == Kind::Shell {
            let program = shell_program();
            return Ok(Agent {
                id: id.into(),
                name,
                kind,
                interrupt,
                added: None,
                available: available(&program),
                executable: program,
                custom: None,
                candidates: Vec::new(),
                effort: None,
                profiles: Vec::new(),
                default_profile: None,
                launch_error: None,
                no_tui: None,
                task_tools: None,
            });
        }
        let entry = added.into_iter().find(|item| item.id == id);
        let command = match (defs::builtin_command(id), &entry) {
            (Some(command), _) => command.to_string(),
            (None, Some(item)) => item.command.clone(),
            (None, None) => bail!("不支持此 CLI"),
        };
        let search = self.native.search_list();
        let custom = self.store.setting(&agents::setting_key(id))?;
        let absolute = Path::new(&command).is_absolute();
        let resolved = custom
            .as_deref()
            .and_then(|path| agents::resolve_executable(Path::new(path)))
            .or_else(|| {
                if absolute {
                    agents::resolve_executable(Path::new(&command))
                } else {
                    agents::find(&command, &search)
                }
            });
        // 解不開的配置（credential.key 換過了）：設定頁照樣打得開、寫明原因，重新填寫保存就好；
        // 啟動時才報錯（見 `spawn`）。
        let (profiles, launch_error) = match self.profiles(id) {
            Ok(profiles) => (Some(profiles), None),
            Err(error) => (None, Some(error.to_string())),
        };
        Ok(Agent {
            id: id.into(),
            name,
            kind,
            interrupt,
            added: entry,
            available: resolved.is_some(),
            executable: resolved.map_or_else(
                || command.clone(),
                |path| path.to_string_lossy().into_owned(),
            ),
            custom,
            candidates: if absolute {
                Vec::new()
            } else {
                agents::candidates(&command, &search)
            },
            effort: kind
                .cli()
                .filter(|cli| cli.effort_setting())
                .and(profiles.as_ref())
                .and_then(|profiles| profiles.pick(None).effort.clone()),
            default_profile: profiles.as_ref().map(|profiles| profiles.default.clone()),
            profiles: profiles
                .map(|profiles| {
                    profiles
                        .items
                        .iter()
                        .map(agents::Profile::summary)
                        .collect()
                })
                .unwrap_or_default(),
            launch_error,
            no_tui: self.agent_no_tui(id),
            task_tools: self.agent_task_tools(id),
        })
    }

    /// 所有的 CLI：接好的（harness/ 的 `CLIS`：Claude Code、Codex），接著是設定 → Agent 加進來的，終端放最後。
    pub fn agents(&self) -> Result<Vec<Agent>> {
        let added = self.added_agents();
        crate::harness::cli::CLIS
            .iter()
            .map(|cli| cli.id().to_string())
            .chain(added.into_iter().map(|item| item.id))
            .chain(std::iter::once(defs::SHELL.to_string()))
            .map(|id| self.agent(&id))
            .collect()
    }

    /// 在設定 → Agent 加進來的 CLI，照加進來的順序；存著的讀不出來時當成沒有。
    pub fn added_agents(&self) -> Vec<defs::Added> {
        self.store
            .setting(defs::ADDED_KEY)
            .ok()
            .flatten()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    fn save_added(&self, list: &[defs::Added]) -> Result<()> {
        let text = (!list.is_empty())
            .then(|| serde_json::to_string(list))
            .transpose()?;
        self.store.set_setting(defs::ADDED_KEY, text.as_deref())
    }

    /// 設定 → Agent 管得到的 CLI（接好的 Claude Code、Codex，或加進來的）；其他的不收。
    pub fn configurable(&self, id: &str) -> Result<Kind> {
        let kind = Kind::of(id);
        let known = match kind {
            Kind::Cli(_) => true,
            Kind::Shell => false,
            Kind::Terminal => self.added_agents().iter().any(|item| item.id == id),
        };
        if !known {
            bail!("不支持此 CLI");
        }
        Ok(kind)
    }

    /// 加一個 CLI（照範本或自己寫的命令）；傳回它現在的樣子（找不找得到程序）。
    pub fn add_agent(&self, request: &defs::AddRequest) -> Result<Agent> {
        let _gate = self.agents_gate.lock().unwrap();
        let mut list = self.added_agents();
        let fresh = format!("cli-{}", &Uuid::new_v4().simple().to_string()[..8]);
        let item = defs::new_added(request, &list, &fresh)?;
        list.push(item.clone());
        self.save_added(&list)?;
        self.agent(&item.id)
    }

    /// 改加進來的 CLI 的名稱、命令或中斷鍵。新開的會話照新的；正在跑的不受影響。
    pub fn edit_agent(&self, id: &str, request: &defs::AddRequest) -> Result<Agent> {
        let _gate = self.agents_gate.lock().unwrap();
        let mut list = self.added_agents();
        let Some(item) = list.iter_mut().find(|item| item.id == id) else {
            bail!("不支持此 CLI");
        };
        *item = defs::edited(item, request)?;
        self.save_added(&list)?;
        self.agent(id)
    }

    /// 移除加進來的 CLI，連同它的程序路徑與啟動設定。正在跑的會話照樣跑完；之後不能再用它開會話。
    pub fn remove_agent(&self, id: &str) -> Result<()> {
        let _gate = self.agents_gate.lock().unwrap();
        let mut list = self.added_agents();
        let before = list.len();
        list.retain(|item| item.id != id);
        if list.len() == before {
            bail!("只能移除自己加的 CLI");
        }
        self.save_added(&list)?;
        self.store.set_setting(&agents::setting_key(id), None)?;
        self.store
            .set_secret_setting(&agents::launch_key(id), None)?;
        Ok(())
    }

    /// 加 CLI 時列出的範本：這台機器上找不找得到、是不是已經加過了。
    pub fn agent_presets(&self) -> Vec<Value> {
        let added = self.added_agents();
        let search = self.native.search_list();
        defs::PRESETS
            .iter()
            .map(|preset| {
                let mut value = serde_json::to_value(preset).unwrap_or_default();
                value["installed"] = Value::from(agents::find(preset.command, &search).is_some());
                value["added"] = Value::from(added.iter().any(|item| item.id == preset.id));
                value
            })
            .collect()
    }

    /// 新會話預設的思考強度（有這個設定的 CLI，Claude Code；None 是跟著 CLI 自己的預設）：寫在預設的那一組
    /// 配置裡。只管之後開的新會話，正在跑的不必重新連接。
    pub fn set_effort(&self, id: &str, effort: Option<&str>) -> Result<Agent> {
        let Some(cli) = Kind::of(id).cli().filter(|cli| cli.effort_setting()) else {
            bail!("该 CLI 不支持设置新会话的思考强度");
        };
        cli.check_profile(effort, None)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        let default = profiles.default.clone();
        if let Some(item) = profiles.items.iter_mut().find(|item| item.id == default) {
            item.effort = effort.map(str::to_string);
        }
        self.save_profiles(id, &profiles)?;
        self.agent(id)
    }

    /// 讀取 CLI 的「非 TUI 模式」開關（Codex、Claude Code、Antigravity 預設開啟；不支援的為 None）。
    pub fn agent_no_tui(&self, id: &str) -> Option<bool> {
        if !Kind::of(id).cli().is_some_and(|cli| cli.supports_no_tui()) {
            return None;
        }
        let raw = self.store.setting(&agents::no_tui_key(id)).ok().flatten();
        Some(!matches!(
            raw.as_deref().map(str::trim),
            Some("false") | Some("0")
        ))
    }

    /// 設定 CLI 的「非 TUI 模式」開關；修改後標記執行中會話可重新連接以套用。
    pub fn set_no_tui(&self, id: &str, enabled: bool) -> Result<Agent> {
        if !Kind::of(id).cli().is_some_and(|cli| cli.supports_no_tui()) {
            bail!("该 CLI 不支持切换非 TUI 模式");
        }
        self.store.set_setting(
            &agents::no_tui_key(id),
            Some(if enabled { "true" } else { "false" }),
        )?;
        self.config_changed(id);
        self.agent(id)
    }

    /// 讀取 CLI 的「任务清单」開關（Claude Code、Codex 預設關閉；不支援的為 None）。
    pub fn agent_task_tools(&self, id: &str) -> Option<bool> {
        if !Kind::of(id)
            .cli()
            .is_some_and(|cli| cli.supports_task_tools())
        {
            return None;
        }
        let raw = self
            .store
            .setting(&agents::task_tools_key(id))
            .ok()
            .flatten();
        Some(matches!(
            raw.as_deref().map(str::trim),
            Some("true") | Some("1")
        ))
    }

    /// 設定 CLI 的「任务清单」開關；修改後標記執行中會話可重新連接以套用。
    pub fn set_task_tools(&self, id: &str, enabled: bool) -> Result<Agent> {
        if !Kind::of(id)
            .cli()
            .is_some_and(|cli| cli.supports_task_tools())
        {
            bail!("该 CLI 不支持切换任务清单");
        }
        self.store.set_setting(
            &agents::task_tools_key(id),
            Some(if enabled { "true" } else { "false" }),
        )?;
        self.config_changed(id);
        self.agent(id)
    }

    /// 設定 → Agent →「Tap-Code 的 hook」：每一個做什麼、開沒開、本機這一版掛不掛得上（`supported`，問不出
    /// 版本是 null）、Codex 信任了沒有（照它 config.toml 的 `hooks.state`；Claude Code 不用信任，是 null）。
    pub fn agent_hooks(&self, id: &str) -> Result<Value> {
        let all = agents::hooks::of(id);
        if all.is_empty() {
            bail!("这个 CLI 没有 Tap-Code 的 hook");
        }
        let agent = self.agent(id)?;
        let version = agent
            .available
            .then(|| {
                let program = Path::new(&agent.executable);
                let home = self
                    .native
                    .home
                    .clone()
                    .filter(|p| p.is_dir())
                    .unwrap_or_else(std::env::temp_dir);
                cli_version(
                    program,
                    agents::child_path(program, &self.native.search_list()).as_ref(),
                    &home,
                )
            })
            .flatten();
        let off = self.hooks_off(id);
        // 要 CLI 先信任的（Codex 照它 config.toml 的 `hooks.state`）；不用信任的是 None。
        let trusted = Kind::of(id)
            .cli()
            .and_then(|cli| cli.trusted_hooks(&self.native));
        let hooks = all
            .iter()
            .map(|hook| {
                let mut value = serde_json::to_value(hook).unwrap_or_default();
                value["enabled"] = Value::from(!off.iter().any(|item| item == hook.id));
                value["supported"] =
                    serde_json::to_value(agents::hooks::supported(hook, version.as_deref()))
                        .unwrap_or_default();
                value["trusted"] = match &trusted {
                    Some(events) => Value::from(
                        hook.trust_key
                            .is_some_and(|key| events.iter().any(|event| event == key)),
                    ),
                    None => Value::Null,
                };
                value
            })
            .collect::<Vec<_>>();
        Ok(serde_json::json!({ "version": version, "hooks": hooks }))
    }

    /// 開關一個 Tap-Code 的 hook：之後新開、重新連接的會話照新的設定（正在跑的照它啟動時的）。
    pub fn set_agent_hook(&self, id: &str, hook: &str, enabled: bool) -> Result<Value> {
        if !agents::hooks::of(id).iter().any(|item| item.id == hook) {
            bail!("没有这个 hook");
        }
        let _gate = self.agents_gate.lock().unwrap();
        let mut off = self.hooks_off(id);
        off.retain(|item| item != hook);
        if !enabled {
            off.push(hook.to_string());
        }
        let text = (!off.is_empty())
            .then(|| serde_json::to_string(&off))
            .transpose()?;
        self.store
            .set_setting(&agents::hooks::off_key(id), text.as_deref())?;
        drop(_gate);
        self.agent_hooks(id)
    }

    /// 設定或清除（`None`）CLI 的自訂執行檔路徑。正在跑的會話要重新連接才換。
    pub fn set_executable(&self, id: &str, executable: Option<&str>) -> Result<Agent> {
        self.configurable(id)?;
        let executable = executable.map(agents::validate).transpose()?;
        self.store
            .set_setting(&agents::setting_key(id), executable.as_deref())?;
        self.config_changed(id);
        self.agent(id)
    }

    /// 這個 CLI 的幾組配置（設定 → Agent）。還沒有時把舊版的那一份啟動設定（與 Claude Code 新會話的
    /// 思考強度）當成「默认」那一組；終端沒有，給一組空的。存著的解不開時報錯。
    pub fn profiles(&self, id: &str) -> Result<agents::Profiles> {
        if !Kind::of(id).configurable() {
            return Ok(agents::Profiles::migrated(Default::default(), None));
        }
        let saved = self
            .store
            .secret_setting(&agents::profiles_key(id))
            .context(
                "解不开保存的 Agent 设置（credential.key 换过了？），到「设置 → Agent」重新保存",
            )?;
        if let Some(text) = saved {
            let profiles: agents::Profiles = serde_json::from_str(&text)
                .context("保存的 Agent 设置已损坏，到「设置 → Agent」重新保存")?;
            if !profiles.items.is_empty() {
                return Ok(profiles);
            }
        }
        let launch = match self.store.secret_setting(&agents::launch_key(id)).context(
            "解不开保存的 Agent 设置（credential.key 换过了？），到「设置 → Agent」重新保存",
        )? {
            Some(text) => serde_json::from_str(&text)
                .context("保存的 Agent 设置已损坏，到「设置 → Agent」重新保存")?,
            None => agents::LaunchConfig::default(),
        };
        let effort = match Kind::of(id).cli() {
            Some(cli) if cli.effort_setting() => self.store.setting(&agents::effort_key(id))?,
            _ => None,
        };
        Ok(agents::Profiles::migrated(launch, effort))
    }

    /// 存下幾組配置（加密），舊版的那一份不再用。正在跑的會話照現在的設定標出還在用舊的。
    fn save_profiles(&self, id: &str, profiles: &agents::Profiles) -> Result<()> {
        self.store_profiles(id, profiles)?;
        self.config_changed(id);
        Ok(())
    }

    /// 只寫下配置，不比對正在跑的會話（只換了預設用哪一組時：各組的內容都沒變）。
    fn store_profiles(&self, id: &str, profiles: &agents::Profiles) -> Result<()> {
        let text = serde_json::to_string(profiles)?;
        self.store
            .set_secret_setting(&agents::profiles_key(id), Some(&text))?;
        self.store
            .set_secret_setting(&agents::launch_key(id), None)?;
        self.store.set_setting(&agents::effort_key(id), None)?;
        Ok(())
    }

    /// 編輯用：一組配置的全部內容（含環境變數的值）。
    pub fn profile(&self, id: &str, profile: &str) -> Result<agents::Profile> {
        self.configurable(id)?;
        let profiles = self.profiles(id)?;
        if !profiles.has(profile) {
            bail!("没有这组配置");
        }
        Ok(profiles.pick(Some(profile)).clone())
    }

    /// 新增一組配置（ID 由這裡給）；傳回新的 ID 與更新後的 CLI。
    pub fn add_profile(&self, id: &str, profile: agents::Profile) -> Result<(String, Agent)> {
        self.configurable(id)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        if profiles.items.len() >= agents::PROFILE_LIMIT {
            bail!("一个 CLI 最多 {} 组配置", agents::PROFILE_LIMIT);
        }
        let fresh = format!("p-{}", &Uuid::new_v4().simple().to_string()[..8]);
        let profile = agents::validate_profile(
            id,
            agents::Profile {
                id: fresh.clone(),
                ..profile
            },
        )?;
        if let Some(ref account_id) = profile.account_id {
            if self.store.agent_account(id, account_id)?.is_none() {
                bail!("所选账号不存在");
            }
        }
        profiles.items.push(profile);
        self.save_profiles(id, &profiles)?;
        Ok((fresh, self.agent(id)?))
    }

    /// 改一組配置（整份換掉）。改了環境變數或啟動參數，用它的執行中會話要重新連接才生效。
    pub fn update_profile(&self, id: &str, profile: agents::Profile) -> Result<Agent> {
        self.configurable(id)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        let checked = agents::validate_profile(id, profile)?;
        if let Some(ref account_id) = checked.account_id {
            if self.store.agent_account(id, account_id)?.is_none() {
                bail!("所选账号不存在");
            }
        }
        let Some(item) = profiles.items.iter_mut().find(|item| item.id == checked.id) else {
            bail!("没有这组配置");
        };
        *item = checked;
        self.save_profiles(id, &profiles)?;
        self.agent(id)
    }

    /// 刪除某停放帳號後，將曾綁定此帳號的配置退回未綁定（沿用目前登入）。
    pub fn clear_profile_account(&self, id: &str, account_id: &str) -> Result<()> {
        if !Kind::of(id).configurable() {
            return Ok(());
        }
        let _gate = self.agents_gate.lock().unwrap();
        let Ok(mut profiles) = self.profiles(id) else {
            return Ok(());
        };
        let mut changed = false;
        for item in &mut profiles.items {
            if item.account_id.as_deref() == Some(account_id) {
                item.account_id = None;
                changed = true;
            }
        }
        if changed {
            self.save_profiles(id, &profiles)?;
        }
        Ok(())
    }

    /// 是否仍有指定 CLI 的執行中會話使用給定的獨立設定檔目錄（供刪除帳號保護檢查）。
    pub fn has_running_profile_session(&self, agent: &str, profile_dir: &Path) -> bool {
        let runtimes: Vec<Arc<Runtime>> = self.live.lock().unwrap().values().cloned().collect();
        for runtime in runtimes {
            let info = runtime.info.lock().unwrap();
            if info.parent.is_none()
                && info.agent == agent
                && info.status == "running"
                && runtime.profile_dir.as_deref() == Some(profile_dir)
            {
                return true;
            }
        }
        false
    }

    /// 是否仍有指定 CLI 的執行中會話（含團隊成員；不含已結束的會話與附屬終端）。
    pub fn has_running_agent(&self, agent: &str) -> bool {
        let runtimes: Vec<Arc<Runtime>> = self.live.lock().unwrap().values().cloned().collect();
        for runtime in runtimes {
            let info = runtime.info.lock().unwrap();
            if info.parent.is_none() && info.agent == agent && info.status == "running" {
                return true;
            }
        }
        self.store
            .sessions()
            .unwrap_or_default()
            .into_iter()
            .any(|info| {
                info.parent.is_none()
                    && info.agent == agent
                    && info.status == "running"
                    && self.live_runtime(&info.id).is_none()
            })
    }

    /// 刪掉一組配置（至少留一組）；刪的是預設的就換成第一組。用它的會話恢復、重新連接時改用預設的。
    pub fn delete_profile(&self, id: &str, profile: &str) -> Result<Agent> {
        self.configurable(id)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        if !profiles.has(profile) {
            bail!("没有这组配置");
        }
        if profiles.items.len() == 1 {
            bail!("至少要留一组配置");
        }
        profiles.items.retain(|item| item.id != profile);
        if profiles.default == profile {
            profiles.default = profiles.items[0].id.clone();
        }
        self.save_profiles(id, &profiles)?;
        self.agent(id)
    }

    /// 換預設的那一組（新會話、沒指定的照它）。
    pub fn set_default_profile(&self, id: &str, profile: &str) -> Result<Agent> {
        self.set_default_profile_checked(id, profile, None)?;
        self.agent(id)
    }

    pub(crate) fn set_account_switch_profile(
        &self,
        id: &str,
        profile: &str,
        account: &str,
    ) -> Result<()> {
        self.set_default_profile_checked(id, profile, Some(account))
    }

    fn set_default_profile_checked(
        &self,
        id: &str,
        profile: &str,
        account: Option<&str>,
    ) -> Result<()> {
        self.configurable(id)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        if !profiles.has(profile) {
            bail!("没有这组配置");
        }
        if let Some(account) = account {
            if profiles.pick(Some(profile)).account_id.as_deref() != Some(account) {
                bail!("配置绑定的账号已变化");
            }
        }
        // 沒記下配置的舊會話（多組配置之前開的）照預設的那一組算：先固定成原本的預設，之後別的設定改了
        // （`config_changed`）也照它比對，不會被當成還在用舊的、重新連接時換到新的預設。
        let previous = profiles.pick(None).id.clone();
        for runtime in self.live_runtimes() {
            let pinned = {
                let mut info = runtime.info.lock().unwrap();
                if info.agent != id || info.profile.is_some() || info.status != "running" {
                    continue;
                }
                info.profile = Some(previous.clone());
                info.clone()
            };
            self.store.save_session(&pinned)?;
            runtime.touch();
        }
        profiles.default = profile.to_string();
        // 只換新會話預設用哪一組（「使用此配置」）：各組的內容沒變，正在跑的會話照它開的那一組，不標成還在用
        // 舊的；要一起換的由頁面另外送 `apply_profile`。
        if account.is_some() {
            // 一次寫入預設配置，避免清理舊鍵出錯後把已保存的預設回報成失敗。
            let text = serde_json::to_string(&profiles)?;
            self.store
                .set_secret_setting(&agents::profiles_key(id), Some(&text))
        } else {
            self.store_profiles(id, &profiles)
        }
    }

    /// 預設那一組的環境變數與啟動參數（舊的 `/agents/{id}/launch`）；終端沒有這一項。
    pub fn launch_config(&self, id: &str) -> Result<agents::LaunchConfig> {
        if !Kind::of(id).configurable() {
            return Ok(Default::default());
        }
        let profiles = self.profiles(id)?;
        let profile = profiles.pick(None);
        Ok(agents::LaunchConfig {
            env: profile.env.clone(),
            args: profile.args.clone(),
        })
    }

    /// 存下預設那一組的環境變數與啟動參數（舊的 `/agents/{id}/launch`）。
    pub fn set_launch(&self, id: &str, config: agents::LaunchConfig) -> Result<Agent> {
        self.configurable(id)?;
        let config = agents::validate_launch(id, config)?;
        let _gate = self.agents_gate.lock().unwrap();
        let mut profiles = self.profiles(id)?;
        let default = profiles.default.clone();
        if let Some(item) = profiles.items.iter_mut().find(|item| item.id == default) {
            item.env = config.env;
            item.args = config.args;
        }
        self.save_profiles(id, &profiles)?;
        self.agent(id)
    }

    /// 已保存的會話清單；仍在記憶體中的會話改用即時狀態。
    /// 附屬終端不在裡面（會話欄、標籤列、搜尋、提醒都看這份），另由 `shells` 依主會話列出。
    pub fn list(&self) -> Result<Vec<Value>> {
        let key_before = (
            self.store.sessions_catalog_revision(),
            self.store.external_data_version(),
        );
        let cached = {
            let guard = self
                .stored_catalog_cache
                .read()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            guard
                .as_ref()
                .filter(|(k, _)| *k == key_before)
                .map(|(_, entries)| Arc::clone(entries))
        };
        let entries = if let Some(cached) = cached {
            cached
        } else {
            let stored = self.store.sessions()?;
            let names = self.store.session_names().unwrap_or_default();
            let topics = self.store.session_topics().unwrap_or_default();
            let pins = self.store.session_pins().unwrap_or_default();
            let hidden = self.store.session_hidden().unwrap_or_default();
            let mut reviews = self.store.session_reviews().unwrap_or_default();
            let mut built = Vec::with_capacity(stored.len());
            for info in stored.into_iter().filter(|info| info.parent.is_none()) {
                let id = info.id.clone();
                let value = stored_entry(
                    &info,
                    names.get(&id).cloned(),
                    topics.get(&id).cloned(),
                    pins.get(&id).copied(),
                    hidden.get(&id).copied(),
                    reviews.remove(&id),
                )?;
                built.push((id, value));
            }
            let arc = Arc::new(built);
            let key_after = (
                self.store.sessions_catalog_revision(),
                self.store.external_data_version(),
            );
            if key_after == key_before {
                *self
                    .stored_catalog_cache
                    .write()
                    .unwrap_or_else(|poisoned| poisoned.into_inner()) =
                    Some((key_before, Arc::clone(&arc)));
            }
            arc
        };
        Ok(entries
            .iter()
            .map(|(id, stored_val)| match self.live_runtime(id) {
                Some(runtime) => runtime.snapshot(),
                None => stored_val.clone(),
            })
            .collect())
    }

    /// 清單裡的一筆（跟 `list` 給的一樣）：只讀這一個會話，不必整份清單讀出來再找。
    /// 附屬終端或不存在的會話是 `None`。
    pub fn entry(&self, id: &str) -> Result<Option<Value>> {
        if let Some(runtime) = self.live_runtime(id) {
            if runtime.info.lock().unwrap().parent.is_some() {
                return Ok(None);
            }
            return Ok(Some(runtime.snapshot()));
        }
        let Ok(info) = self.store.session(id) else {
            return Ok(None);
        };
        if info.parent.is_some() {
            return Ok(None);
        }
        stored_entry(
            &info,
            self.store.session_name(id),
            self.store.session_topic(id),
            self.store.session_pin(id),
            self.store.session_hidden_at(id),
            self.store.session_review(id),
        )
        .map(Some)
    }

    /// 統籌會話等著的那段話排進它的佇列（各方案都做完了，或你按了「现在开始统筹」）：清掉那段話、
    /// 存檔，CLI 空下來就照一般排隊的送出。沒有等著的話傳回 `false`。
    pub fn release_brief(&self, runtime: &Runtime) -> Result<bool> {
        let (brief, saved) = {
            let mut info = runtime.info.lock().unwrap();
            let Some(brief) = info
                .compare
                .as_mut()
                .and_then(|compare| compare.brief.take())
            else {
                return Ok(false);
            };
            (brief, info.clone())
        };
        if let Err(error) = runtime.queue.lock().unwrap().push(&brief, now()) {
            // 排不進去（佇列滿了）：那段話放回去，下次再試。
            if let Some(compare) = runtime.info.lock().unwrap().compare.as_mut() {
                compare.brief = Some(brief);
            }
            return Err(error);
        }
        let _ = self.store.update_session(&saved);
        runtime.touch();
        self.changed.notify_waiters();
        Ok(true)
    }

    /// 「现在开始统筹」：不等各方案做完，現在就把統籌會話等著的那段話排進佇列。
    pub fn start_brief(&self, id: &str) -> Result<()> {
        Uuid::parse_str(id).context("会话不存在")?;
        let runtime = self
            .live
            .lock()
            .unwrap()
            .get(id)
            .cloned()
            .filter(|runtime| runtime.info.lock().unwrap().status == "running")
            .context("会话已经结束")?;
        if !self.release_brief(&runtime)? {
            bail!("统筹已经开始了");
        }
        Ok(())
    }

    /// 改名（空字串或 null 表示取消自訂名稱）。
    /// 會話名稱最多幾字（團隊成員的預設標題也照它截，見 `teams::member_session_name`）。
    pub const NAME_MAX: usize = 100;

    pub fn rename(&self, id: &str, name: Option<&str>) -> Result<()> {
        Uuid::parse_str(id).context("会话不存在")?;
        self.store.session(id).context("会话不存在")?;
        let name = name.map(str::trim).filter(|name| !name.is_empty());
        if name.is_some_and(|name| name.chars().count() > Self::NAME_MAX) {
            bail!("名称最多 {} 个字", Self::NAME_MAX);
        }
        self.store.set_session_name(id, name)?;
        if let Some(runtime) = self.live.lock().unwrap().get(id) {
            *runtime.name.lock().unwrap() = name.map(String::from);
            runtime.touch();
        }
        self.catalog.fetch_add(1, Ordering::Relaxed);
        self.changed.notify_waiters();
        Ok(())
    }

    /// 改一個會話的目標與驗收（在跑的、結束了的都可以）：存檔，在跑的同步改記憶體裡那份，
    /// 通知各頁面。`change` 失敗時什麼都不改。
    pub fn update_review<T>(
        &self,
        id: &str,
        change: impl FnOnce(&mut Review) -> Result<T>,
    ) -> Result<(T, Review)> {
        Uuid::parse_str(id).context("会话不存在")?;
        self.store.session(id).context("会话不存在")?;
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let _guard = self.review_gate.lock().unwrap();
        let mut review = match &runtime {
            Some(runtime) => runtime.review.lock().unwrap().clone(),
            None => self.store.session_review(id),
        }
        .unwrap_or_default();
        let value = change(&mut review)?;
        self.store.set_session_review(id, &review)?;
        // 執行中的會話送它的快照；已結束的只送那一筆（同 `set_topic`）。
        match &runtime {
            Some(runtime) => {
                *runtime.review.lock().unwrap() = (!review.is_empty()).then(|| review.clone());
                runtime.touch();
            }
            None => {
                let _ = self.touched.send(id.to_string());
            }
        }
        self.changed.notify_waiters();
        Ok((value, review))
    }

    /// 會話所在的專案目錄（上傳的檔案放在這裡，CLI 讀得到也不必另外授權）；
    /// 在自己的 worktree 裡工作的會話是 worktree 裡的目錄（見 `work_dir`）。
    pub fn project_path(&self, id: &str) -> Option<PathBuf> {
        self.work_dir(id).ok().flatten()
    }

    /// 會話的工作目錄（CLI 在這裡啟動；改动、提交、终端也在這裡）：在自己的 worktree 裡工作時
    /// 是 worktree 裡對應專案的目錄，否則是專案目錄。會話或專案不存在時是 `None`。
    /// worktree 不見了（不是從 Tap-Code 刪的）時傳回錯誤，不悄悄改用主工作目錄。
    pub fn work_dir(&self, id: &str) -> Result<Option<PathBuf>> {
        if Uuid::parse_str(id).is_err() {
            return Ok(None);
        }
        let info = match self.live.lock().unwrap().get(id) {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(None),
            },
        };
        if let Some(worktree) = info.worktree.filter(crate::worktree::Worktree::live) {
            if !worktree.exists() {
                bail!("这个会话的 worktree 已经不在了：{}", worktree.path);
            }
            return Ok(Some(crate::winpath::strip_verbatim_path(
                info.directory.map_or_else(|| worktree.dir(), PathBuf::from),
            )));
        }
        if let Some(directory) = info.directory {
            return Ok(Some(crate::winpath::strip_verbatim_path(PathBuf::from(
                directory,
            ))));
        }
        Ok(self
            .store
            .projects()?
            .into_iter()
            .find(|project| project.id == info.project_id)
            .map(|project| crate::winpath::strip_verbatim_path(PathBuf::from(project.path))))
    }

    /// 會話對應的專案根目錄（私密寫入 `.env` 用）：忽略使用者切換到子資料夾的 `info.directory`。
    /// 若會話帶有工作樹記錄，工作樹已標記移除或目錄不存在時一律回報 `WorktreeMissing`，絕不退回原專案目錄。
    pub fn secret_env_session(&self, id: &str) -> Result<crate::secret_env::SessionLookup> {
        if Uuid::parse_str(id).is_err() {
            return Ok(crate::secret_env::SessionLookup::NotFound);
        }
        let (info, running) = match self.live.lock().unwrap().get(id) {
            Some(runtime) => {
                let info = runtime.info.lock().unwrap().clone();
                let is_running = info.status == "running";
                (info, is_running)
            }
            None => match self.store.session(id) {
                Ok(info) => (info, false),
                Err(_) => return Ok(crate::secret_env::SessionLookup::NotFound),
            },
        };
        let base_project = self
            .store
            .projects()?
            .into_iter()
            .find(|project| project.id == info.project_id)
            .map(|project| crate::winpath::strip_verbatim_path(PathBuf::from(project.path)));
        if let Some(worktree) = &info.worktree {
            if !worktree.live() || !worktree.exists() {
                return Ok(crate::secret_env::SessionLookup::WorktreeMissing);
            }
            let wt_root = crate::winpath::strip_verbatim_path(worktree.dir());
            return Ok(crate::secret_env::SessionLookup::Found {
                work_root: wt_root,
                base_project,
                running,
            });
        }
        match base_project {
            Some(root) => Ok(crate::secret_env::SessionLookup::Found {
                work_root: root,
                base_project: None,
                running,
            }),
            None => Ok(crate::secret_env::SessionLookup::NotFound),
        }
    }

    /// 「这台机器」那一頁的程序歸屬：執行中的會話各自的 CLI（終端會話是它的殼層），會話裡另外開的終端
    /// 歸在它的主會話底下（見 resources.rs）。
    pub fn process_owners(&self) -> Vec<crate::resources::Owner> {
        let live = self.live.lock().unwrap();
        let mut owners: Vec<crate::resources::Owner> = Vec::new();
        for runtime in live.values() {
            let info = runtime.info.lock().unwrap();
            let Some(pid) = runtime.pid.filter(|_| info.status == "running") else {
                continue;
            };
            let session = info.parent.clone().unwrap_or_else(|| info.id.clone());
            let root = crate::resources::Root {
                pid,
                terminal: info.parent.is_some(),
            };
            match owners.iter_mut().find(|owner| owner.session == session) {
                Some(owner) => owner.roots.push(root),
                None => owners.push(crate::resources::Owner {
                    session,
                    roots: vec![root],
                }),
            }
        }
        // 主會話的 CLI 排在它的終端前面（頁面上「会话本身」在最前面）。
        for owner in &mut owners {
            owner.roots.sort_by_key(|root| root.terminal);
        }
        owners
    }

    /// 步驟③同步根清單時使用；只給已登記的啟動身分，不以程序歸屬頁的 SID 推斷。
    pub fn memory_guard_roots(&self) -> Vec<crate::memory_guard::targets::RootOffer> {
        use crate::memory_guard::targets::{Root, RootKind, RootOffer};
        self.live
            .lock()
            .unwrap()
            .values()
            .filter_map(|runtime| {
                let info = runtime.info.lock().unwrap();
                if info.status != "running" || runtime.ending.load(Ordering::Relaxed) {
                    return None;
                }
                let owner = info.parent.as_ref().unwrap_or(&info.id).clone();
                let Some(startup) = runtime.guard_root.as_ref().filter(|root| {
                    root.session_id == info.id && Some(root.identity.pid) == runtime.pid
                }) else {
                    return Some(RootOffer::NotifyOnly { session_id: owner });
                };
                let kind = Kind::of(&info.agent);
                let (kind, agent) =
                    if info.parent.is_some() || matches!(kind, Kind::Shell | Kind::Terminal) {
                        (RootKind::Terminal, None)
                    } else if let Some(cli) = kind.cli() {
                        (RootKind::Cli, Some(cli.id().into()))
                    } else {
                        (RootKind::Protected, None)
                    };
                Some(RootOffer::Verified(Root {
                    startup: startup.clone(),
                    owner_session_id: owner,
                    kind,
                    agent,
                    version: runtime.guard_version.clone(),
                }))
            })
            .collect()
    }

    /// 收掉已結束的會話留下的程式（見 resources.rs 的 `reap`）。這個後端看著結束或刪掉的，結束滿
    /// `REAP_AFTER` 才收；之前就結束的照資料庫裡的狀態。資料庫裡沒有、也不是這裡刪掉的（別的
    /// Tap-Code 開的）不碰；資料庫裡還是執行中的（後端剛啟動、還沒接回來）也不碰。
    pub fn reap_leftovers(&self) -> usize {
        let owners = self.process_owners();
        let ended = self.ended.lock().unwrap().clone();
        crate::resources::resources().reap(
            &owners,
            |id| {
                reap_due(ended.get(id).map(|at| at.elapsed()), || {
                    self.store.session(id).ok().map(|info| info.status)
                })
            },
            |id| self.store.session(id).ok().and_then(|info| info.parent),
        )
    }

    /// 剛結束、還沒滿 `REAP_AFTER` 的會話裡，最早結束的那一個還要等多久（沒有就是 None）。
    pub fn next_reap(&self) -> Option<std::time::Duration> {
        next_reap(self.ended.lock().unwrap().values().map(|at| at.elapsed()))
    }

    /// CLI 這一刻是否空著：排隊的訊息要等它空下來才送。只讀 CLI 自己的紀錄，
    /// 判斷不出來時回 `Unknown`（不送）。
    pub fn cli_state(&self, runtime: &Runtime) -> CliState {
        self.cli_view(runtime).0
    }

    /// 後端替你停下 CLI 這一輪（團隊頁的「停止」、拒絕之後停不下來的 CLI）：照 CLI 外掛的中斷鍵
    /// （`Cli::interrupt`，Claude Code、Codex 是 Esc；終端與一般命令列程式是 Ctrl+C），只在 CLI 正在做或
    /// 停下來等你時按（見 `interrupts`）。這一刻讀不出狀態時照每秒觀察記下的那一次。傳回有沒有按。
    pub fn interrupt_turn(&self, runtime: &Runtime) -> Result<bool> {
        let state = match self.cli_state(runtime) {
            CliState::Unknown => runtime
                .cli
                .lock()
                .unwrap()
                .map_or(CliState::Unknown, |(state, _)| state),
            state => state,
        };
        if !interrupts(state) {
            return Ok(false);
        }
        let agent = runtime.info.lock().unwrap().agent.clone();
        runtime.press_interrupt(defs::interrupt_of(&agent, &self.added_agents()))?;
        Ok(true)
    }

    /// CLI 這一刻的狀態與細節（等幾個子代理、只剩背景命令在跑）：照它的紀錄外掛看（見 `Harness::state`）。
    pub fn cli_view(&self, runtime: &Runtime) -> (CliState, CliDetail) {
        let info = runtime.info.lock().unwrap().clone();
        let Some(pid) = runtime.pid.filter(|_| info.status == "running") else {
            return (CliState::Unknown, CliDetail::default());
        };
        // 終端與其他 CLI 看不出忙閒。
        let Some(harness) = self.native.harness(&info.agent) else {
            return (CliState::Unknown, CliDetail::default());
        };
        let (mut state, mut detail) = harness.state(&mut Checker {
            manager: self,
            runtime,
            info: &info,
            pid,
        });
        // 模型可接收輸入不代表整個會話已完成；所有 CLI 的背景命令都維持工作中，仍可接收排隊輸入。
        if state == CliState::Idle
            && (detail.shells || !runtime.step.lock().unwrap().tasks.is_empty())
        {
            detail.shells = true;
            state = CliState::Background;
        }
        (state, detail)
    }

    /// 這段對話（`conversation`，CLI 程序登記裡現在的那一段）是不是停下來等子代理：看對話紀錄的
    /// 檔尾（見 `Harness::paused`）。紀錄檔的位置與上次的結果記在會話上，檔案沒變就不再讀。
    fn paused(
        &self,
        runtime: &Runtime,
        info: &SessionInfo,
        conversation: &str,
    ) -> Option<transcript::Paused> {
        let harness = self.native.harness(&info.agent)?;
        let cached = {
            let extra = runtime.cli_extra.lock().unwrap();
            (extra.check.conversation.as_deref() == Some(conversation))
                .then(|| extra.check.path.clone())
                .flatten()
        };
        let path = match cached {
            Some(path) => path,
            None => {
                let project = crate::worktree::cli_dir(info, &self.store.projects().ok()?);
                harness.find(conversation, project.as_deref())?
            }
        };
        let meta = std::fs::metadata(&path).ok()?;
        let (len, modified) = (meta.len(), meta.modified().ok());
        let mut extra = runtime.cli_extra.lock().unwrap();
        let check = &mut extra.check;
        let fresh = check.conversation.as_deref() == Some(conversation)
            && check.path.as_deref() == Some(path.as_path())
            && check.len == len
            && check.modified == modified;
        if !fresh {
            check.paused = harness.paused(&path);
            check.conversation = Some(conversation.to_string());
            check.path = Some(path);
            check.len = len;
            check.modified = modified;
        }
        check.paused
    }

    /// 會話欄第二行的「正在做什麼」：讀對話紀錄檔尾的最新一步（見 `transcript::latest_step`；紀錄怎麼讀
    /// 照 CLI 的紀錄外掛），檔案沒變就沿用上次的；變了推給各頁面（傳回 true）。每秒由佇列的迴圈問一次。
    /// 還沒有對話主題的會話（剛開、第一句話剛寫進紀錄）順便叫主題那邊馬上讀一次，不必等下一輪的 20 秒。
    pub fn observe_step(&self, runtime: &Runtime) -> bool {
        let info = runtime.info.lock().unwrap().clone();
        if info.status != "running" {
            return false;
        }
        let Some(harness) = self.native.harness(&info.agent) else {
            return false;
        };
        let cached = {
            let state = runtime.step.lock().unwrap();
            (state.conversation == info.agent_session_id)
                .then(|| state.path.clone())
                .flatten()
        };
        // 紀錄檔：程序以寫入模式開著的那一份（Codex），不然照綁著的對話找（Claude Code）。
        let open = self
            .native_live(runtime, &info, harness)
            .and_then(|live| live.path);
        let found = match open {
            Some(path) => Some(path),
            None => {
                let Some(conversation) = info.agent_session_id.as_deref() else {
                    return false;
                };
                cached.or_else(|| {
                    let project = self
                        .store
                        .projects()
                        .ok()
                        .and_then(|projects| crate::worktree::cli_dir(&info, &projects));
                    harness.find(conversation, project.as_deref())
                })
            }
        };
        let Some(path) = found else {
            return false;
        };
        let Ok(meta) = std::fs::metadata(&path) else {
            return false;
        };
        let (len, modified) = (meta.len(), meta.modified().ok());
        let mut state = runtime.step.lock().unwrap();
        if state.path.as_deref() == Some(path.as_path())
            && state.len == len
            && state.modified == modified
        {
            // 紀錄沒變：背景命令每 5 秒照程序與最新 statusline 再確認一次還在不在（被取消或結束的不一定立即重寫紀錄）。
            if state.tasks.is_empty() || now().saturating_sub(state.checked) < 5000 {
                return false;
            }
            state.checked = now();
            let statusline = self.statusline(&info.id);
            let tasks = reconcile_statusline_backgrounds(
                harness,
                running_backgrounds(state.tasks.clone(), runtime.pid),
                statusline.as_ref(),
                info.created_at,
            );
            if tasks == state.tasks {
                return false;
            }
            state.tasks = tasks;
            drop(state);
            runtime.touch();
            return true;
        }
        // 摘要裡的路徑照 CLI 的工作目錄縮短（在 worktree 裡的照 worktree）。
        let cwd = self
            .store
            .projects()
            .ok()
            .and_then(|projects| crate::worktree::cli_dir(&info, &projects));
        let mut parser = harness.parser(cwd);
        let step = transcript::latest_step_in(&path, parser.as_mut());
        // 背景跑著的命令：照紀錄找，再照程序與 Antigravity 原生 statusline 確認還在不在。
        let statusline = self.statusline(&info.id);
        let tasks = reconcile_statusline_backgrounds(
            harness,
            running_backgrounds(harness.backgrounds(&path), runtime.pid),
            statusline.as_ref(),
            info.created_at,
        );
        state.conversation = info.agent_session_id.clone();
        state.path = Some(path);
        state.len = len;
        state.modified = modified;
        let changed = state.step != step || state.tasks != tasks;
        state.step = step;
        state.tasks = tasks;
        state.checked = now();
        drop(state);
        if runtime.topic.lock().unwrap().is_none() {
            crate::topics::kick();
        }
        if changed {
            runtime.touch();
        }
        changed
    }

    /// 置頂或取消置頂（各裝置共用，會話欄頂端另列一區）。
    pub fn pin(&self, id: &str, pinned: bool) -> Result<()> {
        self.set_pin(id, pinned)?;
        self.catalog_changed();
        Ok(())
    }

    fn set_pin(&self, id: &str, pinned: bool) -> Result<()> {
        Uuid::parse_str(id).context("会话不存在")?;
        self.store.session(id).context("会话不存在")?;
        let at = pinned.then(now);
        self.store.set_session_pin(id, at)?;
        if let Some(runtime) = self.live.lock().unwrap().get(id) {
            *runtime.pinned.lock().unwrap() = at;
            runtime.touch();
        }
        Ok(())
    }

    /// 隱藏或取消隱藏（各裝置共用）。隱藏的會話不在會話欄、搜尋與提醒裡出現，但紀錄、名稱、
    /// 置頂與輸出回放都留著，取消隱藏就回到原處；CLI 自己的對話也不動，之後仍可從歷史對話接著做。
    /// 仍在執行的會話先結束進程：看不見的會話不該在背後繼續跑（等你回應也沒人看到），
    /// 之後從歷史恢復時也不會有兩個進程同時寫同一段對話。
    pub fn hide(&self, id: &str, hidden: bool) -> Result<()> {
        self.set_hidden(id, hidden)?;
        self.catalog_changed();
        Ok(())
    }

    fn set_hidden(&self, id: &str, hidden: bool) -> Result<()> {
        Uuid::parse_str(id).context("会话不存在")?;
        self.store.session(id).context("会话不存在")?;
        let at = hidden.then(now);
        self.store.set_session_hidden(id, at)?;
        if let Some(runtime) = self.live_runtime(id) {
            *runtime.hidden.lock().unwrap() = at;
            // 與刪除相同：先放開清單與會話鎖再送出結束訊號，進程已經不在時也不算失敗。
            if hidden {
                runtime.ending.store(true, Ordering::Relaxed);
                let killer = runtime
                    .killer
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|k| k.clone_killer());
                if let Some(mut killer) = killer {
                    let _ = killer.kill();
                }
            }
            runtime.touch();
        }
        // 它的附屬終端一起結束並刪除（取消隱藏時不會回來）。
        if hidden && self.remove_shells(id) {
            crate::teams::try_sync_session_teams(self, &self.store);
        }
        Ok(())
    }

    /// 一次處理多個會話（會話欄的「选择多个」）：逐一處理，個別失敗不影響其他的，失敗的附上原因。
    /// 清單只在最後通知一次：各頁面收到一份新清單，而不是每處理一個就整份重送一次。
    pub fn batch(&self, action: BatchAction, ids: &[String]) -> BatchOutcome {
        let mut outcome = BatchOutcome::default();
        let mut handled = std::collections::HashSet::new();
        let mut team_affected = false;
        for id in ids {
            if !handled.insert(id.as_str()) {
                continue;
            }
            let result = match action {
                BatchAction::Hide => self.set_hidden(id, true),
                BatchAction::Unhide => self.set_hidden(id, false),
                BatchAction::Pin => self.set_pin(id, true),
                BatchAction::Unpin => self.set_pin(id, false),
                BatchAction::Delete => self.remove_without_sync(id).map(|affected| {
                    team_affected |= affected;
                }),
                // 已經結束的會話沒有進程可結束，算成功；進程結束後由讀取執行緒通知各頁面。
                BatchAction::Terminate => self
                    .store
                    .session(id)
                    .context("会话不存在")
                    .and_then(|_| self.terminate(id)),
                BatchAction::Restore => self.restore(id).and_then(|restored| {
                    if restored.replaces.as_deref() != Some(id.as_str()) {
                        self.clear_restart_prompt(id)?;
                    }
                    Ok(())
                }),
            };
            match result {
                Ok(()) => outcome.done.push(id.clone()),
                Err(error) => outcome.failed.push(BatchFailure {
                    id: id.clone(),
                    error: error.to_string(),
                }),
            }
        }
        if team_affected {
            crate::teams::try_sync_session_teams(self, &self.store);
        }
        if !outcome.done.is_empty() && action != BatchAction::Terminate {
            self.catalog_changed();
        }
        outcome
    }

    /// 清單本身變了（置頂、隱藏、刪除）：工作區事件改送整份清單。
    fn catalog_changed(&self) {
        self.catalog.fetch_add(1, Ordering::Relaxed);
        self.changed.notify_waiters();
    }

    /// 沿用另一筆執行時不改寫接替關係，只清除被恢復會話的重啟提示。
    fn clear_restart_prompt(&self, id: &str) -> Result<bool> {
        let runtime = self.live_runtime(id);
        let mut info = runtime.as_ref().map(|rt| rt.info.lock().unwrap());
        let updated = self.store.0.lock().unwrap().execute(
            "UPDATE sessions SET data=json_remove(data,'$.interruptedAt')
             WHERE id=?1 AND json_extract(data,'$.status')='interrupted'
               AND json_extract(data,'$.interruptedAt') IS NOT NULL",
            [id],
        )? != 0;
        if updated {
            self.store.bump_sessions_catalog();
            if let Some(info) = info.as_mut().filter(|info| info.status == "interrupted") {
                info.interrupted_at = None;
            }
        }
        Ok(updated)
    }

    /// 新建後一句話都還沒說的會話：刪掉並傳回 `true`；有內容或判斷不出來時不動、傳回 `false`。
    /// 前端在你離開這個會話時呼叫；會話欄的主題可能還沒算出來，所以以紀錄本身為準。
    pub fn discard_if_blank(&self, id: &str) -> Result<bool> {
        if !self.is_blank(id)? {
            return Ok(false);
        }
        self.delete(id)?;
        Ok(true)
    }

    fn is_blank(&self, id: &str) -> Result<bool> {
        if Uuid::parse_str(id).is_err() {
            return Ok(false);
        }
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let info = match &runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(false),
            },
        };
        // 恢復、接續舊對話的本來就有內容；在 worktree 裡的刪掉會話會留下沒人管的 worktree。
        let resumed = info.args.iter().any(|arg| {
            matches!(
                arg.as_str(),
                "-r" | "-c" | "--resume" | "--continue" | "resume" | "fork"
            )
        });
        let Some(harness) = self.native.harness(&info.agent) else {
            return Ok(false);
        };
        if resumed
            || info.replaces.is_some()
            || info.parent.is_some()
            || info
                .worktree
                .as_ref()
                .is_some_and(|worktree| worktree.live())
        {
            return Ok(false);
        }
        if let Some(runtime) = &runtime {
            if !runtime.queue.lock().unwrap().is_empty()
                || matches!(
                    self.cli_state(runtime),
                    CliState::Busy | CliState::Background | CliState::Waiting
                )
            {
                return Ok(false);
            }
        }
        // 一句話都還沒說：照 CLI 的紀錄外掛看（Codex 到第一輪開始才對上紀錄，Claude Code 看紀錄裡有沒有
        // 真正的提問，見 `Harness::blank`）。
        let project = crate::worktree::cli_dir(&info, &self.store.projects()?);
        Ok(harness.blank(info.agent_session_id.as_deref(), project.as_deref())?)
    }

    /// 會話目前對上的紀錄檔與它的紀錄外掛（讀圖片、工作目錄、子代理用；不更新綁定）。
    pub fn record(&self, id: &str) -> Option<(&dyn Harness, PathBuf)> {
        Uuid::parse_str(id).ok()?;
        let info = match self.live.lock().unwrap().get(id) {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => self.store.session(id).ok()?,
        };
        let harness = self.native.harness(&info.agent)?;
        let project = crate::worktree::cli_dir(&info, &self.store.projects().ok()?);
        let path = harness.find(info.agent_session_id.as_deref()?, project.as_deref())?;
        Some((harness, path))
    }

    /// 會話開過的子代理（照 CLI 的紀錄外掛找）；會話不存在、是讀不到紀錄的 CLI 時是 `None`。
    pub fn subagents(&self, id: &str) -> Option<Vec<crate::subagents::Subagent>> {
        let live = self
            .live
            .lock()
            .unwrap()
            .get(id)
            .is_some_and(|runtime| runtime.info.lock().unwrap().status == "running");
        let (harness, path) = self.record(id)?;
        Some(harness.subagents(&path, live))
    }

    pub fn media_record(&self, id: &str, agent: Option<&str>) -> Option<(&dyn Harness, PathBuf)> {
        let (harness, parent) = self.record(id)?;
        let Some(agent) = agent else {
            return Some((harness, parent));
        };
        // Codex 的紀錄目錄由所有會話共用；不可只憑傳入的 thread ID 讀取別的會話。
        let record = harness.subagent_file(&parent, agent)?;
        record.is_file().then_some((harness, record))
    }

    /// 子代理的過程：跟主對話的紀錄一樣的樣子，網頁用同一套畫法預覽。
    pub fn subagent_transcript(
        &self,
        id: &str,
        agent: &str,
        window: Window,
    ) -> Result<Option<Transcript>> {
        let Some((harness, path)) = self.record(id) else {
            return Ok(None);
        };
        let info = match self.live.lock().unwrap().get(id) {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => self.store.session(id)?,
        };
        let project = crate::worktree::cli_dir(&info, &self.store.projects()?);
        let read = harness.subagent(&path, agent, window, project.as_deref());
        let page = match read {
            Ok(page) => page,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(anyhow::Error::new(error).context("读取子代理记录失败")),
        };
        Ok(Some(Transcript {
            parser: self.parser_mark(&info.agent),
            available: true,
            reason: None,
            agent_session_id: None,
            start: page.start,
            cursor: page.cursor,
            size: page.size,
            reset: page.reset,
            more: page.more,
            cli_status: None,
            cli_status_at: None,
            defaults: None,
            rounds_before: page.rounds_before,
            events: page.events,
            written_at: None,
        }))
    }

    /// 要更新對話主題的會話：讀得到紀錄的 CLI（有紀錄外掛的）已對上對話的會話，附上專案目錄與目前的主題。
    pub fn topic_targets(&self) -> Result<Vec<TopicTarget>> {
        let topics = self.store.session_topics().unwrap_or_default();
        let projects = self.store.projects()?;
        let live = self.live.lock().unwrap();
        Ok(self
            .store
            .sessions()?
            .into_iter()
            .map(|stored| match live.get(&stored.id) {
                Some(runtime) => runtime.info.lock().unwrap().clone(),
                None => stored,
            })
            .filter(|info| self.native.harness(&info.agent).is_some())
            .filter_map(|info| {
                Some(TopicTarget {
                    topic: topics.get(&info.id).cloned(),
                    project: crate::worktree::cli_dir(&info, &projects),
                    agent_session_id: info.agent_session_id?,
                    agent: info.agent,
                    id: info.id,
                })
            })
            .collect())
    }

    /// 更新對話主題並通知各頁面。
    pub fn set_topic(&self, id: &str, topic: Option<&str>) -> Result<()> {
        self.store.set_session_topic(id, topic)?;
        // 執行中的會話送它的快照；已結束的只送那一筆。整份清單（幾十 KB）不必每台裝置重送一次。
        match self.live.lock().unwrap().get(id) {
            Some(runtime) => {
                *runtime.topic.lock().unwrap() = topic.map(String::from);
                runtime.touch();
            }
            None => {
                let _ = self.touched.send(id.to_string());
            }
        }
        self.changed.notify_waiters();
        Ok(())
    }

    /// 刪除會話：仍在執行時先結束進程，再移除紀錄與輸出回放。CLI 自己的對話紀錄不動。
    pub fn delete(&self, id: &str) -> Result<()> {
        self.remove(id)?;
        self.catalog_changed();
        Ok(())
    }

    pub(crate) fn is_project_removing(&self, project_id: &str) -> bool {
        self.removing_projects.lock().unwrap().contains(project_id)
    }

    /// 從 Tap-Code 移除一個項目：它的會話（含已隱藏的、被恢復取代的舊紀錄、附屬終端）一起刪掉，
    /// 還在跑的先結束；硬碟上的檔案（包括 worktree）與 CLI 自己的對話紀錄都不動，之後還能從歷史對話
    /// 接著做。單一會話刪除失敗時不中止其餘會話的刪除，僅於全部會話皆已刪除後才移除項目紀錄。
    pub fn remove_project(&self, id: &str) -> std::result::Result<usize, RemoveProjectError> {
        struct RemovingGuard<'a> {
            set: &'a Mutex<HashSet<String>>,
            id: String,
        }
        impl Drop for RemovingGuard<'_> {
            fn drop(&mut self) {
                self.set.lock().unwrap().remove(&self.id);
            }
        }
        self.removing_projects
            .lock()
            .unwrap()
            .insert(id.to_string());
        let _removing = RemovingGuard {
            set: &self.removing_projects,
            id: id.to_string(),
        };

        let wait_start = std::time::Instant::now();
        crate::log_info!("收到移除项目请求（{id}）");

        let mut removed = Vec::new();
        let mut failed = Vec::new();
        let mut team_affected = false;
        let locked_result: std::result::Result<String, (Option<String>, RemoveProjectError)> = {
            // 移除的時候不讓這個項目又開新的會話。持鎖期間不做全量團隊欄位同步，釋放鎖後再按需統一執行一次。
            let _launch = self.launch.lock().unwrap();
            let waited_ms = wait_start.elapsed().as_millis();
            let projects = match self.store.projects() {
                Ok(list) => list,
                Err(error) => {
                    crate::log_warn!(
                        "移除项目失败（{id}，等待锁 {waited_ms} 毫秒）：读取项目列表失败：{error:#}"
                    );
                    return Err(RemoveProjectError::Other(error));
                }
            };
            let Some(project) = projects.into_iter().find(|project| project.id == id) else {
                crate::log_warn!("移除项目失败（{id}，等待锁 {waited_ms} 毫秒）：项目不存在");
                return Err(RemoveProjectError::NotFound);
            };
            let sessions = match self.store.project_sessions(id) {
                Ok(list) => list,
                Err(error) => {
                    crate::log_warn!(
                        "移除项目「{}」（{id}，等待锁 {waited_ms} 毫秒）失败：读取会话列表失败：{error:#}",
                        project.name
                    );
                    return Err(RemoveProjectError::Other(error));
                }
            };
            crate::log_info!(
                "开始移除项目「{}」（{id}）：{} 个会话（等待锁 {waited_ms} 毫秒）",
                project.name,
                sessions.len()
            );
            removed.reserve(sessions.len());
            for session in &sessions {
                self.remove_for_project(session, &mut removed, &mut failed, &mut team_affected);
            }
            // 再核對一次殘留會話（例如刪除期間剛結束重試或未被前輪掃到者），確保全部清空才刪專案。
            match self.store.project_sessions(id) {
                Ok(second_pass) => {
                    for session in second_pass {
                        if !failed.iter().any(|item| item.id == session) {
                            self.remove_for_project(
                                &session,
                                &mut removed,
                                &mut failed,
                                &mut team_affected,
                            );
                        }
                    }
                    match self.store.project_sessions(id) {
                        Ok(remaining) => {
                            for session in remaining {
                                if !failed.iter().any(|item| item.id == session) {
                                    failed.push(ProjectRemoveFailure {
                                        title: self.store.session_label(&session),
                                        id: session,
                                        error: "会话记录未能删除".into(),
                                    });
                                }
                            }
                            if failed.is_empty() {
                                if let Err(error) = self.store.delete_project(id) {
                                    Err((Some(project.name), RemoveProjectError::Other(error)))
                                } else {
                                    Ok(project.name)
                                }
                            } else {
                                Ok(project.name)
                            }
                        }
                        Err(err) => Err((Some(project.name), RemoveProjectError::Other(err))),
                    }
                }
                Err(err) => Err((Some(project.name), RemoveProjectError::Other(err))),
            }
        };

        let project_name = match locked_result {
            Ok(name) => name,
            Err((maybe_name, error)) => {
                if team_affected {
                    crate::teams::try_sync_session_teams(self, &self.store);
                }
                if !removed.is_empty() {
                    self.catalog_changed();
                }
                if let (Some(name), RemoveProjectError::Other(inner)) = (&maybe_name, &error) {
                    crate::log_warn!("移除项目「{name}」（{id}）失败：{inner:#}");
                }
                return Err(error);
            }
        };

        if !failed.is_empty() {
            if team_affected {
                crate::teams::try_sync_session_teams(self, &self.store);
            }
            if !removed.is_empty() {
                self.catalog_changed();
            }
            let incomplete = ProjectRemoveIncomplete {
                project_id: id.to_string(),
                project_name,
                removed,
                failed,
            };
            crate::log_warn!("移除项目失败（{id}）：{}", incomplete.summary_message());
            return Err(RemoveProjectError::Incomplete(incomplete));
        }
        // 它的團隊一起刪掉。放開建立會話的鎖之後才做：要等團隊正在進行的操作做完，
        // 那些操作可能正等著建立會話。全部刪完後若涉及任何團隊或團隊會話，只統一同步一次。
        let forgotten_teams = match crate::teams::forget_project(&self.store, id) {
            Ok(count) => count,
            Err(error) => {
                crate::log_warn!("项目已移除，但它的团队未能删除：{error:#}");
                0
            }
        };
        if team_affected || forgotten_teams > 0 {
            crate::teams::try_sync_session_teams(self, &self.store);
        }
        self.catalog_changed();
        crate::log_info!(
            "已移除项目「{project_name}」（{id}）及 {} 个会话",
            removed.len()
        );
        Ok(removed.len())
    }

    fn format_remove_session_error(error: &anyhow::Error, writing: bool) -> String {
        let raw = error.to_string();
        if raw.chars().next().is_some_and(|ch| ch.is_ascii()) {
            let prefix = if writing {
                "数据库写入失败"
            } else {
                "数据库读取失败"
            };
            format!("{prefix}：{raw}")
        } else {
            raw
        }
    }

    fn remove_for_project(
        &self,
        root_id: &str,
        removed: &mut Vec<String>,
        failed: &mut Vec<ProjectRemoveFailure>,
        team_affected: &mut bool,
    ) {
        let mut queue = std::collections::VecDeque::from([root_id.to_string()]);
        while let Some(id) = queue.pop_front() {
            if removed.iter().any(|done| done == &id) || failed.iter().any(|item| item.id == id) {
                continue;
            }
            match self.store.has_session(&id) {
                Ok(false) => continue,
                Ok(true) => {}
                Err(error) => {
                    failed.push(ProjectRemoveFailure {
                        title: self.store.session_label(&id),
                        id,
                        error: Self::format_remove_session_error(&error, false),
                    });
                    continue;
                }
            }
            let title = self.store.session_label(&id);
            let shells = self.store.companion_ids(&id).unwrap_or_default();
            match self.remove_single_record(&id) {
                Ok(affected) => {
                    *team_affected |= affected;
                    removed.push(id);
                    for shell in shells {
                        queue.push_back(shell);
                    }
                }
                Err(error) => {
                    failed.push(ProjectRemoveFailure {
                        id,
                        title,
                        error: Self::format_remove_session_error(&error, true),
                    });
                }
            }
        }
    }

    fn remove(&self, id: &str) -> Result<()> {
        if self.remove_without_sync(id)? {
            crate::teams::try_sync_session_teams(self, &self.store);
        }
        Ok(())
    }

    pub(super) fn remove_without_sync(&self, id: &str) -> Result<bool> {
        if !self.store.has_session(id)? {
            bail!("会话不存在");
        }
        let mut team_affected = self.remove_single_record(id)?;
        // 它的附屬終端一起結束並刪除。
        team_affected |= self.remove_shells(id);
        Ok(team_affected)
    }

    fn remove_single_record(&self, id: &str) -> Result<bool> {
        let runtime = self.live.lock().unwrap().remove(id);
        let live_has_team = runtime.as_ref().is_some_and(|rt| {
            let info = rt.info.lock().unwrap();
            info.team_id.is_some() || info.team_name.is_some() || info.member_name.is_some()
        });
        let had_team = live_has_team || self.store.session_has_team(id).unwrap_or(false);
        if let Some(runtime) = &runtime {
            runtime.ending.store(true, Ordering::Relaxed);
            runtime.reconnect.lock().unwrap().exited();
            let killer = runtime
                .killer
                .lock()
                .unwrap()
                .as_ref()
                .map(|k| k.clone_killer());
            if let Some(mut killer) = killer {
                let _ = killer.kill();
            }
            let _ = runtime.events.send(Event::Status);
            self.changed.notify_waiters();
        }
        if let Err(error) = self.store.delete_session(id) {
            // 執行中的程序已經發出結束訊號並移出 `live`：即使資料庫刪除失敗仍登記到 `ended`，確保遺留子程序受追蹤收尾。
            if runtime.is_some() {
                mark_ended(&self.ended, id);
            }
            return Err(error);
        }
        // 團隊成員的會話被刪掉：成員改回待啟動，下次收到訊息時重新啟動（見 teams.rs 的 `forget_session`）；
        // 僅於此會話本身是團隊成員或帶有團隊歸屬欄位時回報呼叫端統一同步，避免刪除一般會話與批次刪除反覆全量掃描。
        let was_member = crate::teams::forget_session(&self.store, id);
        // 持回放鎖標記已刪除並移除資料夾：避免結束訊號送出後背景讀取線程同時寫入回放分段或
        // `paste` 檔，與 `remove_dir_all` 交錯導致 ENOTEMPTY 而殘留目錄。非標準 UUID 不碰檔案系統避免路徑越界。
        match runtime {
            Some(runtime) => {
                let _ = runtime.journal.lock().unwrap().discard();
            }
            None if Uuid::parse_str(id).is_ok() => {
                let _ = std::fs::remove_dir_all(self.root.join(id));
            }
            None => {}
        }
        // 資料庫裡沒有了：記下來，它留下的程式照樣收掉。
        mark_ended(&self.ended, id);
        Ok(had_team || was_member)
    }

    /// 讀取會話快照前先釋放清單鎖，避免一個會話的等待擋住其他會話連線。
    pub(crate) fn live_runtime(&self, id: &str) -> Option<Arc<Runtime>> {
        self.live.lock().unwrap().get(id).cloned()
    }

    /// 附屬終端也會受停機影響；只比較畫面實際顯示的數量，不以 PID 或 ID 綁定確認。
    pub(crate) fn lifecycle_sessions(&self) -> (usize, usize) {
        let mut total = 0;
        let mut held = 0;
        for r in self.live_runtimes() {
            if r.info.lock().unwrap().status == "running" {
                total += 1;
                held += usize::from(r.held.lock().unwrap().is_some());
            }
        }
        (total, held)
    }

    /// 後端重啟時會結束的會話（跟快照的 `restartEnds` 同一個算法）：正在執行、沒有保管程序拿著。
    pub(crate) fn restart_ends(&self) -> Vec<String> {
        self.live_runtimes()
            .iter()
            .filter(|r| r.held.lock().unwrap().is_none())
            .filter_map(|r| {
                let info = r.info.lock().unwrap();
                (info.status == "running").then(|| info.id.clone())
            })
            .collect()
    }

    pub fn live_runtimes(&self) -> Vec<Arc<Runtime>> {
        self.live.lock().unwrap().values().cloned().collect()
    }

    fn running_replacement(&self, previous: &str) -> Result<Option<SessionInfo>> {
        let ids = {
            let db = self.store.0.lock().unwrap();
            let mut query = db.prepare(
                "SELECT s.id FROM sessions s WHERE json_valid(s.data)=1
                 AND json_extract(s.data,'$.replaces')=?1 AND json_extract(s.data,'$.status')='running'
                 ORDER BY EXISTS(SELECT 1 FROM team_members m JOIN teams t ON t.id=m.team_id
                                 WHERE m.session_id=s.id AND t.status!='archived') DESC, s.rowid",
            )?;
            let rows = query.query_map([previous], |row| row.get::<_, String>(0))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        // 退出狀態可能寫庫失敗。放開資料庫鎖後再查執行期，避免和退出寫庫的鎖順序相反。
        Ok(ids.iter().find_map(|id| {
            let runtime = self.live_runtime(id)?;
            let info = runtime.info.lock().unwrap();
            (info.status == "running" && info.replaces.as_deref() == Some(previous))
                .then(|| info.clone())
        }))
    }

    fn native_live(
        &self,
        runtime: &Runtime,
        info: &SessionInfo,
        harness: &dyn Harness,
    ) -> Option<crate::harness::Live> {
        let live = runtime
            .pid
            .and_then(|pid| harness.live(pid, info.created_at))
            .or_else(|| {
                self.statusline(&info.id)
                    .and_then(|line| harness.statusline_live(&line, info.created_at))
            });
        if live.is_some() {
            runtime.trust_launch_binding.store(false, Ordering::Release);
        }
        live
    }

    fn running_native_conversation(
        &self,
        agent: &str,
        conversation: &str,
        except: Option<&str>,
    ) -> Option<SessionInfo> {
        let harness = self.native.harness(agent)?;
        let mut found = Vec::new();
        for runtime in self.live_runtimes() {
            let info = runtime.info.lock().unwrap().clone();
            if info.status != "running"
                || info.agent != agent
                || Some(info.id.as_str()) == except
                || info.agent_session_id.as_deref() != Some(conversation)
            {
                continue;
            }
            let current = self
                .native_live(&runtime, &info, harness)
                .and_then(|live| live.conversation);
            let info = runtime.info.lock().unwrap();
            // 停在信任畫面也可能一直不登記。用明確的啟動綁定去重，直到第一次觀察到登記或即時對話。
            if info.status == "running"
                && match current.as_deref() {
                    Some(current) => current == conversation,
                    None => {
                        info.agent_session_id.as_deref() == Some(conversation)
                            && runtime.trust_launch_binding.load(Ordering::Acquire)
                            && !runtime.registered.load(Ordering::Acquire)
                    }
                }
            {
                found.push(info.clone());
            }
        }
        found
            .into_iter()
            .min_by_key(|info| (info.team_id.is_none(), info.created_at, info.id.clone()))
    }

    fn native_conflict(&self, existing: &SessionInfo) -> anyhow::Error {
        let label = self
            .store
            .session_label(&existing.id)
            .unwrap_or_else(|| existing.title.clone());
        NativeConflict(label).into()
    }

    fn replacement_conflict(&self, existing: &SessionInfo) -> anyhow::Error {
        let label = self
            .store
            .session_label(&existing.id)
            .unwrap_or_else(|| existing.title.clone());
        anyhow::anyhow!("此会话已由「{label}」接替，请在该会话中操作")
    }

    pub fn set_context_window(&self, id: &str, window: Option<u64>, apply: bool) -> Result<Value> {
        check_window(window)?;
        let runtime = self.live_runtime(id);
        let mut guard = runtime.as_ref().map(|rt| rt.info.lock().unwrap());
        let mut info = match &guard {
            Some(g) => (**g).clone(),
            None => self.store.session(id)?,
        };
        let reconnect = apply && info.status == "running" && supports_live_window(&info.agent);
        if reconnect {
            drop(guard);
            return Ok(match self.reconnect_window(id, Some(window))? {
                Some(next) => json!({"session":next,"reconnected":true}),
                None => json!({"session":info,"pendingReconnect":true}),
            });
        }
        if apply {
            set_window_args(&info.agent, &mut info.args, window);
        }
        info.context_window = window;
        anyhow::ensure!(self.store.update_session(&info)?, "会话不存在");
        if let Some(g) = guard.as_mut() {
            **g = info.clone();
        }
        drop(guard);
        self.catalog_changed();
        Ok(json!({"session":info,"reconnected":false}))
    }
    pub fn create(&self, request: Launch) -> Result<SessionInfo> {
        self.create_with_options(request, LaunchOptions::default())
    }

    /// 處理來自 HTTP `POST /sessions` 的建立請求：若舊版用戶端帶著快取中已刪除或屬於已移除專案的 `replaces`，
    /// 在鎖內先清空過期的 `replaces`，所屬專案正在移除時拒絕。若同一段原生對話已在執行，直接沿用。
    pub fn create_from_http(&self, request: Launch) -> Result<SessionInfo> {
        self.launch_with_window(request, None)
    }
    pub fn launch_with_window(
        &self,
        mut request: Launch,
        window: Option<u64>,
    ) -> Result<SessionInfo> {
        let context_window = window.or_else(|| window_arg(&request.agent, &request.args));
        check_window(context_window)?;
        if window.is_some() {
            set_window_args(&request.agent, &mut request.args, window);
        }

        self.create_with_options(
            request,
            LaunchOptions {
                context_window: context_window.map(Some),
                from_http: true,
                reuse_native: true,
                ..LaunchOptions::default()
            },
        )
    }

    /// 建立會話並附加額外環境變數（團隊成員會話注入 `TAP_CODE_TEAM_ID`、`TAP_CODE_TEAM_ROLE`，另帶
    /// `TAP_CODE_DATA_DIR` 與 `TAP_CODE_SERVER`）。
    pub fn create_with_env(
        &self,
        request: Launch,
        extra_env: Vec<(String, String)>,
    ) -> Result<SessionInfo> {
        self.create_with_options(
            request,
            LaunchOptions {
                extra_env,
                ..LaunchOptions::default()
            },
        )
    }

    /// 建立團隊成員會話，並在寫入首筆紀錄與送出快照前即帶上所屬團隊與成員名稱。
    pub fn create_team_session(
        &self,
        request: Launch,
        extra_env: Vec<(String, String)>,
        team: crate::teams::SessionTeam,
    ) -> Result<SessionInfo> {
        self.create_team_session_with_window(request, extra_env, team, None)
    }

    pub fn create_team_session_with_window(
        &self,
        mut request: Launch,
        extra_env: Vec<(String, String)>,
        team: crate::teams::SessionTeam,
        window: Option<u64>,
    ) -> Result<SessionInfo> {
        let context_window = window.or_else(|| window_arg(&request.agent, &request.args));
        check_window(context_window)?;
        if window.is_some() {
            set_window_args(&request.agent, &mut request.args, window);
        }
        self.create_with_options(
            request,
            LaunchOptions {
                context_window: context_window.map(Some),
                extra_env,
                initial_team: Some(team),
                ..LaunchOptions::default()
            },
        )
    }

    pub(crate) fn handoff_launch_has_space(&self) -> bool {
        occupied(&self.live.lock().unwrap(), None) < SESSION_LIMIT
    }

    /// 候任席的 ID 在 SQLite 登記之後才啟動，重啟可核對同一程序與會話。
    #[cfg(test)]
    pub(crate) fn create_handoff_candidate(
        &self,
        request: Launch,
        directory: PathBuf,
        extra_env: Vec<(String, String)>,
        id: String,
        team: Option<crate::teams::SessionTeam>,
    ) -> Result<SessionInfo> {
        self.create_handoff_candidate_with_window(request, directory, extra_env, id, team, None)
    }

    pub(crate) fn create_handoff_candidate_with_window(
        &self,
        mut request: Launch,
        directory: PathBuf,
        extra_env: Vec<(String, String)>,
        id: String,
        team: Option<crate::teams::SessionTeam>,
        window: Option<u64>,
    ) -> Result<SessionInfo> {
        Uuid::parse_str(&id)?;
        let context_window = window.or_else(|| window_arg(&request.agent, &request.args));
        check_window(context_window)?;
        if window.is_some() {
            set_window_args(&request.agent, &mut request.args, window);
        }
        self.create_with_options(
            request,
            LaunchOptions {
                context_window: context_window.map(Some),
                directory: Some(directory),
                extra_env,
                reserved_id: Some(id),
                initial_team: team,
                ..LaunchOptions::default()
            },
        )
    }

    /// 撤回尚未被團隊採用的回程接替。等待程序真正退出才斷開連結，避免重開同一原生對話。
    /// 保留候任紀錄；已採用的會話仍是原席的同一對話接替。
    pub(crate) fn detach_unadopted_handoff_replacement(&self, id: &str) -> Result<bool> {
        let runtime = self.live_runtime(id);
        let mut info = runtime.as_ref().map(|rt| rt.info.lock().unwrap());
        let db = self.store.0.lock().unwrap();
        let old: Option<(bool, Option<String>, bool)> = db
            .query_row(
                "SELECT json_extract(data,'$.status')='running', json_extract(data,'$.replaces'),
                    EXISTS(SELECT 1 FROM team_members WHERE session_id=?1)
             FROM sessions WHERE id=?1",
                [id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()?;
        let Some((running, Some(_), false)) = old else {
            return Ok(true);
        };
        if running || info.as_ref().is_some_and(|info| info.status == "running") {
            return Ok(false);
        }
        db.execute(
            "UPDATE sessions SET data=json_remove(data,'$.replaces','$.teamId','$.teamName','$.memberName') WHERE id=?1",
            [id],
        )?;
        self.store.bump_sessions_catalog();
        if let Some(info) = info.as_mut() {
            info.replaces = None;
            info.team_id = None;
            info.team_name = None;
            info.member_name = None;
        }
        drop(db);
        drop(info);
        if let Some(rt) = runtime {
            rt.touch();
        }
        self.catalog_changed();
        Ok(true)
    }

    /// 同步多筆會話的團隊歸屬欄位（同時更新記憶體執行期快照與 SQLite，並推送異動通知）。
    pub(crate) fn apply_session_team_updates(
        &self,
        updates: &[(String, Option<crate::teams::SessionTeam>)],
    ) -> Result<()> {
        if updates.is_empty() {
            return Ok(());
        }
        let mut changed = false;
        for (id, team) in updates {
            let runtime = self.live_runtime(id);
            let mut info = runtime.as_ref().map(|rt| rt.info.lock().unwrap());
            let db = self.store.0.lock().unwrap();
            let updated = match team.as_ref() {
                Some(t) => db.execute(
                    "UPDATE sessions SET data = json_set(data, '$.teamId', ?2, '$.teamName', ?3, '$.memberName', ?4)
                     WHERE id = ?1 AND json_valid(data) = 1
                       AND (json_extract(data, '$.teamId') IS NOT ?2
                            OR json_extract(data, '$.teamName') IS NOT ?3
                            OR json_extract(data, '$.memberName') IS NOT ?4)",
                    rusqlite::params![id, t.team_id, t.team_name, t.member_name],
                )?,
                None => db.execute(
                    "UPDATE sessions SET data = json_remove(data, '$.teamId', '$.teamName', '$.memberName')
                     WHERE id = ?1 AND json_valid(data) = 1
                       AND (json_type(data, '$.teamId') IS NOT NULL
                            OR json_type(data, '$.teamName') IS NOT NULL
                            OR json_type(data, '$.memberName') IS NOT NULL)",
                    rusqlite::params![id],
                )?,
            };
            let mut mem_changed = false;
            if let Some(info) = info.as_mut() {
                let (ntid, ntname, nmname) = match team {
                    Some(t) => (
                        Some(t.team_id.clone()),
                        Some(t.team_name.clone()),
                        Some(t.member_name.clone()),
                    ),
                    None => (None, None, None),
                };
                if info.team_id != ntid || info.team_name != ntname || info.member_name != nmname {
                    info.team_id = ntid;
                    info.team_name = ntname;
                    info.member_name = nmname;
                    mem_changed = true;
                }
            }
            drop(db);
            drop(info);
            if updated > 0 {
                self.store.bump_sessions_catalog();
            }
            if updated > 0 || mem_changed {
                changed = true;
                if let Some(rt) = runtime {
                    rt.touch();
                }
            }
        }
        if changed {
            self.catalog_changed();
        }
        Ok(())
    }

    fn create_with_options(&self, request: Launch, options: LaunchOptions) -> Result<SessionInfo> {
        Ok(self
            .create_in_phase(request, options)?
            .expect("啟動階段必須傳回會話"))
    }

    /// 建立新 worktree 前的快速預檢：明顯無效的請求（專案不存在或正在移除、CLI 不支援或未安裝、參數超限、
    /// 連線數已滿等）在執行可能耗時 120 秒的初始化命令前立即拒絕。
    /// 回傳 `Ok(true)` 表示應在鎖外先建立 worktree；`Ok(false)` 表示已有執行中的接替會話，交由鎖內直接沿用。
    fn preflight_new_worktree_launch(
        &self,
        request: &Launch,
        options: &LaunchOptions,
    ) -> Result<bool> {
        if self.is_project_removing(&request.project_id) {
            bail!("所属项目正在移除");
        }
        let existing_projects = self.store.projects()?;
        let ensure_project_usable = |project_id: &str| -> Result<()> {
            if self.is_project_removing(project_id) {
                bail!("所属项目正在移除");
            }
            if !existing_projects
                .iter()
                .any(|project| project.id == project_id)
            {
                bail!("项目不存在");
            }
            Ok(())
        };
        ensure_project_usable(&request.project_id)?;
        let project = existing_projects
            .iter()
            .find(|project| project.id == request.project_id)
            .context("项目不存在")?;

        if let Some(previous) = request.replaces.as_deref() {
            if !self.store.has_session(previous)? {
                if !options.from_http {
                    bail!("会话已删除");
                }
            } else {
                if let Ok(prev_info) = self.store.session(previous) {
                    if self.is_project_removing(&prev_info.project_id) {
                        bail!("所属项目正在移除");
                    }
                    if !existing_projects
                        .iter()
                        .any(|p| p.id == prev_info.project_id)
                        && !options.from_http
                    {
                        bail!("项目不存在");
                    }
                }
                let reserved: Option<String> = self
                    .store
                    .0
                    .lock()
                    .unwrap()
                    .query_row(
                        "SELECT w.target_session_id FROM team_leader_leave_work w JOIN team_leader_transfers x ON x.id=w.operation_id
                         JOIN team_leader_terms t ON t.term_id=x.term_id WHERE t.primary_session_id=?1
                         AND x.direction='inbound' AND x.state='frozen' AND w.target_owned=1",
                        [previous],
                        |row| row.get(0),
                    )
                    .optional()?
                    .flatten();
                anyhow::ensure!(
                    reserved == options.reserved_id,
                    "原统筹会话正在为归还交接恢复，或交接已撤回"
                );
                if let Some(existing) = self.running_replacement(previous)? {
                    if options.phase != LaunchPhase::Start {
                        return Err(self.replacement_conflict(&existing));
                    }
                    if options.reserved_id.is_some() {
                        return Err(self.native_conflict(&existing));
                    }
                    return Ok(false);
                }
            }
        }
        if let Some(parent) = request.parent.as_deref() {
            if !self.store.has_session(parent)? {
                bail!("会话已删除");
            }
            if let Ok(parent_info) = self.store.session(parent) {
                ensure_project_usable(&parent_info.project_id)?;
            }
        }
        if request.args.len() > 64
            || request
                .args
                .iter()
                .any(|arg| arg.len() > 4096 || arg.contains('\0'))
        {
            bail!("CLI 参数超过上限");
        }
        if let Some(prompt) = request
            .initial_prompt
            .as_deref()
            .filter(|text| !text.trim().is_empty())
        {
            crate::queue::validate_text(prompt)?;
        }
        if let Some(dir) = options
            .directory
            .as_ref()
            .map(|d| crate::winpath::strip_verbatim_path(d.clone()))
        {
            #[cfg(any(unix, windows))]
            crate::pool::replicas::check_session_directory(&self.store, &dir)?;
            if !dir.is_dir() {
                bail!("工作目录不存在或不是目录：{}", dir.display());
            }
        } else {
            let proj_dir = crate::winpath::strip_verbatim_path(PathBuf::from(&project.path));
            #[cfg(any(unix, windows))]
            crate::pool::replicas::check_session_directory(&self.store, &proj_dir)?;
            if !proj_dir.is_dir() {
                bail!("工作目录不存在或不是目录：{}", proj_dir.display());
            }
        }
        let agent = self.agent(&request.agent)?;
        if !agent.available {
            bail!("执行机器未找到此 CLI，请在后端所属用户环境安装并登录后重试");
        }
        let profiles = self.profiles(&request.agent)?;
        if let Some(id) = request.profile.as_deref() {
            if !profiles.has(id) {
                bail!("没有这组配置（可能刚删掉了），换一组再开始");
            }
        }
        if let Some(id) = options.reserved_id.as_deref() {
            anyhow::ensure!(self.store.session(id).is_err(), "会话编号已使用");
        }
        Ok(true)
    }

    fn create_in_phase(
        &self,
        mut request: Launch,
        mut options: LaunchOptions,
    ) -> Result<Option<SessionInfo>> {
        // 獨立設定檔目錄旗標探測在全域 `self.launch` 鎖外進行，避免探測子程序阻塞其他 CLI 會話建立。
        if request.parent.is_none() {
            if let Some(profile_accounts) = Kind::of(&request.agent)
                .cli()
                .and_then(|cli| cli.profile_accounts())
            {
                let fallback_data = self.data_dir();
                let (_, profile_dir, _) = crate::accounts::Accounts::active_profile_for_launch(
                    &self.native,
                    fallback_data.as_deref(),
                    &self.store,
                    &request.agent,
                )
                .map_err(|error| anyhow::anyhow!("{error}"))?;
                if let Some(dir) = profile_dir.as_deref() {
                    if let Ok(agent) = self.agent(&request.agent) {
                        if agent.available {
                            profile_accounts.probe_profile_support(
                                Path::new(&agent.executable),
                                &self.native.search_list(),
                                dir,
                            )?;
                        }
                    }
                }
            }
        }

        let adopt_immediately = options.reserved_id.is_none();
        let mut force_prepare = false;
        let (replaces, agent, from_http, outcome) = loop {
            // 新建 worktree（含依賴共享、複製與最長 120 秒的初始化命令）在全域 `self.launch` 鎖外完成，
            // 避免阻塞整台其他會話的新建與恢復；守衛宣告在 `launch` 鎖之前，任何提前返回都會先釋放鎖再收回 worktree。
            let mut created_worktree = if request.worktree.is_some()
                && options.phase != LaunchPhase::ReconnectCheck
            {
                if force_prepare || self.preflight_new_worktree_launch(&request, &options)? {
                    let (wt, project) = self.launch_worktree(&request)?;
                    match (project, wt) {
                        (Some(project), Some(wt)) => Some(CreatedWorktreeGuard::new(project, wt)),
                        _ => None,
                    }
                } else {
                    None
                }
            } else {
                None
            };

            let launch = self.launch.lock().unwrap();
            // 接替團隊成員的會話（恢復、重新連接、改模型或配置）：帶上團隊的環境變數（Leader 照它用協調
            // 子命令），建好後團隊改指新的會話（見 teams.rs 的 `adopt_replacement`）。
            // 交接使用預留 ID，等團隊重新核對任期才採用候任；一般恢復照舊立即改指。
            let mut replaces = request.replaces.clone();
            if self.is_project_removing(&request.project_id) {
                bail!("所属项目正在移除");
            }
            let existing_projects = self.store.projects()?;
            let ensure_project_usable = |project_id: &str| -> Result<()> {
                if self.is_project_removing(project_id) {
                    bail!("所属项目正在移除");
                }
                if !existing_projects
                    .iter()
                    .any(|project| project.id == project_id)
                {
                    bail!("项目不存在");
                }
                Ok(())
            };
            ensure_project_usable(&request.project_id)?;
            if let Some(previous) = replaces.clone() {
                if !self.store.has_session(&previous)? {
                    if options.from_http {
                        replaces = None;
                        request.replaces = None;
                    } else {
                        bail!("会话已删除");
                    }
                } else if let Ok(prev_info) = self.store.session(&previous) {
                    if self.is_project_removing(&prev_info.project_id) {
                        bail!("所属项目正在移除");
                    }
                    if !existing_projects
                        .iter()
                        .any(|project| project.id == prev_info.project_id)
                    {
                        if options.from_http {
                            replaces = None;
                            request.replaces = None;
                        } else {
                            bail!("项目不存在");
                        }
                    }
                }
            }
            if let Some(previous) = replaces.as_deref() {
                let reserved: Option<String> = self
                    .store
                    .0
                    .lock()
                    .unwrap()
                    .query_row(
                        "SELECT w.target_session_id FROM team_leader_leave_work w JOIN team_leader_transfers x ON x.id=w.operation_id
                         JOIN team_leader_terms t ON t.term_id=x.term_id WHERE t.primary_session_id=?1
                         AND x.direction='inbound' AND x.state='frozen' AND w.target_owned=1",
                        [previous],
                        |row| row.get(0),
                    )
                    .optional()?
                    .flatten();
                anyhow::ensure!(
                    reserved == options.reserved_id,
                    "原统筹会话正在为归还交接恢复，或交接已撤回"
                );
                // spawn 在釋放 launch 前已把接替者以 running 寫入 SQLite；不必等團隊改指。
                if let Some(existing) = self.running_replacement(previous)? {
                    // 交接必須啟動預留的會話，不能採用其他操作已恢復的那一筆。
                    if options.phase != LaunchPhase::Start {
                        return Err(self.replacement_conflict(&existing));
                    }
                    if !adopt_immediately {
                        return Err(self.native_conflict(&existing));
                    }
                    drop(launch);
                    drop(created_worktree);
                    return Ok(Some(reuse_session(existing)));
                }
            }
            if request.worktree.is_some()
                && options.phase != LaunchPhase::ReconnectCheck
                && created_worktree.is_none()
            {
                drop(launch);
                force_prepare = true;
                continue;
            }
            if let Some(previous) = replaces.as_deref() {
                for (name, value) in crate::teams::replacement_env(&self.store, previous) {
                    if !options
                        .extra_env
                        .iter()
                        .any(|(existing, _)| *existing == name)
                    {
                        options.extra_env.push((name, value));
                    }
                }
                if options.initial_team.is_none() {
                    options.initial_team = crate::teams::replacement_team(&self.store, previous);
                }
            }
            if let Some(parent) = request.parent.as_deref() {
                if !self.store.has_session(parent)? {
                    bail!("会话已删除");
                }
                if let Ok(parent_info) = self.store.session(parent) {
                    ensure_project_usable(&parent_info.project_id)?;
                }
            }

            let worktree = if let Some(guard) = created_worktree.as_ref() {
                guard.worktree()
            } else if request.worktree.is_none() {
                self.launch_worktree(&request)?.0
            } else {
                None
            };
            let agent = request.agent.clone();
            let from_http = options.from_http;
            let outcome = self.spawn(request, worktree, options);
            if matches!(&outcome, Ok(LaunchOutcome::Started(_))) {
                if let Some(guard) = created_worktree.as_mut() {
                    guard.disarm();
                }
            }
            drop(launch);
            drop(created_worktree);
            break (replaces, agent, from_http, outcome);
        };
        let mut launched = match outcome {
            Ok(LaunchOutcome::Checked) => return Ok(None),
            Ok(LaunchOutcome::Started(info)) => Ok(info),
            Ok(LaunchOutcome::Existing(info)) => {
                if from_http {
                    if let Some(previous) = replaces.as_deref() {
                        if self.clear_restart_prompt(previous)? {
                            self.catalog_changed();
                        }
                    }
                }
                let label = self
                    .store
                    .session_label(&info.id)
                    .unwrap_or_else(|| info.title.clone());
                crate::log_info!("该对话已在会话「{label}」中运行，沿用该会话");
                return Ok(Some(info));
            }
            Err(error) => Err(error),
        };
        if adopt_immediately {
            if let (Ok(info), Some(previous)) = (&mut launched, replaces.as_deref()) {
                let had_team = info.team_id.is_some();
                crate::teams::adopt_replacement(&self.store, previous, &info.id);
                if had_team {
                    // 啟動與改指之間，原成員可能已被移出或團隊已歸檔；此時清除團隊標記。
                    // 若 `previous` 仍是現任成員，保留接替者的團隊標記並記錄警告，等後續同步。
                    let adopted = crate::teams::find_active_team_of_session(&self.store, &info.id)
                        .ok()
                        .flatten()
                        .is_some();
                    if !adopted {
                        let previous_still_active =
                            crate::teams::find_active_team_of_session(&self.store, previous)
                                .map_or(true, |team| team.is_some());
                        if !previous_still_active {
                            let _ = self.apply_session_team_updates(&[(info.id.clone(), None)]);
                            info.team_id = None;
                            info.team_name = None;
                            info.member_name = None;
                        } else {
                            crate::log_warn!(
                                "会话 {} 未能接替团队成员 {}，保留所属团队标记等待后续同步",
                                info.id,
                                previous
                            );
                        }
                    } else {
                        crate::teams::try_sync_session_teams(self, &self.store);
                    }
                }
            }
        }
        // 日誌（設定的「日志」頁）：開了哪個會話、開不起來的原因。
        let name = crate::agents::defs::name_of(&agent, &self.added_agents());
        match &launched {
            Ok(info) => crate::log_info!(
                "会话已开始：{}",
                crate::push::with_agent(info.title.clone(), &name)
            ),
            Err(error) => crate::log_warn!("会话未能开始（{name}）：{error:#}"),
        }
        launched.map(Some)
    }

    /// 這次啟動在哪個 worktree 裡：要求新的就建立（一併傳回專案目錄，啟動失敗時收回用）；
    /// 恢復（`replaces`）時沿用原會話的 worktree、附屬終端（`parent`）沿用主會話的、分叉
    /// （`fork_of`）沿用來源會話的（還沒刪、目錄也還在的話）；否則在專案目錄裡啟動。
    fn launch_worktree(
        &self,
        request: &Launch,
    ) -> Result<(Option<crate::worktree::Worktree>, Option<PathBuf>)> {
        if let Some(wanted) = &request.worktree {
            let project = self
                .store
                .projects()?
                .into_iter()
                .find(|project| project.id == request.project_id)
                .context("项目不存在")?;
            let path = PathBuf::from(project.path);
            let worktree = crate::worktree::create_with_store(
                &path,
                &wanted.name,
                wanted.base.as_deref(),
                Some(&self.store),
            )?;
            return Ok((Some(worktree), Some(path)));
        }
        let inherited = request
            .replaces
            .as_deref()
            .or(request.parent.as_deref())
            .or(request.fork_of.as_deref())
            .or(request.review_of.as_deref())
            .filter(|id| Uuid::parse_str(id).is_ok())
            .and_then(|id| self.store.session(id).ok())
            .filter(|previous| previous.project_id == request.project_id)
            .and_then(|previous| previous.worktree)
            .filter(|worktree| worktree.live() && worktree.exists());
        Ok((inherited, None))
    }

    fn spawn(
        &self,
        request: Launch,
        worktree: Option<crate::worktree::Worktree>,
        options: LaunchOptions,
    ) -> Result<LaunchOutcome> {
        let LaunchOptions {
            directory,
            extra_env,
            reserved_id,
            initial_team,
            reuse_native,
            phase,
            ..
        } = options;
        if request.args.len() > 64
            || request
                .args
                .iter()
                .any(|arg| arg.len() > 4096 || arg.contains('\0'))
        {
            bail!("CLI 参数超过上限");
        }
        let initial_prompt = request
            .initial_prompt
            .as_deref()
            .filter(|text| !text.trim().is_empty())
            .map(str::to_string);
        if let Some(prompt) = initial_prompt.as_deref() {
            crate::queue::validate_text(prompt)?;
        }
        let project = self
            .store
            .projects()?
            .into_iter()
            .find(|project| project.id == request.project_id)
            .context("项目不存在")?;
        let kind = Kind::of(&request.agent);
        let inherited_directory = request
            .worktree
            .is_none()
            .then(|| {
                request
                    .replaces
                    .as_deref()
                    .or(request.parent.as_deref())
                    .or(request.fork_of.as_deref())
                    .or(request.review_of.as_deref())
                    .and_then(|id| self.store.session(id).ok())
                    .filter(|info| info.project_id == request.project_id)
                    .and_then(|info| info.directory)
                    .map(PathBuf::from)
            })
            .flatten();
        let directory = directory
            .or(inherited_directory)
            .map(crate::winpath::strip_verbatim_path);
        let cwd = crate::winpath::strip_verbatim_path(directory.clone().unwrap_or_else(|| {
            worktree
                .as_ref()
                .map_or_else(|| PathBuf::from(&project.path), |worktree| worktree.dir())
        }));
        #[cfg(any(unix, windows))]
        crate::pool::replicas::check_session_directory(&self.store, &cwd)?;
        if !cwd.is_dir() {
            bail!("工作目录不存在或不是目录：{}", cwd.display());
        }
        let resumed = request.replaces.is_some()
            || request.fork_of.is_some()
            || kind
                .cli()
                .is_some_and(|cli| cli.explicit_conversation(&request.args).is_some())
            || request.args.iter().any(|arg| {
                matches!(
                    arg.split('=').next().unwrap_or(arg.as_str()),
                    "--resume"
                        | "-r"
                        | "--continue"
                        | "-c"
                        | "--fork-session"
                        | "--conversation"
                        | "resume"
                        | "fork"
                )
            });
        // 對上對話（harness/ 的 `Cli::bind`）：Claude Code 的對話 ID 在啟動時就確定（`--session-id`），之後
        // 逐字稿才能準確對應這個會話；Codex 只有 `resume <id>` 時能在啟動前知道，其餘等它開檔後從程序讀出。
        let (mut args, agent_session_id) = match kind.cli() {
            Some(cli) => cli.bind(request.args, &self.native, &cwd),
            None => (request.args, None),
        };
        if let Some(conversation) = agent_session_id.as_deref() {
            let except = (phase == LaunchPhase::ReconnectCheck)
                .then_some(request.replaces.as_deref())
                .flatten();
            let existing = self.running_native_conversation(&request.agent, conversation, except);
            if let Some(existing) = existing {
                // 表單可切到正在執行的會話。交接、重新連接與團隊喚醒不能把原席或佇列改指別的執行。
                if !reuse_native || reserved_id.is_some() {
                    return Err(self.native_conflict(&existing));
                }
                anyhow::ensure!(
                    !self.is_project_removing(&existing.project_id),
                    "所属项目正在移除"
                );
                return Ok(LaunchOutcome::Existing(existing));
            }
        }
        // 附屬終端不算進這個上限：它們不在會話欄裡，每個會話另有上限（見 `companion`）。
        if request.parent.is_none()
            && occupied(&self.live.lock().unwrap(), request.replaces.as_deref()) >= SESSION_LIMIT
        {
            bail!("当前会话连接已达上限，请结束或断开部分会话");
        }
        let agent = self.agent(&request.agent)?;
        if !agent.available {
            bail!("执行机器未找到此 CLI，请在后端所属用户环境安装并登录后重试");
        }
        // 設定 → Agent 的哪一組配置：請求指定的（要還在）；恢復、分叉沿用原會話的（刪掉了就用預設的）；
        // 其他用預設的。記下這次用的設定，之後改了就知道這個會話還在用舊的。
        let profiles = self.profiles(&request.agent)?;
        let wanted = match request.profile.as_deref() {
            Some(id) if !profiles.has(id) => {
                bail!("没有这组配置（可能刚删掉了），换一组再开始")
            }
            Some(id) => Some(id.to_string()),
            None => request
                .replaces
                .as_deref()
                .or(request.fork_of.as_deref())
                .filter(|id| Uuid::parse_str(id).is_ok())
                .and_then(|id| self.store.session(id).ok())
                .and_then(|previous| previous.profile)
                .filter(|id| profiles.has(id)),
        };
        let profile = profiles.pick(wanted.as_deref()).clone();
        let config = kind
            .resumes()
            .then(|| self.launch_fingerprint(&request.agent, &agent.executable, &profile))
            .transpose()?;
        let program = agent.executable;
        // 獨立設定檔目錄帳號（不讀寫令牌）：確認目前設定檔目錄與共用符號連結就位（旗標探測已於啟動鎖外快取完成）。
        let active_profile_launch = if request.parent.is_none() {
            if let Some(profile_accounts) = kind.cli().and_then(|cli| cli.profile_accounts()) {
                let fallback_data = self.data_dir();
                let (active_account_id, profile_dir, account_generation) =
                    crate::accounts::Accounts::active_profile_for_launch(
                        &self.native,
                        fallback_data.as_deref(),
                        &self.store,
                        &request.agent,
                    )
                    .map_err(|error| anyhow::anyhow!("{error}"))?;
                if let Some(dir) = profile_dir.as_deref() {
                    profile_accounts.prepare_profile(&self.native, dir)?;
                    // 快取已於鎖外寫入；若執行檔剛於鎖間更換，此處覆核確保絕不靜默退回預設目錄。
                    profile_accounts.probe_profile_support(
                        Path::new(&program),
                        &self.native.search_list(),
                        dir,
                    )?;
                }
                Some((
                    profile_accounts,
                    active_account_id,
                    profile_dir,
                    account_generation,
                ))
            } else {
                None
            }
        } else {
            None
        };
        if directory.is_some() {
            if let Some(cli) = kind.cli() {
                args = cli.directory_args(args, &cwd);
            }
        }
        let id = reserved_id.unwrap_or_else(|| Uuid::new_v4().to_string());
        anyhow::ensure!(self.store.session(&id).is_err(), "会话编号已使用");
        if phase == LaunchPhase::ReconnectCheck {
            return Ok(LaunchOutcome::Checked);
        }
        // 掛上 Tap-Code 的 hook（只對這個會話，不改 CLI 的設定檔；怎麼掛照 harness/ 的 `Cli::attach_hooks`：
        // Claude Code 經 --settings，使用者原本的 statusLine 照常執行與顯示；Codex 經 -c hooks.…）。
        // 這次掛上的記下來（設定 → Agent 的「Tap-Code 的 hook」照它列出哪些會話還沒套用）。
        let mut shows = false;
        let mut hooks: Vec<String> = Vec::new();
        // 設定 → Agent →「Tap-Code 的 hook」關掉的不掛；要看版本的照 `--version`（問一次記住）。
        let wanted = self.wanted_hooks(&request.agent, &program, &cwd);
        // 啟動時用的執行檔與版本（之後 CLI 更新了，頁面提示重新連接，見 reconnect.rs）：版本照執行檔記著，
        // 上面問過就不再問。
        let executable = kind.resumes().then(|| {
            let path = Path::new(&program);
            reconnect::Program::of(
                path,
                cli_version(
                    path,
                    agents::child_path(path, &self.native.search_list()).as_ref(),
                    &cwd,
                ),
            )
        });
        if let Some(cli) = kind.cli() {
            let (hooked, attached) =
                cli.attach_hooks(self.hook_server().as_ref(), &id, args, &wanted);
            args = hooked;
            if attached {
                shows = wanted.contains(&"display");
                hooks.extend(wanted.iter().map(|hook| hook.to_string()));
            }
        }
        let size = PtySize {
            rows: request.rows.unwrap_or(28).clamp(2, 300),
            cols: request.cols.unwrap_or(80).clamp(10, 500),
            pixel_width: 0,
            pixel_height: 0,
        };
        // Agent 的啟動參數接在前面，這次請求的（新会话頁選的、恢復時最後用的）蓋過它們；不放進
        // 會話的 args，恢復時照那時的設定重新帶。
        // 配置的模型、思考強度、審批模式也接在前面：參數裡還沒有的才帶（恢復、分叉帶的是那段對話最後
        // 用的，新會話頁選了的也已經在參數裡）。
        let defaults = [
            profile.args.clone(),
            agents::profile_defaults(&request.agent, &profile, &args),
        ]
        .concat();
        let preset = agents::preset(&request.agent, &args, &defaults);
        // Only the bridge's own configuration is excluded; native CLI settings are inherited.
        let env_remove = std::env::vars_os()
            .map(|(name, _)| name.to_string_lossy().into_owned())
            .filter(|name| name.starts_with("TAP_CODE_"))
            .collect::<Vec<_>>();
        let mut env = vec![("TERM".to_string(), "xterm-256color".to_string())];
        // 會話開的程式都帶著會話 ID：會話結束後留下來的（開發伺服器之類），「这台机器」那一頁照它認出
        // 是哪個會話開的（見 resources.rs）。
        env.push((crate::resources::SESSION_ENV.to_string(), id.clone()));
        if !extra_env.is_empty() {
            if let Some(data) = self.data_dir() {
                // CLI 的工作目錄跟後端不同：資料目錄寫成絕對路徑。
                let data = crate::winpath::strip_verbatim_path(data.canonicalize().unwrap_or(data));
                env.push((
                    "TAP_CODE_DATA_DIR".to_string(),
                    data.to_string_lossy().into_owned(),
                ));
            }
            // 團隊成員照它跑協調命令（`"$TAP_CODE_SERVER" team status`）：tap-code-server 不在 PATH 上
            // （正式環境只有部署腳本 `tap-code`）。
            if let Some(program) = server_program() {
                env.push((
                    "TAP_CODE_SERVER".to_string(),
                    program.to_string_lossy().into_owned(),
                ));
            }
            for (k, v) in extra_env {
                env.push((k, v));
            }
        }
        // 設定 → Agent 的環境變數（PATH、TERM 這類 Tap-Code 自己要設的不收，見 agents.rs）。
        for var in &profile.env {
            env.push((var.name.clone(), var.value.clone()));
        }
        // nvm 等安裝的 CLI 以 `#!/usr/bin/env node` 啟動：執行檔所在目錄放在 PATH 最前面，
        // 才會用到同一版本的 node；其餘環境照舊。
        if let Some(path) = agents::child_path(Path::new(&program), &self.native.search_list()) {
            let path = crate::pool::append_helper_path(path, self.data_dir());
            env.push(("PATH".into(), path.to_string_lossy().into_owned()));
        }
        let mut launch_args = [preset.clone(), args.clone()].concat();
        if let Some(cli) = kind.cli() {
            cli.configure_terminal(
                &mut launch_args,
                &mut env,
                self.agent_no_tui(&request.agent) == Some(true),
                &cwd,
                executable.as_ref().and_then(reconnect::Program::version),
            );
            if self.agent_task_tools(&request.agent) == Some(true) {
                cli.apply_task_tools(&mut launch_args, &mut env);
            }
            self.apply_ui_cards(
                cli,
                &id,
                &mut launch_args,
                &env,
                &cwd,
                executable.as_ref().and_then(reconnect::Program::version),
            );
        }
        let launched_profile_dir = active_profile_launch
            .as_ref()
            .and_then(|(_, _, dir, _)| dir.clone());
        if let Some((profile_accounts, active_account_id, profile_dir, account_generation)) =
            active_profile_launch
        {
            profile_accounts.apply_profile_launch(
                profile_dir.as_deref(),
                &mut launch_args,
                &mut env,
            );
            env.extend(profile_accounts.statusline_env(
                &self.native,
                profile_dir.as_deref(),
                active_account_id.as_deref(),
                account_generation,
            ));
        }
        let previous = request
            .replaces
            .as_deref()
            .filter(|id| Uuid::parse_str(id).is_ok())
            .and_then(|id| self.store.session(id).ok());
        let resolved_context_window = options.context_window.unwrap_or_else(|| {
            previous
                .as_ref()
                .map_or_else(|| window_arg(&request.agent, &args), |p| p.context_window)
        });
        if let (Some(w), Some(var)) = (resolved_context_window, window_env(&request.agent)) {
            env.retain(|(name, _)| name != var);
            env.push((var.to_string(), w.to_string()));
        }
        let trust_launch_binding = agent_session_id.as_ref().is_some_and(|id| {
            kind.cli()
                .and_then(|cli| cli.explicit_conversation(&launch_args))
                .as_ref()
                == Some(id)
        });
        agents::apply_default_child_env_vec(&mut env);
        let journal = Journal::open(&self.root.join(&id), 1024 * 1024, 8 * 1024 * 1024)?;
        // 從真正啟動到登記執行期依舊共用清單鎖，讓查詢會話的團隊流程看到完整的啟動結果。
        let mut live = self.live.lock().unwrap();
        live.retain(|_, session| {
            session.info.lock().unwrap().status == "running" || Arc::strong_count(session) > 1
        });
        // 有保管程序時交給它拿著終端（後端重啟時 CLI 不跟著結束，見 holder.rs）；不然在這裡開。
        let launched = match self.holder.as_ref().zip(self.data_dir()) {
            Some((binary, data)) => {
                // 成員席位的會話：保管程序包在有記憶體上限的 scope 裡。
                // 統籌、非團隊會話、本機不支援時回 None，照舊不包。
                let wrap = crate::teams::member_limits::wrap_for(&self.store, &id, &env);
                let spec = holder::Spec {
                    program: program.clone(),
                    args: launch_args,
                    cwd: cwd.clone(),
                    env,
                    env_remove,
                    cols: size.cols,
                    rows: size.rows,
                    meta: serde_json::json!({
                        "config": config,
                        "accountFingerprint": reconnect::uses_account_generation(&request.agent),
                        "profileDir": launched_profile_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
                        "preset": preset,
                        "shows": shows,
                        "hooks": hooks,
                        "program": executable.as_ref().map(reconnect::Program::meta),
                    }),
                };
                let held = match wrap {
                    Some(wrap) => {
                        match holder::launch_wrapped(binary, &data, &id, &spec, Some(&wrap)) {
                            // systemd-run 自己沒能開出保管程序：成員照常啟動，只是沒有上限。
                            Err(error) if error.downcast_ref::<holder::WrapFailed>().is_some() => {
                                crate::teams::member_limits::wrap_failed(&id, &error);
                                holder::launch(binary, &data, &id, &spec)
                            }
                            launched => launched,
                        }
                    }
                    None => holder::launch(binary, &data, &id, &spec),
                };
                match held {
                    Ok((link, welcome, reader)) => {
                        // Windows：記著保管程序交來的這個會話的 Job（「本机」頁照它認、會話結束後照它收）。
                        holder::keep_job(&id, &welcome);
                        Launched::held(link, welcome.pid, welcome.guard_root.clone(), reader)
                    }
                    // Windows：執行內核所在的 Job 不讓子程序脫離，保管程序開不起來。照實記下，這個會話改由後端
                    // 自己開終端（跟 TAP_CODE_HOLD=0 一樣），不讓會話開不起來。
                    Err(error) if error.downcast_ref::<holder::Unavailable>().is_some() => {
                        crate::log_warn!(
                            "{error:#}；会话改由执行内核自己开终端，执行内核重启时会话会停止"
                        );
                        open_local(
                            &id,
                            &program,
                            &spec.args,
                            &cwd,
                            &spec.env,
                            &spec.env_remove,
                            size,
                        )?
                    }
                    Err(error) => return Err(error),
                }
            }
            None => open_local(&id, &program, &launch_args, &cwd, &env, &env_remove, size)?,
        };
        // 多個方案比較：新開的照請求（要合規矩）；恢復時沿用原會話的。
        let compare = request
            .compare
            .clone()
            .filter(crate::storage::Compare::valid)
            .or_else(|| {
                request
                    .replaces
                    .as_deref()
                    .filter(|id| Uuid::parse_str(id).is_ok())
                    .and_then(|id| self.store.session(id).ok())
                    .and_then(|previous| previous.compare)
            });
        // 派工、交叉審查、定時任務：照請求的（要是還在的會話），恢復時沿用原會話的。審查沒指定來源時
        // 掛在被審查的會話底下。
        let existing = |id: &Option<String>| {
            id.clone()
                .filter(|id| Uuid::parse_str(id).is_ok() && self.store.session(id).is_ok())
        };
        let review_of = existing(&request.review_of).or_else(|| {
            previous
                .as_ref()
                .and_then(|previous| previous.review_of.clone())
        });
        let origin = existing(&request.origin)
            .or_else(|| {
                request
                    .review_of
                    .is_some()
                    .then(|| review_of.clone())
                    .flatten()
            })
            .or_else(|| {
                previous
                    .as_ref()
                    .and_then(|previous| previous.origin.clone())
            });
        let automation = request.automation.clone().or_else(|| {
            previous
                .as_ref()
                .and_then(|previous| previous.automation.clone())
        });
        // 順便問：要有派它的會話才算（新開的照請求，恢復的沿用原會話的）。
        let aside = origin.is_some()
            && ((request.aside && existing(&request.origin).is_some())
                || previous.as_ref().is_some_and(|previous| previous.aside));
        let (team_id, team_name, member_name) = match initial_team {
            Some(team) => (
                Some(team.team_id),
                Some(team.team_name),
                Some(team.member_name),
            ),
            None => (None, None, None),
        };
        let pool_source = previous.clone().or_else(|| {
            request
                .fork_of
                .as_deref()
                .or(request.parent.as_deref())
                .or(request.review_of.as_deref())
                .filter(|id| Uuid::parse_str(id).is_ok())
                .and_then(|id| self.store.session(id).ok())
                .filter(|s| s.project_id == project.id)
        });
        let clean_opt = |opt: Option<String>| {
            opt.map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty() && s.len() <= 128 && !s.chars().any(char::is_control))
        };
        let owner_backend_id = clean_opt(request.owner_backend_id).or_else(|| {
            pool_source
                .as_ref()
                .and_then(|p| p.owner_backend_id.clone())
        });
        let owner_project_id = clean_opt(request.owner_project_id).or_else(|| {
            pool_source
                .as_ref()
                .and_then(|p| p.owner_project_id.clone())
        });
        let pool_share_id = clean_opt(request.pool_share_id)
            .or_else(|| pool_source.as_ref().and_then(|p| p.pool_share_id.clone()));
        let pool_replica_id = clean_opt(request.pool_replica_id)
            .or_else(|| pool_source.as_ref().and_then(|p| p.pool_replica_id.clone()));
        let info = SessionInfo {
            context_window: resolved_context_window,
            id: id.clone(),
            project_id: project.id,
            title: request
                .title
                .filter(|title| !title.trim().is_empty())
                .unwrap_or(format!("{} · {}", project.name, agent.name))
                .chars()
                .take(100)
                .collect(),
            agent: request.agent,
            executable: program,
            args,
            created_at: now(),
            status: "running".into(),
            exit_code: None,
            terminal_title: None,
            agent_session_id,
            profile: kind.configurable().then(|| profile.id.clone()),
            replaces: request
                .replaces
                .as_deref()
                .and_then(|id| Uuid::parse_str(id).ok())
                .map(|id| id.to_string()),
            worktree,
            directory: directory.map(|path| path.to_string_lossy().into_owned()),
            parent: request.parent,
            compare,
            interrupted_at: None,
            origin,
            review_of,
            automation,
            aside,
            hibernated: false,
            team_id,
            team_name,
            member_name,
            owner_backend_id,
            owner_project_id,
            pool_share_id,
            pool_replica_id,
        };
        if let Err(error) = self.store.save_session(&info) {
            launched.abandon();
            return Err(error);
        }
        let (name, pinned, topic, review) = self.inherit(&info.id, info.replaces.as_deref());
        // 恢復成新的執行：原會話的附屬終端跟過來，還在跑的不中斷。
        if let (None, Some(previous)) = (&info.parent, &info.replaces) {
            self.adopt_shells(&live, previous, &info.id);
        }
        // 原會話結束時還沒送出的排隊訊息帶過來（標成失敗，你決定要不要重送）。
        let mut queue =
            Queue::persistent(self.store.clone(), &info.id).with_wake(Arc::clone(&self.queue_wake));
        if !resumed {
            queue.mark_fresh();
        }
        if let Some(previous) = info
            .replaces
            .as_deref()
            .and_then(|previous| live.get(previous))
        {
            let mut previous = previous.queue.lock().unwrap();
            if let Err(error) = queue.restore(previous.items().to_vec()) {
                launched.abandon();
                self.store.delete_session(&info.id)?;
                return Err(error);
            }
            previous.take_unsent();
        }
        if info.parent.is_none() {
            if let Some(prompt) = initial_prompt.as_deref() {
                if let Err(error) = queue.push(prompt, now()) {
                    launched.abandon();
                    self.store.delete_session(&info.id)?;
                    return Err(error);
                }
            }
        }
        self.install(
            &mut live,
            Running {
                info: info.clone(),
                journal,
                size: (size.cols, size.rows),
                launched,
                name,
                pinned,
                topic,
                review,
                queue,
                config,
                preset,
                program: executable,
                started: now(),
                resumed,
                trust_launch_binding,
                // CLI 剛要啟動：開了括號粘貼時從它的輸出看得到。
                bracketed: false,
                shows,
                hooks,
                profile_dir: launched_profile_dir,
            },
        );
        Ok(LaunchOutcome::Started(info))
    }

    /// 資料目錄（回放在它底下的 replay/，保管程序的 socket 在 holders/）。
    pub(crate) fn data_dir(&self) -> Option<PathBuf> {
        self.root.parent().map(Path::to_path_buf)
    }

    /// 開好了的程序（剛啟動的，或後端重啟後接回來的）：建好會話的執行中狀態、放進清單、開讀取的
    /// 執行緒。
    fn install(&self, live: &mut HashMap<String, Arc<Runtime>>, running: Running) -> Arc<Runtime> {
        let Running {
            info,
            mut journal,
            size,
            launched,
            name,
            pinned,
            topic,
            review,
            queue,
            config,
            preset,
            program,
            started,
            resumed,
            trust_launch_binding,
            bracketed,
            shows,
            hooks,
            profile_dir,
        } = running;
        let Launched {
            pid,
            guard_root,
            writer,
            master,
            killer,
            held,
            source,
        } = launched;
        // 終端現在的大小記在最後一框之後：剛開的會話是開始時的大小（第 0 框之後）；後端重啟後接回的，跟記著的最後一筆
        // 不一樣時補記（舊版的後端開的會話沒有紀錄，從這裡開始記）。之後每次改大小接著記（見 `Runtime::apply_size`）。
        if let Err(error) = journal.resized(size.0, size.1) {
            crate::log_warn!("终端尺寸记录写入失败：{error:#}");
        }
        let id = info.id.clone();
        // 非 TUI 模式高頻整屏重畫時短時間即可產生上千幀，放大通道容量降低背景節流觸發 lag 重連的機率。
        let (events, _) = broadcast::channel(2048);
        #[cfg(target_os = "linux")]
        let guard_version = (|| {
            let meta = program.as_ref()?.meta();
            let image = crate::system::guard::file_image(Path::new(meta["path"].as_str()?))?;
            // 包裝器或更新後磁碟上的新執行檔不能替正在執行的舊程序證明版本。
            (guard_root.as_ref()?.identity.image == image)
                .then(|| meta["version"].as_str().map(str::to_owned))
                .flatten()
        })();
        #[cfg(not(target_os = "linux"))]
        let guard_version = None;
        let runtime = Arc::new(Runtime {
            info: Mutex::new(info),
            journal: Mutex::new(journal),
            controller: Mutex::new(None),
            events,
            disk_error: Mutex::new(None),
            activity: Mutex::new(Activity::default()),
            revision: AtomicU64::new(1),
            pulse: AtomicU64::new(0),
            attendees: Mutex::default(),
            output_at: AtomicU64::new(0),
            resized_at: AtomicU64::new(0),
            size: Mutex::new(size),
            pid,
            profile_dir,
            guard_root,
            guard_version,
            name: Mutex::new(name),
            topic: Mutex::new(topic),
            review: Mutex::new(review),
            ports: Mutex::new(Vec::new()),
            pinned: Mutex::new(pinned),
            hidden: Mutex::new(None),
            bracketed: AtomicBool::new(bracketed),
            program: Mutex::new(None),
            registered: AtomicBool::new(false),
            saw_startup_prompt: AtomicBool::new(false),
            resumed,
            trust_launch_binding: AtomicBool::new(trust_launch_binding),
            worked: AtomicBool::new(false),
            streak: Mutex::new(None),
            entered: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            started,
            sending: AtomicUsize::new(0),
            input_gate: Mutex::new(()),
            queue: Mutex::new(queue),
            cli: Mutex::new(None),
            cli_extra: Default::default(),
            step: Default::default(),
            ending: AtomicBool::new(false),
            reaped_exit: Default::default(),
            hibernating: AtomicBool::new(false),
            held: Mutex::new(held),
            held_ack: Default::default(),
            merge_after: AtomicU64::new(0),
            seen: Mutex::new(None),
            approvals: Mutex::new(Vec::new()),
            screen_approval: Mutex::new(Default::default()),
            question_cache: Default::default(),
            screen_record_source: self.statusline_dir().map(|dir| (self.native.clone(), dir)),
            screen_cache: Mutex::new(Default::default()),
            last_screen_wait: Mutex::new(None),
            confirm_wait_since: AtomicU64::new(0),
            terminal_input_at: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            screen_leave_timeout_ms: AtomicU64::new(1_200),
            screen_quiet_ms: AtomicU64::new(100),
            shown: Mutex::new(if shows {
                crate::approvals::Shown::hooked()
            } else {
                Default::default()
            }),
            hooks,
            granted: Mutex::new(Vec::new()),
            reconnect: Mutex::new(reconnect::State::launched(config, preset).with_program(program)),
            input_at: AtomicU64::new(0),
            typing: AtomicBool::new(false),
            views: Mutex::new(HashMap::new()),
            owner: Mutex::new(None),
            writer: Mutex::new(Some(writer)),
            master: Mutex::new(master),
            killer: Mutex::new(Some(killer)),
        });
        live.insert(id.clone(), Arc::clone(&runtime));
        // 接著之前的對話時紀錄已經在了：馬上找主題，不等下一輪背景更新。
        crate::topics::kick();
        let pump = Pump {
            runtime: Arc::clone(&runtime),
            store: Arc::clone(&self.store),
            changed: Arc::clone(&self.changed),
            stopping: Arc::clone(&self.stopping),
            socket: self.data_dir().map(|data| holder::socket_path(&data, &id)),
            ended: Arc::clone(&self.ended),
        };
        self.changed.notify_waiters();
        std::thread::spawn(move || pump.run(source));
        runtime
    }

    /// 後端剛啟動：上一個後端開的、還被保管程序拿著的 CLI 接回來（照樣執行中，輸出從上一個後端寫進
    /// 回放的地方接著寫）。傳回接回來的會話；接不回來的留給 `Store::recover` 標成這次重啟停掉的。
    pub fn reattach(&self) -> Vec<String> {
        let sessions = match self.store.sessions() {
            Ok(sessions) => sessions,
            Err(error) => {
                crate::log_warn!("无法读取会话列表，本次启动跳过会话恢复：{error:#}");
                return Vec::new();
            }
        };
        let attached = self.attach_held(sessions);
        if let Err(error) = self.store.recover_except(&attached) {
            crate::log_warn!("无法更新未接回会话的状态：{error:#}");
        }
        attached
    }

    fn attach_held(&self, sessions: Vec<SessionInfo>) -> Vec<String> {
        let (Some(_), Some(data)) = (&self.holder, self.data_dir()) else {
            return Vec::new();
        };
        let mut live = self.live.lock().unwrap();
        let mut attached = Vec::new();
        for info in sessions
            .into_iter()
            .filter(|session| session.status == "running")
        {
            let socket = holder::socket_path(&data, &info.id);
            if !socket.exists() {
                continue;
            }
            let journal =
                match Journal::open(&self.root.join(&info.id), 1024 * 1024, 8 * 1024 * 1024) {
                    Ok(journal) => journal,
                    Err(error) => {
                        crate::log_warn!(
                            "未能接回会话 {}：无法打开终端记录（{error:#}）",
                            info.title
                        );
                        continue;
                    }
                };
            // v1 已支援明確位移；舊回放沒有分段起點時才沿用保管程序的 ACK。
            let (link, welcome, reader) = match holder::Link::connect(&socket, journal.held_end()) {
                Ok(connected) => connected,
                Err(error) => {
                    // 保管程序不在了（或版本不一樣）：照舊標成這次重啟停掉的。
                    crate::log_warn!("未能接回会话 {}：{error:#}", info.title);
                    let _ = std::fs::remove_file(&socket);
                    continue;
                }
            };
            let id = info.id.clone();
            let queue = Queue::recover(self.store.clone(), &id, &info.title)
                .with_wake(Arc::clone(&self.queue_wake));
            let bracketed = restored_paste(journal.root(), &info.agent);
            let preset = welcome.meta["preset"]
                .as_array()
                .map(|items| {
                    items
                        .iter()
                        .filter_map(|item| item.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let (config, account_pending) = self.held_fingerprint(&info.agent, &welcome.meta);
            // Windows：後端重啟後照保管程序交來的名稱再打開這個會話的 Job。
            holder::keep_job(&id, &welcome);
            let running = Running {
                journal,
                size: (welcome.cols, welcome.rows),
                launched: Launched::held(link, welcome.pid, welcome.guard_root.clone(), reader),
                name: self.store.session_name(&id),
                pinned: self
                    .store
                    .session_pins()
                    .ok()
                    .and_then(|pins| pins.get(&id).copied()),
                topic: self.store.session_topic(&id),
                review: self.store.session_review(&id),
                queue,
                config,
                preset,
                // 這一版之前開的會話沒記執行檔：以接回這一刻的為準（見 `Program::held`）。
                program: reconnect::Program::held(&welcome.meta["program"], || {
                    Kind::of(&info.agent)
                        .resumes()
                        .then(|| self.agent(&info.agent).ok())
                        .flatten()
                        .map(|agent| PathBuf::from(agent.executable))
                }),
                // 早就啟動好了：送訊息不必等它安頓，也不再看啟動時的選擇畫面。
                started: 0,
                resumed: true,
                // 接回時已無法確認程序是否曾登記，不能再信任舊啟動參數。
                trust_launch_binding: false,
                bracketed,
                shows: welcome.meta["shows"].as_bool().unwrap_or(false),
                hooks: launched_hooks(&welcome.meta, &info.agent),
                profile_dir: welcome.meta["profileDir"].as_str().map(PathBuf::from),
                info,
            };
            let runtime = self.install(&mut live, running);
            if account_pending {
                runtime
                    .reconnect
                    .lock()
                    .unwrap()
                    .recover_account_reconnect();
            }
            attached.push(id);
        }
        attached
    }

    /// 恢復（`replaces`）是接著原來那段工作：你取的名稱與置頂跟著新的執行過來（置頂的位置不變），
    /// 不會換了一次執行就變回 CLI 的標題、從置頂掉回資料夾。從「已隐藏」的會話恢復也一樣，
    /// 新的執行取代它，不帶隱藏。傳回新執行的名稱與置頂時間。
    /// 接續原會話的新執行沿用它的名稱、置頂與對話主題（同一段對話，主題一樣），
    /// 標題不會先變成「未命名」再等背景更新。
    fn inherit(
        &self,
        id: &str,
        replaces: Option<&str>,
    ) -> (Option<String>, Option<u64>, Option<String>, Option<Review>) {
        let Some(previous) = replaces else {
            return (None, None, None, None);
        };
        let name = self.store.session_name(previous);
        let pinned = self
            .store
            .session_pins()
            .ok()
            .and_then(|pins| pins.get(previous).copied());
        if let Some(name) = &name {
            let _ = self.store.set_session_name(id, Some(name));
        }
        if let Some(at) = pinned {
            let _ = self.store.set_session_pin(id, Some(at));
        }
        let topic = self.store.session_topic(previous);
        if let Some(topic) = &topic {
            let _ = self.store.set_session_topic(id, Some(topic));
        }
        // 目標與每一輪的驗收也帶過去（恢復後接著同一段對話，一輪的 key 不變）。
        let review = self.store.session_review(previous);
        if let Some(review) = &review {
            let _ = self.store.set_session_review(id, review);
        }
        (name, pinned, topic, review)
    }

    pub fn find(&self, id: &str) -> Result<Arc<Runtime>> {
        Uuid::parse_str(id)?;
        if let Some(runtime) = self.live.lock().unwrap().get(id) {
            return Ok(Arc::clone(runtime));
        }
        let info = self.store.session(id)?;
        let name = self.store.session_name(id);
        let topic = self.store.session_topic(id);
        let review = self.store.session_review(id);
        // 不在執行的會話：終端輸出不讀進記憶體，串流要送時才從檔案讀（每台裝置打開一次就讀進最多
        // 8 MB、連著就一直佔著的情形不再有）。
        let journal = Journal::closed(&self.root.join(id), 1024 * 1024, 8 * 1024 * 1024)?;
        // 結束時的大小照記下的最後一筆（以前一律寫 80×28，頁面照它解析整段回放）；沒有紀錄的（舊版的後端開的）照舊。
        let size = journal.size().unwrap_or((80, 28));
        let (events, _) = broadcast::channel(1);
        Ok(Arc::new(Runtime {
            info: Mutex::new(info),
            journal: Mutex::new(journal),
            controller: Mutex::new(None),
            events,
            disk_error: Mutex::new(None),
            activity: Mutex::new(Activity::default()),
            revision: AtomicU64::new(1),
            pulse: AtomicU64::new(0),
            attendees: Mutex::default(),
            output_at: AtomicU64::new(0),
            resized_at: AtomicU64::new(0),
            size: Mutex::new(size),
            pid: None,
            profile_dir: None,
            guard_root: None,
            guard_version: None,
            name: Mutex::new(name),
            topic: Mutex::new(topic),
            review: Mutex::new(review),
            ports: Mutex::new(Vec::new()),
            pinned: Mutex::new(None),
            hidden: Mutex::new(None),
            bracketed: AtomicBool::new(false),
            program: Mutex::new(None),
            registered: AtomicBool::new(false),
            saw_startup_prompt: AtomicBool::new(false),
            resumed: false,
            trust_launch_binding: AtomicBool::new(false),
            worked: AtomicBool::new(false),
            streak: Mutex::new(None),
            entered: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            started: 0,
            sending: AtomicUsize::new(0),
            input_gate: Mutex::new(()),
            queue: Mutex::new(Queue::default()),
            cli: Mutex::new(None),
            cli_extra: Default::default(),
            step: Default::default(),
            ending: AtomicBool::new(false),
            reaped_exit: Default::default(),
            hibernating: AtomicBool::new(false),
            held: Mutex::new(None),
            held_ack: Default::default(),
            merge_after: AtomicU64::new(0),
            seen: Mutex::new(None),
            approvals: Mutex::new(Vec::new()),
            screen_approval: Mutex::new(Default::default()),
            question_cache: Default::default(),
            screen_record_source: None,
            screen_cache: Mutex::new(Default::default()),
            last_screen_wait: Mutex::new(None),
            confirm_wait_since: AtomicU64::new(0),
            terminal_input_at: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            screen_leave_timeout_ms: AtomicU64::new(1_200),
            screen_quiet_ms: AtomicU64::new(100),
            shown: Mutex::new(Default::default()),
            hooks: Vec::new(),
            granted: Mutex::new(Vec::new()),
            reconnect: Mutex::new(Default::default()),
            input_at: AtomicU64::new(0),
            typing: AtomicBool::new(false),
            views: Mutex::new(HashMap::new()),
            owner: Mutex::new(None),
            writer: Mutex::new(None),
            master: Mutex::new(None),
            killer: Mutex::new(None),
        }))
    }

    /// 讀取會話對應的原生對話記錄。執行中的 Claude Code 先依它自己的程序登記
    /// 更新綁定（使用者在 CLI 內 /clear、/resume 後 ID 會改變）；會話不存在時傳回 `None`。
    pub fn transcript(&self, id: &str, window: Window) -> Result<Option<Transcript>> {
        self.transcript_with(id, window, 0, 0, None)
    }

    /// 頁面在看這個會話的對話時要盯哪些檔案：照 CLI 的紀錄外掛（紀錄檔或它還沒建立時會出現的位置、
    /// 執行中程序的登記、子代理的紀錄，見 `Harness::watch`），加上 statusLine 檔（掛著 Tap-Code hook 的
    /// CLI）。讀不到紀錄的 CLI 傳回 `None`。
    pub fn watch_targets(
        &self,
        id: &str,
        agents: &[crate::subagents::Subagent],
    ) -> Option<crate::follow::Targets> {
        Uuid::parse_str(id).ok()?;
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let info = match &runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => self.store.session(id).ok()?,
        };
        let harness = self.native.harness(&info.agent)?;
        let projects = self.store.projects().unwrap_or_default();
        let project = crate::worktree::cli_dir(&info, &projects);
        let mut targets = crate::follow::Targets::default();
        let bound = harness.watch(
            &crate::harness::Watch {
                pid: runtime.as_ref().and_then(|runtime| runtime.pid),
                created_at: info.created_at,
                conversation: info.agent_session_id.as_deref(),
                cwd: project.as_deref(),
                running: info.status == "running",
                agents,
            },
            &mut targets,
        );
        // 有 statusLine hook 的 CLI（Claude Code）：它交來的資料也要盯。
        let statusline = Kind::of(&info.agent)
            .cli()
            .is_some_and(|cli| cli.hooks().iter().any(|hook| hook.id == "statusline"));
        if statusline && (bound.is_some() || info.status == "running") {
            if let Some(dir) = self.statusline_dir() {
                targets.file(dir.join(format!("{id}.json")));
            }
        }
        Some(targets)
    }

    /// 預覽某個子代理的過程時要盯的檔案：它自己的紀錄（見 `Harness::subagent_file`）。
    pub fn subagent_targets(&self, id: &str, agent: &str) -> Option<crate::follow::Targets> {
        if !crate::subagents::valid_id(agent) {
            return None;
        }
        let (harness, parent) = self.record(id)?;
        let mut targets = crate::follow::Targets::default();
        targets.file(harness.subagent_file(&parent, agent)?);
        Some(targets)
    }

    /// 同 `transcript`；往前分頁時讀到至少 `prompts` 則你的訊息為止（0 就是一頁）。
    pub fn transcript_with(
        &self,
        id: &str,
        window: Window,
        prompts: usize,
        own: usize,
        to: Option<u64>,
    ) -> Result<Option<Transcript>> {
        if Uuid::parse_str(id).is_err() {
            return Ok(None);
        }
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let mut info = match &runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(None),
            },
        };
        let Some(harness) = self.native.harness(&info.agent) else {
            return Ok(Some(Transcript::unavailable("unsupported", None)));
        };
        // 執行中的程序自己記著現在的對話（Claude Code 的程序登記、Codex 以寫入模式開著的 rollout）：
        // 換了對話（/clear、/resume、/new）就跟著換綁定。
        let live = runtime
            .as_ref()
            .filter(|_| info.status == "running")
            .and_then(|runtime| self.native_live(runtime, &info, harness));
        let mut rebound = false;
        if let Some(current) = live.as_ref().and_then(|live| live.conversation.clone()) {
            if info.agent_session_id.as_deref() != Some(current.as_str()) {
                self.rebind(runtime.as_ref(), &mut info, current);
                rebound = true;
            }
        }
        // 綁定剛改變時，前端手上的游標屬於舊對話：改回最新視窗並要求重置。
        let stale = rebound && window != Window::Tail;
        let window = if stale { Window::Tail } else { window };
        let launched_defaults = || {
            let launched = runtime
                .as_ref()
                .map(|runtime| runtime.reconnect.lock().unwrap().preset.clone())
                .unwrap_or_default()
                .into_iter()
                .chain(info.args.iter().cloned())
                .collect::<Vec<_>>();
            harness.defaults(&launched)
        };
        let Some(agent_session_id) = info.agent_session_id.clone() else {
            // 新會話第一輪之前還沒有紀錄：先給它會用的設定（設定檔與啟動參數），
            // 對話視圖的選項列一打開就有模型、推理強度與權限可以看、可以改。
            return Ok(Some(Transcript {
                defaults: launched_defaults(),
                ..Transcript::unavailable("unbound", None)
            }));
        };
        let (cli_status, cli_status_at) = match live {
            Some(live) if live.conversation.as_deref() == Some(agent_session_id.as_str()) => {
                (live.status, live.status_at)
            }
            _ => (None, None),
        };
        // CLI 啟動的目錄：worktree 會話的紀錄依 worktree 的路徑存放。
        let project = crate::worktree::cli_dir(&info, &self.store.projects()?);
        let missing = || Transcript {
            cli_status: cli_status.clone(),
            cli_status_at,
            defaults: launched_defaults(),
            ..Transcript::unavailable("missing", Some(agent_session_id.clone()))
        };
        let Some(path) = harness.find(&agent_session_id, project.as_deref()) else {
            return Ok(Some(missing()));
        };
        // 沒有程序登記的 CLI（Codex）：執行中的會話看紀錄最後一輪結束了沒有。
        let cli_status = match cli_status.clone() {
            None if info.status == "running" => harness
                .turn_running(&path)
                .map(|running| String::from(if running { "busy" } else { "idle" })),
            status => status,
        };
        let limits = transcript::Limits::default();
        // 電腦與手機都在看時，同一次寫入只解析一次（見 `transcript::shared_read`）。
        let variant = format!("{}:{}", harness.id(), project.as_deref().unwrap_or(""));
        // 先讀頁、再對本頁尚未命中的鍵觸發增量配對（此時磁碟已涵蓋本頁全部事件），確保首次推送即帶 `origin`，
        // 且每次讀取僅依本頁事件鍵走唯一索引查詢，不掃描整個對話歷史。
        let observed_to = std::cell::Cell::new(None::<u64>);
        let read = |window| {
            let mut page = transcript::shared_read(&path, window, &variant, || {
                harness.read(&path, window, &limits, project.as_deref())
            })?;
            crate::message_origin::attach_page_origins(
                &self.store,
                id,
                &agent_session_id,
                &path,
                &observed_to,
                &mut page,
                || harness.parser(project.clone()),
            );
            Ok(page)
        };
        let written_at = std::fs::metadata(&path)
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|modified| modified.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|since| since.as_millis() as u64);
        let read = match (window, to) {
            // 對話搜尋的結果還沒讀進來：往前讀到那一處。
            (Window::Before(until), Some(to)) => {
                transcript::read_to(read, until, to, transcript::PROMPTS_BUDGET)
            }
            (Window::Before(until), None) => {
                transcript::read_prompts(read, until, prompts, own, transcript::PROMPTS_BUDGET)
            }
            _ => read(window),
        };
        let page = match read {
            Ok(page) => page,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(Some(missing()))
            }
            Err(error) => return Err(anyhow::Error::new(error).context("读取对话记录失败")),
        };
        Ok(Some(Transcript {
            parser: self.parser_mark(&info.agent),
            available: true,
            reason: None,
            agent_session_id: Some(agent_session_id),
            start: page.start,
            cursor: page.cursor,
            size: page.size,
            reset: page.reset || stale,
            more: page.more,
            cli_status,
            cli_status_at,
            defaults: None,
            rounds_before: page.rounds_before,
            events: page.events,
            written_at,
        }))
    }

    /// 會話現在綁定的那一份對話紀錄：哪一種 CLI、對話 ID 與紀錄檔（對話搜尋的「全部记录」照它找）。
    /// 會話不存在是 `None`；還沒綁定、找不到紀錄檔時檔案是 `None`。
    pub fn transcript_file(
        &self,
        id: &str,
    ) -> Result<Option<(String, Option<String>, Option<PathBuf>)>> {
        if Uuid::parse_str(id).is_err() {
            return Ok(None);
        }
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let info = match runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(None),
            },
        };
        let path = match (self.native.harness(&info.agent), &info.agent_session_id) {
            (Some(harness), Some(conversation)) => {
                let project = crate::worktree::cli_dir(&info, &self.store.projects()?);
                harness.find(conversation, project.as_deref())
            }
            _ => None,
        };
        Ok(Some((info.agent, info.agent_session_id, path)))
    }

    /// 跳轉點的大綱（見 `transcript::outline`）：會話現在綁定的那一份紀錄裡，`before` 之前最後
    /// `limit` 輪的提問，帶著是哪一份對話。還沒綁定、找不到紀錄時是空的；會話不存在時傳回 `None`。
    pub fn transcript_outline(
        &self,
        id: &str,
        before: u64,
        limit: usize,
    ) -> Result<Option<transcript::Outline>> {
        if Uuid::parse_str(id).is_err() {
            return Ok(None);
        }
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let info = match runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(None),
            },
        };
        let empty = |agent_session_id: Option<String>| {
            Ok(Some(transcript::Outline {
                agent_session_id,
                prompts: Vec::new(),
            }))
        };
        let Some(harness) = self.native.harness(&info.agent) else {
            return empty(None);
        };
        let Some(agent_session_id) = info.agent_session_id.clone() else {
            return empty(None);
        };
        let project = crate::worktree::cli_dir(&info, &self.store.projects()?);
        let Some(path) = harness.find(&agent_session_id, project.as_deref()) else {
            return empty(Some(agent_session_id));
        };
        let mut parser = harness.parser(project.clone());
        let prompts = transcript::outline(
            &path,
            &|lines, offset, raw| harness.rounds_line(lines, offset, raw),
            parser.as_mut(),
            before,
            limit,
        );
        Ok(Some(transcript::Outline {
            agent_session_id: Some(agent_session_id),
            prompts: prompts.context("读取对话记录失败")?,
        }))
    }

    /// 會話的 CLI 與要算用量的原生對話：綁定過的對話依先後排列，再併上目前的綁定（去除重複）。
    /// 只有 Claude Code 與 Codex 有用量紀錄，其他 CLI 的對話清單是空的；會話不存在時傳回 `None`。
    /// 只讀取，不更新綁定（綁定由 `transcript` 跟著 CLI 更新）；執行中的 Codex 還沒綁定時（還沒讀過
    /// 對話紀錄，例如重新啟動後先打開「详情」）照它現在以寫入模式開著的 rollout 算，不必等下一輪。
    pub fn usage_targets(&self, id: &str) -> Result<Option<(String, Vec<String>)>> {
        if Uuid::parse_str(id).is_err() {
            return Ok(None);
        }
        let runtime = self.live.lock().unwrap().get(id).cloned();
        let info = match &runtime {
            Some(runtime) => runtime.info.lock().unwrap().clone(),
            None => match self.store.session(id) {
                Ok(info) => info,
                Err(_) => return Ok(None),
            },
        };
        let Some(harness) = self.native.harness(&info.agent) else {
            return Ok(Some((info.agent, Vec::new())));
        };
        // 執行中的程序以寫入模式開著的紀錄（Codex 的 rollout）：還沒綁定時也算進去。
        let open = runtime
            .as_ref()
            .filter(|_| info.status == "running")
            .and_then(|runtime| self.native_live(runtime, &info, harness))
            .filter(|live| live.path.is_some())
            .and_then(|live| live.conversation);
        let mut ids = Vec::<String>::new();
        for binding in self
            .store
            .session_bindings(id)?
            .into_iter()
            .chain(info.agent_session_id)
            .chain(open)
        {
            if !ids.contains(&binding) {
                ids.push(binding);
            }
        }
        Ok(Some((info.agent, ids)))
    }

    /// 休假前保存這一刻的原生對話；這一步只核對程序與狀態列，不解析整份對話。
    pub(crate) fn bind_handoff_source(&self, id: &str) -> Result<()> {
        let Some(runtime) = self.live_runtime(id) else {
            return Ok(());
        };
        let mut info = runtime.info.lock().unwrap().clone();
        let Some(harness) = self.native.harness(&info.agent) else {
            return Ok(());
        };
        let current = self
            .native_live(&runtime, &info, harness)
            .and_then(|live| live.conversation);
        if let Some(current) = current
            .filter(|id| !id.is_empty() && info.agent_session_id.as_deref() != Some(id.as_str()))
        {
            self.rebind(Some(&runtime), &mut info, current);
            self.store.update_session(&info)?;
        }
        Ok(())
    }

    /// 更新原生對話綁定並保存；執行中的會話同時推送給工作區事件。
    fn rebind(
        &self,
        runtime: Option<&Arc<Runtime>>,
        info: &mut SessionInfo,
        agent_session_id: String,
    ) {
        match runtime {
            Some(runtime) => {
                let saved = {
                    let mut current = runtime.info.lock().unwrap();
                    current.agent_session_id = Some(agent_session_id);
                    current.clone()
                };
                let _ = self.store.update_session(&saved);
                *info = saved;
                runtime.touch();
                self.changed.notify_waiters();
            }
            None => {
                info.agent_session_id = Some(agent_session_id);
                let _ = self.store.update_session(info);
            }
        }
    }

    pub fn queued_items(&self, id: &str) -> Vec<crate::queue::Queued> {
        if let Some(runtime) = self.live.lock().unwrap().get(id).cloned() {
            return runtime.queue.lock().unwrap().items().to_vec();
        }
        self.store.session_queue(id).unwrap_or_default()
    }

    pub fn terminate(&self, id: &str) -> Result<()> {
        self.terminate_with(id, false)
    }

    pub fn terminate_with(&self, id: &str, hibernate: bool) -> Result<()> {
        let session = self.find(id)?;
        session.ending.store(true, Ordering::Relaxed);
        if hibernate {
            session.hibernating.store(true, Ordering::Relaxed);
            let mut info = session.info.lock().unwrap();
            if !info.hibernated {
                info.hibernated = true;
                let _ = self.store.update_session(&info);
            }
            drop(info);
            session.touch();
            let _ = self.touched.send(id.to_string());
        }
        self.changed.notify_waiters();
        let killer = session
            .killer
            .lock()
            .unwrap()
            .as_ref()
            .map(|k| k.clone_killer());
        if let Some(mut killer) = killer {
            killer.kill()?;
        }
        Ok(())
    }
    /// 後端要關了（部署、重啟）：保管程序拿著的 CLI 只斷開，照樣跑，下一個後端接回去（見 holder.rs）；
    /// 後端自己開的終端（`TAP_CODE_HOLD=0`）才結束。結束的那些不記成結束，資料庫裡留著「執行中」，
    /// 下次啟動時 `Store::recover_except` 標成這次重啟停掉的，頁面提示一鍵恢復。
    pub fn shutdown(&self) {
        self.stopping.store(true, Ordering::Relaxed);
        let sessions = self.live_runtimes();
        let mut held_links = Vec::new();
        let mut local_killers = Vec::new();
        for session in &sessions {
            // 先取出連線參考並釋放 `live` 與 `held` 鎖，絕不持鎖對保管程序做 I/O。
            let held = session.held.lock().unwrap().clone();
            if let Some(link) = held {
                let persisted = session.held_ack.persisted.load(Ordering::Acquire);
                if persisted > 0 {
                    link.ack(persisted);
                }
                held_links.push(link);
                continue;
            }
            if let Some(killer) = session
                .killer
                .lock()
                .unwrap()
                .as_ref()
                .map(|k| k.clone_killer())
            {
                local_killers.push(killer);
            }
        }
        let deadline = std::time::Instant::now() + SHUTDOWN_ACK_TIMEOUT;
        for link in &held_links {
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            if !remaining.is_zero() {
                let _ = link.flush_ack(remaining);
            }
            link.detach();
        }
        for mut killer in local_killers {
            let _ = killer.kill();
        }
    }
}

/// 會話這邊幫紀錄外掛看的（見 `harness::Probe`）：終端畫面上的啟動選擇、停下來等子代理的快取。
struct Checker<'a> {
    manager: &'a Manager,
    runtime: &'a Runtime,
    info: &'a SessionInfo,
    pid: u32,
}

impl Probe for Checker<'_> {
    fn pid(&self) -> u32 {
        self.pid
    }

    fn last_entered_at(&self) -> u64 {
        self.runtime.entered.load(Ordering::Relaxed)
    }
    fn created_at(&self) -> u64 {
        self.info.created_at
    }

    fn started_at(&self) -> u64 {
        if self.runtime.started > 0 {
            self.runtime.started
        } else {
            self.info.created_at
        }
    }

    fn confirm_wait_since(&mut self, pending: bool, at: u64) -> Option<u64> {
        if pending {
            let stamp = at.max(1);
            match self.runtime.confirm_wait_since.compare_exchange(
                0,
                stamp,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => Some(stamp),
                Err(existing) => Some(existing),
            }
        } else {
            self.runtime.confirm_wait_since.store(0, Ordering::Release);
            None
        }
    }

    fn bound(&self) -> Option<String> {
        self.info.agent_session_id.clone()
    }

    fn statusline(&self) -> Option<Value> {
        self.manager.statusline(&self.info.id)
    }

    fn registered(&mut self) {
        self.runtime
            .trust_launch_binding
            .store(false, Ordering::Release);
        if !self.runtime.registered.swap(true, Ordering::Relaxed) {
            if self.runtime.saw_startup_prompt.load(Ordering::Relaxed) {
                self.runtime.ready.store(now(), Ordering::Relaxed);
            }
            self.manager.queue_wake.notify_one();
        }
    }

    fn startup_prompt(&mut self) -> Option<crate::startup::Prompt> {
        self.runtime.startup_prompt()
    }

    fn program_state(&mut self) -> Option<String> {
        self.runtime
            .program
            .lock()
            .unwrap()
            .as_ref()
            .map(|(state, _)| state.clone())
    }

    fn paused(&mut self, conversation: &str) -> Option<transcript::Paused> {
        self.manager.paused(self.runtime, self.info, conversation)
    }

    fn screen_prompt(&mut self) -> Option<crate::approvals::ScreenPrompt> {
        self.runtime.screen_prompt_snapshot().0
    }

    fn screen_wait(&mut self) -> Option<crate::approvals::ScreenWait> {
        self.runtime.screen_wait()
    }

    fn screen_reconnecting(&mut self) -> Option<crate::harness::CliReconnecting> {
        self.runtime.screen_reconnecting()
    }

    fn has_open_screen_approval(&self) -> bool {
        self.runtime.has_open_screen_approval()
    }
}

/// 在後端裡開終端與 CLI（沒有保管程序時：`TAP_CODE_HOLD=0`，或 Windows 上執行內核所在的 Job 不讓保管程序脫離）。
fn open_local(
    id: &str,
    program: &str,
    args: &[String],
    cwd: &Path,
    env: &[(String, String)],
    env_remove: &[String],
    size: PtySize,
) -> Result<Launched> {
    let cwd = crate::winpath::strip_verbatim_path(cwd.to_path_buf());
    let unwrapped = agents::unwrap_windows_cmd_for_env(Path::new(program), env, env_remove);
    let mut extra_env = Vec::new();
    if let Some(node_path) = unwrapped.as_ref().and_then(|t| t.node_path.as_deref()) {
        extra_env.push(("NODE_PATH".to_string(), node_path.to_string()));
    }
    let (program_path, prefix_args): (&Path, &[String]) = match &unwrapped {
        Some(target) => (target.program.as_path(), target.prefix_args.as_slice()),
        None => (Path::new(program), &[]),
    };
    let opened = crate::system::pty::open_and_spawn(&crate::system::pty::SpawnSpec {
        program: program_path,
        prefix_args,
        args,
        cwd: &cwd,
        env,
        env_remove,
        extra_env: &extra_env,
        size,
    })?;
    let reader = opened.reader;
    let writer = opened.writer;
    let child = opened.child;
    // 結束經 `holder::Hangup`：漏接第一次 SIGHUP 的（剛啟動、正在處理 Ctrl+C 的 bash）在
    // `holder::END_RESEND` 後補送一次；送訊號與收屍共用一把鎖，收屍之後不送。沒有訊號的系統
    // （Windows）照它拿著的程序代碼做：先關 ConPTY，逾時再結束這個會話的 Job（見 `holder::Hangup`）。
    let hangup = holder::Hangup::of(&*child);
    // Windows：CLI 一開好就放進這個會話的 Job，後端記著（「本机」頁照它認、會話結束後照它收）。
    let job = holder::session_job(id, &hangup);
    if let Some(job) = &job {
        crate::system::job::keep(id, Arc::clone(job));
    }
    let hangup = hangup.with_job(job);
    let pid = child.process_id();
    Ok(Launched {
        pid,
        guard_root: pid.and_then(|pid| {
            crate::memory_guard::targets::StartupRoot::capture(id, pid, Path::new(program))
        }),
        writer,
        master: Some(opened.master),
        killer: Box::new(hangup.clone()),
        held: None,
        source: Source::Local {
            reader,
            child,
            hangup,
        },
    })
}

/// 開好了的程序：寫輸入、調大小、結束用的，與讀輸出的那一頭。
struct Launched {
    pid: Option<u32>,
    guard_root: Option<crate::memory_guard::targets::StartupRoot>,
    writer: Box<dyn Write + Send>,
    master: Option<Box<dyn MasterPty + Send>>,
    killer: Box<dyn ChildKiller + Send + Sync>,
    held: Option<Arc<holder::Link>>,
    source: Source,
}

impl Launched {
    /// 保管程序拿著的：輸入、結束都經它。
    fn held(
        link: Arc<holder::Link>,
        pid: u32,
        guard_root: Option<crate::memory_guard::targets::StartupRoot>,
        reader: holder::LinkReader,
    ) -> Self {
        Self {
            pid: Some(pid),
            guard_root,

            writer: Box::new(holder::LinkWriter(Arc::clone(&link))),
            master: None,
            killer: Box::new(holder::LinkKiller(Arc::clone(&link))),
            held: Some(Arc::clone(&link)),
            source: Source::Held { reader, link },
        }
    }

    /// 開好了卻沒用上（存不進資料庫）：結束它。
    fn abandon(self) {
        let mut killer = self.killer;
        let _ = killer.kill();
        match self.source {
            Source::Local {
                mut child, hangup, ..
            } => {
                // 經同一把鎖收屍：補送不會送到已收屍的 PID。
                let _ = hangup.reap(&mut child);
            }
            Source::Held { link, .. } => link.done(),
        }
    }
}

/// 讀輸出的那一頭：本機的終端（讀到結束再等結束碼），或保管程序（它說 CLI 結束了）。
enum Source {
    Local {
        reader: Box<dyn Read + Send>,
        child: Box<dyn portable_pty::Child + Send + Sync>,
        /// 結束訊號與收屍共用的那一把鎖（見 `holder::Hangup`）。
        hangup: holder::Hangup,
    },
    Held {
        reader: holder::LinkReader,
        link: Arc<holder::Link>,
    },
}

/// 建執行中狀態要的（見 `Manager::install`）。
struct Running {
    info: SessionInfo,
    journal: Journal,
    size: (u16, u16),
    launched: Launched,
    name: Option<String>,
    pinned: Option<u64>,
    topic: Option<String>,
    review: Option<Review>,
    queue: Queue,
    config: Option<String>,
    preset: Vec<String>,
    /// 啟動時用的執行檔與版本（CLI 更新了之後提示重新連接，見 reconnect.rs）。
    program: Option<reconnect::Program>,
    started: u64,
    resumed: bool,
    trust_launch_binding: bool,
    /// CLI 開著括號粘貼（後端重啟、接回保管程序拿著的 CLI 時照記下來的，見 `restored_paste`）。
    bracketed: bool,
    /// 啟動時掛了 MessageDisplay hook（見 `shows_messages`；接回時照保管程序記著的）。
    shows: bool,
    /// 啟動時掛上的 Tap-Code hook（見 `launched_hooks`）。
    hooks: Vec<String>,
    /// 本會話啟動時使用的獨立帳號設定檔目錄（預設帳號時為 `None`）。
    profile_dir: Option<PathBuf>,
}

/// 接回保管程序拿著的 CLI 時：它啟動時掛了哪些 Tap-Code hook。舊的保管程序沒記這一項：照 CLI 那時一定會掛
/// 的（harness/ 的 `Cli::legacy_hooks`：Claude Code 的 statusLine 與審批，加上記著的 MessageDisplay）。
fn launched_hooks(meta: &Value, agent: &str) -> Vec<String> {
    if let Some(list) = meta["hooks"].as_array() {
        return list
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect();
    }
    Kind::of(agent)
        .cli()
        .map(|cli| cli.legacy_hooks(meta["shows"].as_bool() == Some(true)))
        .unwrap_or_default()
}

/// 讀取的執行緒：輸出寫進回放、推給頁面、看 CLI 送出的訊號；程序結束了記下結束碼。
struct Pump {
    runtime: Arc<Runtime>,
    store: Arc<Store>,
    changed: Arc<Notify>,
    stopping: Arc<AtomicBool>,
    /// 保管程序的 socket：斷了但後端沒在關時重新接上。
    socket: Option<PathBuf>,
    /// 結束的會話記在這裡（見 `Manager::ended`）。
    ended: Arc<Mutex<HashMap<String, std::time::Instant>>>,
}

/// 讀取怎麼結束的。
enum Ended {
    /// CLI 結束了（結束碼；不知道時沒有）。`local`：本機開的終端（後端在關時可能是被它結束的）。
    Exited { code: Option<u32>, local: bool },
    /// 後端要關了，跟保管程序斷開：CLI 照樣跑，什麼都不記。
    Detached,
}

impl Pump {
    fn run(self, source: Source) {
        let mut scanner = Scanner::new();
        let mut signals = Vec::new();
        let mut title_saved = 0u64;
        let mut pulse_notified = 0u64;
        let runtime = &self.runtime;
        let uses_screen_approvals = {
            let agent = runtime.info.lock().unwrap().agent.clone();
            Kind::of(&agent)
                .cli()
                .is_some_and(|cli| cli.uses_screen_approvals())
        };
        // 終端畫面解析與團隊時間線投影（含資料庫與團隊寫鎖）全部移出 PTY 讀取執行緒，
        // 交由單一序列化背景執行緒合併處理，確保先寫卡、後收場且絕不阻塞 CLI 輸出。
        let screen_sync = uses_screen_approvals.then(|| {
            let signal = Arc::new((Mutex::new((false, false)), std::sync::Condvar::new()));
            let sig_bg = Arc::clone(&signal);
            let rt_bg = Arc::clone(&self.runtime);
            let store_bg = Arc::clone(&self.store);
            let changed_bg = Arc::clone(&self.changed);
            let handle = std::thread::Builder::new()
                .name("tap-screen-sync".into())
                .spawn(move || {
                    let (lock, cv) = &*sig_bg;
                    // 上一次推給頁面的等待區域（指紋、代數）：只在 CLI 等你時比較，原文或代數變了就推送，退路卡片跟著更新。
                    let mut wait_shown: Option<(String, u64)> = None;
                    // 提問還對不上會話紀錄時，下一次重查要等多久；已重查幾次（有新輸出就重新計數）。
                    let mut recheck_wait: Option<std::time::Duration> = None;
                    let mut rechecks = 0u32;
                    loop {
                        let fresh = {
                            let mut st = lock.lock().unwrap();
                            while !st.0 && !st.1 {
                                if let Some(wait) = recheck_wait {
                                    let (next_st, timeout) = cv.wait_timeout(st, wait).unwrap();
                                    st = next_st;
                                    if timeout.timed_out() {
                                        break;
                                    }
                                } else {
                                    st = cv.wait(st).unwrap();
                                }
                            }
                            if st.1 {
                                break;
                            }
                            std::mem::take(&mut st.0)
                        };
                        if fresh {
                            rechecks = 0;
                            // 短暫合併同一批終端重畫幀，降低無效重放。
                            std::thread::sleep(std::time::Duration::from_millis(120));
                            let mut st = lock.lock().unwrap();
                            if st.1 {
                                break;
                            }
                            st.0 = false;
                        }
                        let at = now();
                        let prompt = rt_bg.screen_prompt();
                        let has_prompt = prompt.is_some();
                        let needs_record_recheck = match &prompt {
                            Some(p) => p.is_question && !p.write_in_mode && !p.record_backed,
                            None => rt_bg.has_pending_unmatched_question(),
                        };
                        recheck_wait = (needs_record_recheck && rt_bg.uses_question_record())
                            .then(|| record_recheck_wait(rechecks))
                            .flatten();
                        rechecks += u32::from(recheck_wait.is_some());
                        let mut changed =
                            crate::approvals::sync_screen_approval(&store_bg, &rt_bg, prompt, at);
                        let waiting_screen = has_prompt || rt_bg.has_waiting_screen_panel();
                        if waiting_screen {
                            let mut detail = rt_bg.cli_extra.lock().unwrap().detail;
                            detail.wait_grace_since = None;
                            if rt_bg.observe_cli(CliState::Waiting, detail, at) {
                                changed = true;
                            }
                        }
                        let wait = rt_bg.screen_wait_shown();
                        if wait.is_some() && !has_prompt && recheck_wait.is_none() {
                            rt_bg.note_unreadable_screen();
                        }
                        if wait != wait_shown {
                            wait_shown = wait;
                            changed = true;
                            let _ = rt_bg.events.send(Event::Screen);
                        }
                        if changed {
                            changed_bg.notify_waiters();
                        }
                    }
                })
                .ok();
            (signal, handle)
        });
        let mut feed = |bytes: &[u8], offset: Option<u64>| {
            let saved = {
                let mut journal = runtime.journal.lock().unwrap();
                if runtime.events.receiver_count() > 1 {
                    runtime
                        .merge_after
                        .store(journal.latest() + 1, Ordering::Release);
                }
                match journal.append_at(bytes, offset) {
                    Ok(frame) => {
                        let _ = runtime.events.send(Event::Output(frame));
                        true
                    }
                    Err(_) => {
                        *runtime.disk_error.lock().unwrap() =
                            Some("输出回放写入失败；实时输出仍可查看".into());
                        let _ = runtime.events.send(Event::Output(Frame {
                            sequence: journal.latest(),
                            data: bytes.into(),
                        }));
                        let _ = runtime
                            .events
                            .send(Event::Error("输出回放写入失败，请检查后端磁盘".into()));
                        false
                    }
                }
            };
            scanner.feed(bytes, &mut signals);
            let at = now();
            let observed = runtime.observe(at, &mut signals);
            if let Some((signal, _)) = &screen_sync {
                let (lock, cv) = &**signal;
                let mut st = lock.lock().unwrap();
                if !st.0 {
                    st.0 = true;
                    cv.notify_one();
                }
            }
            if observed.attention || observed.title || at.saturating_sub(pulse_notified) >= 1000 {
                pulse_notified = at;
                self.changed.notify_waiters();
            }
            // 標題可能隨 CLI 狀態頻繁變動，最多每 5 秒寫入一次資料庫。
            if observed.title && at.saturating_sub(title_saved) >= 5000 {
                title_saved = at;
                let info = runtime.info.lock().unwrap().clone();
                let _ = self.store.update_session(&info);
            }
            saved
        };
        let ended = match source {
            Source::Local {
                mut reader,
                mut child,
                hangup,
            } => {
                // Windows 的 ConPTY：CLI 結束後輸出讀不到結束（EOF），要關掉終端（ClosePseudoConsole）才會。
                // 拿得到程序代碼的系統（只有 Windows）另開一條執行緒等 CLI 結束，結束了就關掉終端。關掉之前
                // 寫出來的照樣讀得到；CLI 留在背景、還連著這個終端的程式會收到關閉事件（CTRL_CLOSE_EVENT）。
                // 先拿出來再關，不拿著鎖等（ClosePseudoConsole 在較舊的 Windows 上要等輸出被讀完）。Unix 照舊
                // 讀到 EOF（留在背景、還開著終端的程式都結束）才算結束。
                if let Some(process) = hangup.process() {
                    // 結束會話時也是先關掉終端（見 `holder::Hangup`）；拿 Weak，不讓會話拿著自己。
                    let weak = Arc::downgrade(&self.runtime);
                    hangup.on_close(move || {
                        if let Some(runtime) = weak.upgrade() {
                            let master = runtime.master.lock().unwrap().take();
                            drop(master);
                        }
                    });
                    let runtime = Arc::clone(&self.runtime);
                    std::thread::spawn(move || {
                        process.wait();
                        let master = runtime.master.lock().unwrap().take();
                        drop(master);
                    });
                }
                let mut buffer = [0u8; 16384];
                loop {
                    match reader.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(length) => {
                            feed(&buffer[..length], None);
                        }
                    }
                }
                Ended::Exited {
                    code: hangup.reap(&mut child),
                    local: true,
                }
            }
            Source::Held {
                mut reader,
                mut link,
            } => {
                let initial = runtime.journal.lock().unwrap().held_end().unwrap_or(0);
                if initial != 0 {
                    runtime.held_ack.persisted.store(initial, Ordering::Release);
                    link.ack(initial);
                }
                loop {
                    match reader.next() {
                        holder::Incoming::Output { offset, data } => {
                            let end = offset + data.len() as u64;
                            // v1 補送最多 256 KiB，回放每筆最多 64 KiB；每筆都能獨立接回。
                            let mut start = offset;
                            let mut saved = true;
                            for chunk in data.chunks(64 * 1024) {
                                saved &= feed(chunk, Some(start));
                                start += chunk.len() as u64;
                            }
                            if !saved {
                                continue;
                            }
                            // 先寫進回放才通知這條連線的獨立 ACK 執行緒送出最新位置；讀取執行緒絕不等待寫出。
                            runtime.held_ack.persisted.store(end, Ordering::Release);
                            link.ack(end);
                        }
                        holder::Incoming::Exit(code) => {
                            let persisted = runtime.held_ack.persisted.load(Ordering::Acquire);
                            if persisted > 0 {
                                link.ack(persisted);
                            }
                            link.done();
                            break Ended::Exited {
                                code: Some(code),
                                local: false,
                            };
                        }
                        holder::Incoming::Closed if self.stopping.load(Ordering::Relaxed) => {
                            break Ended::Detached;
                        }
                        // 斷了，後端卻沒在關：保管程序還在就重新接上（從實際已寫入回放的位置接著讀）。
                        holder::Incoming::Closed => {
                            let persisted = runtime.held_ack.persisted.load(Ordering::Acquire);
                            let resume_from = (persisted > 0).then_some(persisted);
                            let again = self
                                .socket
                                .as_deref()
                                .and_then(|socket| holder::Link::connect(socket, resume_from).ok());
                            let Some((next, _, next_reader)) = again else {
                                break Ended::Exited {
                                    code: None,
                                    local: false,
                                };
                            };
                            if persisted > 0 {
                                next.ack(persisted);
                            }
                            *runtime.writer.lock().unwrap() =
                                Some(Box::new(holder::LinkWriter(Arc::clone(&next))));
                            *runtime.killer.lock().unwrap() =
                                Some(Box::new(holder::LinkKiller(Arc::clone(&next))));
                            let previous = runtime.held.lock().unwrap().replace(Arc::clone(&next));
                            drop(previous);
                            link = next;
                            reader = next_reader;
                        }
                    }
                }
            }
        };
        let Ended::Exited { code, local } = ended else {
            return;
        };
        let _ = runtime.reaped_exit.set(code);
        // 本機開的終端，後端正在關（部署、重啟）時被結束的：不記成結束，資料庫裡留著「執行中」，
        // 下次啟動時標成這次重啟停掉的（頁面提示一鍵恢復）。systemd 會同時送信號給整組程序，CLI
        // 可能比後端先收到：不是我們自己結束的，就等一下下看後端是不是也在關。
        let mut interrupted = false;
        if local {
            if !runtime.ending.load(Ordering::Relaxed) {
                for _ in 0..10 {
                    if self.stopping.load(Ordering::Relaxed) {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
            interrupted = self.stopping.load(Ordering::Relaxed);
        }
        let ended = {
            let mut info = runtime.info.lock().unwrap();
            if runtime.hibernating.load(Ordering::Relaxed) {
                info.hibernated = true;
            }
            if interrupted {
                info.status = "interrupted".into();
                if info.hibernated {
                    let _ = self.store.update_session(&info);
                }
                None
            } else {
                info.status = "exited".into();
                info.exit_code = code;
                if self.store.update_session(&info).is_err() {
                    let _ = runtime
                        .events
                        .send(Event::Error("会话退出状态未能保存".into()));
                }
                Some((info.title.clone(), info.agent.clone()))
            }
        };
        // 日誌：放開會話的鎖再記。內建的 CLI 寫名稱（自己加的寫代號，這裡沒有清單）。
        if let Some((title, agent)) = ended {
            let name = crate::agents::defs::name_of(&agent, &[]);
            crate::log_info!(
                "会话已结束：{}（退出码 {}）",
                crate::push::with_agent(title, &name),
                code.map_or_else(|| "未知".to_string(), |code| code.to_string())
            );
        }
        runtime.writer.lock().unwrap().take();
        runtime.master.lock().unwrap().take();
        runtime.killer.lock().unwrap().take();
        runtime.held.lock().unwrap().take();
        // 結束的會話還留在清單裡直到後端重啟：終端輸出（最多 8 MB）不再留在記憶體，要看時從檔案讀。
        runtime.journal.lock().unwrap().release();
        // 還沒送出的排隊訊息不悄悄丟掉：標成失敗，恢復對話時帶過去。
        runtime.queue.lock().unwrap().exited();
        runtime.reconnect.lock().unwrap().exited();
        runtime.cli.lock().unwrap().take();
        runtime.streak.lock().unwrap().take();
        runtime.seen.lock().unwrap().take();
        *runtime.shown.lock().unwrap() = Default::default();
        if let Some((signal, handle)) = screen_sync {
            let (lock, cv) = &*signal;
            lock.lock().unwrap().1 = true;
            cv.notify_one();
            if let Some(handle) = handle {
                let _ = handle.join();
            }
        }
        crate::approvals::expire_screen_approvals(&self.store, runtime);
        runtime.touch();
        let _ = runtime.events.send(Event::Status);
        self.changed.notify_waiters();
        // 背景開的開發伺服器、沒跑完的測試不跟著 CLI 結束：過 `REAP_AFTER` 自動收掉。後端正在關時
        // 停掉的不算（下次啟動時標成重啟停掉的，由啟動後的那一次收）。
        if !interrupted {
            let id = runtime.info.lock().unwrap().id.clone();
            mark_ended(&self.ended, &id);
        }
    }
}

type SeenCliVersions = HashMap<PathBuf, (u64, Option<std::time::SystemTime>, Option<String>)>;
static CLI_VERSIONS: std::sync::LazyLock<Mutex<SeenCliVersions>> =
    std::sync::LazyLock::new(Default::default);

pub(super) fn cached_cli_version_of(program: &Path) -> Option<String> {
    let resolved = std::fs::canonicalize(program).unwrap_or_else(|_| program.to_path_buf());
    let metadata = std::fs::metadata(&resolved).ok()?;
    let stamp = (metadata.len(), metadata.modified().ok());
    CLI_VERSIONS
        .lock()
        .ok()?
        .get(&resolved)
        .filter(|(len, modified, _)| (*len, *modified) == stamp)
        .and_then(|(_, _, version)| version.clone())
}

/// CLI 的版本（`--version`）：要不要掛 MessageDisplay、Codex 的 hook 都照它（更舊的不認得，Claude Code 會停在
/// 設定警告上，Codex 的設定寫法可能不同），問不出來就不掛。同一個執行檔（實際路徑、大小、修改時間都沒變）只問
/// 一次；自動更新換了檔案就再問。
fn cli_version(program: &Path, path: Option<&std::ffi::OsString>, cwd: &Path) -> Option<String> {
    let executable = agents::resolve_executable(program).unwrap_or_else(|| program.to_path_buf());
    let resolved = std::fs::canonicalize(&executable).unwrap_or_else(|_| executable.clone());
    let metadata = std::fs::metadata(&resolved).ok()?;
    let stamp = (metadata.len(), metadata.modified().ok());
    if let Some((len, modified, version)) = CLI_VERSIONS.lock().unwrap().get(&resolved) {
        if (*len, *modified) == stamp {
            return version.clone();
        }
    }
    let version = agents::checks::run(
        &executable,
        &["--version".to_string()],
        &[],
        path,
        cwd,
        std::time::Duration::from_secs(5),
    )
    .ok()
    .filter(agents::checks::Run::ok)
    .and_then(|run| agents::checks::version_of(&format!("{}\n{}", run.stdout, run.stderr)));
    CLI_VERSIONS
        .lock()
        .unwrap()
        .insert(resolved, (stamp.0, stamp.1, version.clone()));
    version
}

/// 這一版 CLI 掛不掛得上這個 hook：不用看版本的都掛；要看版本的，問不出版本就不掛。
fn hook_fits(hook: &agents::hooks::Hook, version: Option<&str>) -> bool {
    agents::hooks::supported(hook, version) == Some(true)
}

/// 會話結束或刪掉了：記下時間，`REAP_AFTER` 之後收掉它留下的程式。
fn mark_ended(ended: &Mutex<HashMap<String, std::time::Instant>>, id: &str) {
    ended
        .lock()
        .unwrap()
        .insert(id.to_string(), std::time::Instant::now());
    crate::resources::reap_soon();
}

/// 還沒滿 `REAP_AFTER` 的（`since` 是各自結束了多久）裡最快滿的還要等多久；計時器可能早一點醒來，
/// 多等一點，醒來時一定滿了。
fn next_reap(since: impl Iterator<Item = std::time::Duration>) -> Option<std::time::Duration> {
    since
        .filter_map(|since| crate::resources::REAP_AFTER.checked_sub(since))
        .min()
        .map(|left| left + std::time::Duration::from_millis(50))
}

/// 一個會話留下的程式現在能不能收：這個後端看著結束的（`since` 是結束了多久）滿 `REAP_AFTER` 才收；
/// 沒看著的照資料庫裡的狀態（`status`，沒有這個會話時是 None）：已結束的收，執行中與不認得的不收。
fn reap_due(since: Option<std::time::Duration>, status: impl FnOnce() -> Option<String>) -> bool {
    match since {
        Some(since) => since >= crate::resources::REAP_AFTER,
        None => status().is_some_and(|status| status != "running"),
    }
}

/// 中斷這一輪要送的位元組：Esc 或 Ctrl+C（照 CLI 外掛的 `Cli::interrupt`，見 `defs::interrupt_of`）。
fn interrupt_bytes(key: defs::Interrupt) -> &'static [u8] {
    match key {
        defs::Interrupt::Escape => &[0x1b],
        defs::Interrupt::Control => &[0x03],
    }
}

/// 這個狀態下要不要替你按中斷鍵：只在 CLI 正在做這一輪（Busy）或停下來等你回應（Waiting）時按。空著時
/// 按 Ctrl+C 會讓 CLI 直接退出（連按兩次）；只剩背景命令在跑、讀不出狀態時也沒有要停的這一輪。
fn interrupts(state: CliState) -> bool {
    matches!(state, CliState::Busy | CliState::Waiting)
}

pub struct Observed {
    pub attention: bool,
    pub title: bool,
}

/// 已結束的會話在清單裡的樣子：保存的資料加上自訂名稱、對話主題、置頂與隱藏的時間。
fn stored_entry(
    info: &SessionInfo,
    name: Option<String>,
    topic: Option<String>,
    pinned: Option<u64>,
    hidden: Option<u64>,
    review: Option<Review>,
) -> Result<Value> {
    let mut value = serde_json::to_value(info)?;
    if let Some(review) = review {
        value["review"] = serde_json::to_value(review)?;
    }
    if let Some(name) = name {
        value["name"] = Value::String(name);
    }
    if let Some(topic) = topic {
        value["topic"] = Value::String(topic);
    }
    if let Some(at) = pinned {
        value["pinnedAt"] = Value::from(at);
    }
    if let Some(at) = hidden {
        value["hiddenAt"] = Value::from(at);
    }
    Ok(value)
}

impl Runtime {
    /// 子程序這一刻是否仍在執行（未收屍、非殭屍態、PID 未被重用）：
    /// 供重新連接在判定成功前直接覆核，避免程序剛退出而 `info.status` 尚未更新時誤判成功。
    pub(super) fn process_running(&self) -> bool {
        if self.reaped_exit.get().is_some() || self.info.lock().unwrap().status != "running" {
            return false;
        }
        let Some(pid) = self.pid else {
            return true;
        };
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            let Some(proc) = crate::system::process(pid) else {
                return false;
            };
            if proc.zombie {
                return false;
            }
            #[cfg(target_os = "linux")]
            if let Some(root) = &self.guard_root {
                if proc.start != root.identity.start_ticks {
                    return false;
                }
            }
            true
        }
        #[cfg(windows)]
        {
            crate::system::alive(pid)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
        {
            let _ = pid;
            true
        }
    }

    pub(super) fn reaped_exit(&self) -> Option<Option<u32>> {
        self.reaped_exit.get().copied()
    }
    pub fn snapshot(&self) -> Value {
        let mut value = serde_json::to_value(self.info.lock().unwrap().clone()).unwrap_or_default();
        // 團隊成員席位的記憶體上限狀態（團隊頁照它標「未受内存上限保护」；見 teams/member_limits.rs）。
        if let Some(limit) = value["id"]
            .as_str()
            .and_then(crate::teams::member_limits::status)
        {
            value["memberLimit"] = limit;
        }
        value["activity"] =
            serde_json::to_value(self.activity.lock().unwrap().clone()).unwrap_or_default();
        if let Some(name) = self.name.lock().unwrap().clone() {
            value["name"] = Value::String(name);
        }
        if let Some(review) = self.review.lock().unwrap().as_ref() {
            value["review"] = serde_json::to_value(review).unwrap_or_default();
        }
        {
            let ports = self.ports.lock().unwrap();
            if !ports.is_empty() {
                value["ports"] = serde_json::to_value(&*ports).unwrap_or_default();
            }
        }
        if let Some(topic) = self.topic.lock().unwrap().clone() {
            value["topic"] = Value::String(topic);
        }
        if let Some(at) = *self.pinned.lock().unwrap() {
            value["pinnedAt"] = Value::from(at);
        }
        if let Some(at) = *self.hidden.lock().unwrap() {
            value["hiddenAt"] = Value::from(at);
        }
        {
            let queue = self.queue.lock().unwrap();
            if !queue.is_empty() {
                value["queue"] = serde_json::to_value(queue.items()).unwrap_or_default();
            }
        }
        let cli = *self.cli.lock().unwrap();
        if let Some((state, since)) = cli {
            value["cli"] = serde_json::json!({ "state": state, "since": since });
            // 照通用 Cli 介面宣告此會話由後端畫面審批接管，核心不分支 CLI ID。
            if value["agent"]
                .as_str()
                .and_then(|agent| Kind::of(agent).cli())
                .is_some_and(|cli| cli.uses_screen_approvals())
            {
                value["cli"]["screenApprovals"] = Value::Bool(true);
            }
            if let Some(streak) = *self.streak.lock().unwrap() {
                if state != CliState::Idle {
                    // 頁面照「現在減去它」算這一段做了多久：前面幾截做過的時間往前推。
                    value["cli"]["workingSince"] =
                        Value::from(streak.start.min(since).saturating_sub(streak.banked));
                } else {
                    value["cli"]["workedMs"] = Value::from(streak.worked());
                }
            }
            let detail = self.cli_extra.lock().unwrap().detail;
            if detail.agents > 0 {
                value["cli"]["agents"] = Value::from(detail.agents);
            }
            if detail.workflows > 0 {
                value["cli"]["workflows"] = Value::from(detail.workflows);
            }
            if detail.shells {
                value["cli"]["shells"] = Value::from(true);
            }
            if let Some(prompt) = detail.prompt {
                value["cli"]["prompt"] = serde_json::to_value(prompt).unwrap_or_default();
            }
            if let Some(grace_since) = detail.wait_grace_since {
                value["cli"]["waitGraceSince"] = Value::from(grace_since);
            }
            if let Some(reconnecting) = detail.reconnecting {
                value["cli"]["reconnecting"] =
                    serde_json::to_value(reconnecting).unwrap_or_default();
            }
            // CLI 在等你、有退路卡片：會話清單只帶指紋與代數（有按鍵卡的標記）。畫面原文可能有密鑰（上方對話與工具輸出），
            // 只經這個會話自己的串流送給打開它的頁面（`screen_message`），不推給所有開著會話清單的頁面、不經「服务器」轉送。
            if state == CliState::Waiting {
                if let Some(wait) = self.screen_wait_cached() {
                    value["cli"]["screen"] = serde_json::json!({
                        "fingerprint": wait.fingerprint,
                        "generation": wait.generation,
                    });
                }
            }
            let step = self.step.lock().unwrap();
            if let Some(found) = step.step.as_ref() {
                value["cli"]["step"] = serde_json::to_value(found).unwrap_or_default();
            }
            if !step.tasks.is_empty() {
                value["cli"]["tasks"] = serde_json::to_value(&step.tasks).unwrap_or_default();
            }
            drop(step);
        }
        if let Some(at) = *self.seen.lock().unwrap() {
            value["seenAt"] = Value::from(at);
        }
        // 後端重啟（部署、更新）時會結束的：正在執行、沒有保管程序拿著（`TAP_CODE_HOLD=0` 時後端自己開的
        // 終端）。保管程序拿著的只斷開，照樣跑。更新頁照它寫會不會中斷。
        if value["status"] == "running" && self.held.lock().unwrap().is_none() {
            value["restartEnds"] = Value::from(true);
        }
        if let Some((approval, pending_approval_count)) = crate::approvals::first_with_count(self) {
            value["approval"] = serde_json::to_value(approval).unwrap_or_default();
            value["pendingApprovalCount"] = Value::from(pending_approval_count);
        }
        if !agents::hooks::of(&value["agent"].as_str().unwrap_or_default().to_string()).is_empty() {
            value["hooks"] = serde_json::to_value(&self.hooks).unwrap_or_default();
        }
        if let Some(mut reconnect) = self.reconnect.lock().unwrap().snapshot() {
            if self.typing.load(Ordering::Relaxed) {
                reconnect["typing"] = Value::from(true);
            }
            value["reconnect"] = reconnect;
        }
        value
    }

    /// 記下 CLI 這一刻的狀態；跟上次不同時更新開始時間並推送給各頁面（傳回 true）。細節
    /// （等幾個子代理、背景命令）變了也推，但不算重新開始。判斷不出來的那一刻沿用上次的狀態，不閃動。
    pub fn observe_cli(&self, state: CliState, detail: CliDetail, at: u64) -> bool {
        if state == CliState::Unknown {
            // 判斷不出回合開關時維持原本的狀態與其餘細節，但若先前帶著重連標記且新回報已無重連，
            // 只清除 reconnecting 並推送，避免重連恢復後快照長期殘留「重新连接中」。
            if detail.reconnecting.is_none() {
                let cleared = {
                    let mut extra = self.cli_extra.lock().unwrap();
                    extra.detail.reconnecting.take().is_some()
                };
                if cleared {
                    self.touch();
                    return true;
                }
            }
            return false;
        }
        // 這一段工作：忙、等子代理、等你確認都算在同一段裡。每秒都會來一次，工作中的最近時間跟著往後。
        // 啟動時的選擇畫面（信任這個資料夾⋯）也是等你，但還沒開始做事，不算。
        let working = match state {
            CliState::Busy | CliState::Background => true,
            CliState::Waiting => detail.prompt.is_none(),
            _ => false,
        };
        if working {
            let entered = self.entered.load(Ordering::Relaxed);
            let mut streak = self.streak.lock().unwrap();
            *streak = Some(match *streak {
                // 空下來不到 STREAK_GAP 又接著做（排著的下一則送出、插入的話開了新的一輪）：同一截。
                Some(current) if at.saturating_sub(current.last) <= STREAK_GAP => Streak {
                    last: at,
                    ..current
                },
                // 空了一陣子，這中間沒人送東西給它：是它自己接著做（背景命令跑完、子代理回報、排好的
                // 喚醒），還是同一段，空著的時間不算。
                Some(current) if entered <= current.last => Streak {
                    start: at,
                    last: at,
                    banked: current.worked(),
                },
                // 你交給它新的事：新的一段。
                _ => Streak {
                    start: at,
                    last: at,
                    banked: 0,
                },
            });
        }
        let detail_changed = {
            let mut extra = self.cli_extra.lock().unwrap();
            let changed = extra.detail != detail;
            extra.detail = detail;
            changed
        };
        let mut cli = self.cli.lock().unwrap();
        if cli.is_some_and(|(current, _)| current == state) {
            drop(cli);
            if detail_changed {
                self.touch();
            }
            return detail_changed;
        }
        if matches!(state, CliState::Busy | CliState::Background) {
            self.worked.store(true, Ordering::Relaxed);
        }
        // 第一次看到狀態：當作你已經看過，剛開的會話不會一出現就亮「有新回复」。
        if cli.is_none() {
            self.seen.lock().unwrap().get_or_insert(at);
        }
        let was_waiting = cli.is_some_and(|(current, _)| current == CliState::Waiting);
        *cli = Some((state, at));
        drop(cli);
        // 開始或不再等你：串流照新的狀態送等待區域（沒有新輸出時畫面同步的執行緒不會跑）。
        if was_waiting || state == CliState::Waiting {
            let _ = self.events.send(Event::Screen);
        }
        // 畫面比等你的狀態早到（agy 先畫面板、statusLine 稍後才報）：畫面同步的執行緒那時還不算等你，這裡補記讀不出的畫面。
        if state == CliState::Waiting && !was_waiting {
            self.note_unreadable_screen();
        }
        // 不再等你：下一段等你讀不出時再記一筆。
        if was_waiting && state != CliState::Waiting {
            self.screen_cache.lock().unwrap().unreadable_noted = false;
        }
        self.touch();
        true
    }

    /// 一個頁面已連上（見 stream.rs）。清單裡同一頁（同一個憑據、同一個 `page`）的舊連線，是那一頁網路斷掉時留下的：
    /// 頁面那一頭已經中斷、重新連上，後端這一頭還沒發現（要等 TCP 逾時，前面有反向代理時可能十幾分鐘）。舊的從清單拿掉、
    /// 請它斷開（`Event::Replaced`），它握著的輸入權交給這一條，不必等它逾時、也不必在頁面上「切换到这台」。別的憑據帶著
    /// 同樣的識別碼不算同一頁；沒帶的（舊的頁面）照舊。傳回輸入權有沒有交過來。
    pub fn attend(&self, attendee: Attendee) -> bool {
        self.attend_from(attendee, None)
    }

    /// 同 `attend`，另記下經哪台中轉、原本是哪一台裝置（見 `Relayed`）。
    pub fn attend_from(&self, attendee: Attendee, relayed: Option<Relayed>) -> bool {
        self.attend_from_with_acquire(attendee, relayed, false)
    }

    /// 接上會話並在同一臨界區內依 `acquire` 嘗試申請空出的輸入權（與後續送 `{"type":"acquire"}` 規則完全一致：
    /// 不覆寫在線持有者、不取代他台離線保留權、被明確踢出的原控制端亦不自動取回）。
    pub fn attend_from_with_acquire(
        &self,
        attendee: Attendee,
        relayed: Option<Relayed>,
        acquire: bool,
    ) -> bool {
        // 先鎖輸入權再鎖清單（別處不會反過來同時拿著兩個）：交接的這一刻別的連線拿不到、也看不到一半的狀態。
        let mut controller = self.controller.lock().unwrap();
        let mut attendees = self.attendees.lock().unwrap();
        let stale: Vec<String> = attendees
            .connected
            .iter()
            .filter(|old| {
                attendee.page.is_some()
                    && old.page == attendee.page
                    && old.device == attendee.device
                    && old.owner_key == attendee.owner_key
            })
            .map(|old| old.id.clone())
            .collect();
        attendees.connected.retain(|old| !stale.contains(&old.id));
        for id in &stale {
            attendees.relayed.remove(id);
        }
        if let Some(relayed) = relayed {
            attendees.relayed.insert(attendee.id.clone(), relayed);
        }
        let owner = attendee.owner();
        let reclaimed = controller
            .as_ref()
            .is_some_and(|holder| stale.contains(holder))
            || (controller.is_none() && owner.is_some() && attendees.last_owner == owner);
        let acquired = !reclaimed
            && acquire
            && !(owner.is_some() && owner == attendees.dismissed)
            && controller.is_none()
            && (attendees.last_owner.is_none() || attendees.last_owner == owner);
        let moved = reclaimed || acquired;
        if moved {
            *controller = Some(attendee.id.clone());
            attendees.last_owner = owner;
            if acquired {
                attendees.dismissed = None;
            }
        }
        attendees.connected.push(attendee);
        drop(attendees);
        drop(controller);
        for id in stale {
            let _ = self.events.send(Event::Replaced(id));
        }
        // 輸入權已換到新的連線：各頁面的輸入權與「设备」都更新（stream.rs 收到 Control 時兩個都送）。
        let _ = self.events.send(if moved {
            Event::Control
        } else {
            Event::Devices
        });
        moved
    }

    pub(crate) fn has_attendee(&self, id: &str) -> bool {
        self.attendees
            .lock()
            .unwrap()
            .connected
            .iter()
            .any(|item| item.id == id)
    }

    /// 請求空位不改變離線裝置的保留權，只有明確接管才取代它。
    pub fn claim_control(&self, id: &str, takeover: bool) {
        let mut controller = self.controller.lock().unwrap();
        let mut attendees = self.attendees.lock().unwrap();
        let Some(attendee) = attendees.connected.iter().find(|item| item.id == id) else {
            return;
        };
        let owner = attendee.owner();
        if !takeover && owner.is_some() && owner == attendees.dismissed {
            return;
        }
        if takeover
            || (controller.is_none()
                && (attendees.last_owner.is_none() || attendees.last_owner == owner))
        {
            *controller = Some(id.to_owned());
            attendees.last_owner = owner;
            attendees.dismissed = None;
        }
        drop(attendees);
        drop(controller);
        let _ = self.events.send(Event::Control);
    }

    pub fn control_state(&self, id: &str) -> (bool, bool, bool) {
        let holder = self.controller.lock().unwrap();
        let reserved = holder.is_none() && self.attendees.lock().unwrap().last_owner.is_some();
        (
            holder.as_deref() == Some(id),
            holder.is_some() || reserved,
            reserved,
        )
    }

    fn reserved_matches_owner(
        owner: &ControlOwner,
        credential_id: &str,
        page: Option<&String>,
        owner_key: Option<&String>,
    ) -> bool {
        match owner {
            ControlOwner::Device(credential, key) => {
                credential == credential_id && owner_key == Some(key)
            }
            ControlOwner::Page(credential, held) => {
                credential == credential_id && owner_key.is_none() && page == Some(held)
            }
        }
    }

    fn check_team_leader_input_locked(
        controller: &Option<String>,
        attendees: &Attendance,
        auth: LeaderInputAuth<'_>,
    ) -> std::result::Result<(), LeaderControlDenial> {
        let page = auth.page.and_then(crate::stream::page_key);
        let owner_key = auth.owner_key.and_then(crate::stream::page_key);
        let has_identity = page.is_some() || owner_key.is_some();

        if let Some(holder_id) = controller.as_deref() {
            // 與 `Runtime::attend` 一致：只比對不對其他頁面公開的 `page`、`device` 與 `owner_key`，不接受公開的 `attachmentId`。
            let matches_holder = attendees
                .connected
                .iter()
                .find(|att| att.id == holder_id)
                .is_some_and(|holder| {
                    page.is_some()
                        && holder.page == page
                        && holder.device == auth.credential_id
                        && holder.owner_key == owner_key
                });
            return if matches_holder {
                Ok(())
            } else {
                Err(LeaderControlDenial::Occupied)
            };
        }

        if let Some(owner) = attendees.last_owner.as_ref() {
            // 輸入權保留給離線裝置時，若送出請求的正是同一台裝置的同一個安裝（串流尚未接回），直接放行。
            return if Self::reserved_matches_owner(
                owner,
                auth.credential_id,
                page.as_ref(),
                owner_key.as_ref(),
            ) {
                Ok(())
            } else {
                Err(LeaderControlDenial::Reserved)
            };
        }

        if auth.freshly_woken || !has_identity {
            Ok(())
        } else {
            Err(LeaderControlDenial::Unclaimed)
        }
    }

    /// 檢查團隊發送接口送給執行中統籌會話的訊息是否來自持有輸入權的裝置。
    pub fn verify_team_leader_input(
        &self,
        auth: LeaderInputAuth<'_>,
    ) -> std::result::Result<(), LeaderControlDenial> {
        // 先鎖輸入權再鎖清單，與 `attend`、`claim_control`、`remove_attendee` 順序一致。
        let controller = self.controller.lock().unwrap();
        let attendees = self.attendees.lock().unwrap();
        Self::check_team_leader_input_locked(&controller, &attendees, auth)
    }

    pub(crate) fn with_team_input<T>(
        &self,
        auth: LeaderInputAuth<'_>,
        work: impl FnOnce() -> T,
    ) -> Result<T, LeaderControlDenial> {
        let controller = self.controller.lock().unwrap();
        let attendees = self.attendees.lock().unwrap();
        Self::check_team_leader_input_locked(&controller, &attendees, auth)?;
        drop(attendees);
        let result = work();
        drop(controller);
        Ok(result)
    }

    /// 交接只在可立即取得輸入入口時核對，不和正在寫入的操作交錯。
    pub(crate) fn try_team_handoff<T>(&self, work: impl FnOnce() -> T) -> Option<T> {
        let _input = self.input_gate.try_lock().ok()?;
        Some(work())
    }

    pub(crate) fn handover_ticket(&self) -> u64 {
        self.queue.lock().unwrap().input_ticket()
    }

    pub(crate) fn require_handover_input(&self, ticket: u64) -> Result<()> {
        self.queue.lock().unwrap().require_input(ticket)
    }

    /// 定時銷假可略過裝置權限，不能略過輸入與佇列入口。
    pub(crate) fn with_handover_control<T>(
        &self,
        auth: Option<LeaderInputAuth<'_>>,
        work: impl FnOnce() -> T,
    ) -> Result<T, LeaderControlDenial> {
        let controller = self.controller.lock().unwrap();
        if let Some(auth) = auth {
            let attendees = self.attendees.lock().unwrap();
            Self::check_team_leader_input_locked(&controller, &attendees, auth)?;
            if controller.is_none() && attendees.last_owner.is_none() {
                return Err(LeaderControlDenial::Unclaimed);
            }
        }
        let result = work();
        drop(controller);
        Ok(result)
    }

    /// 將團隊訊息排入此會話佇列；若提供 `leader_auth`，在持著 `controller` 鎖的同一臨界區內完成持有者確認與入列，
    /// 確保確認通過到實際入列之間不會被另一台裝置的接管操作插入。
    #[cfg(test)]
    pub(crate) fn enqueue_team_parts(
        &self,
        texts: &[String],
        at: u64,
        origin: crate::queue::QueueOrigin,
        notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
        leader_auth: Option<LeaderInputAuth<'_>>,
    ) -> Result<bool> {
        self.enqueue_team_parts_routed(texts, at, origin, notice, leader_auth, None)
    }

    #[cfg(test)]
    pub(crate) fn enqueue_team_parts_routed(
        &self,
        texts: &[String],
        at: u64,
        origin: crate::queue::QueueOrigin,
        notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
        leader_auth: Option<LeaderInputAuth<'_>>,
        route: Option<&crate::teams::leadership::Route>,
    ) -> Result<bool> {
        self.enqueue_team_parts_routed_with_origins(
            texts,
            at,
            origin,
            notice,
            None,
            leader_auth,
            route,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn enqueue_team_parts_routed_with_origins(
        &self,
        texts: &[String],
        at: u64,
        origin: crate::queue::QueueOrigin,
        notice: Option<(usize, crate::queue::TeamNoticeDelivery)>,
        origins: Option<&[crate::message_origin::QueuedOrigin]>,
        leader_auth: Option<LeaderInputAuth<'_>>,
        route: Option<&crate::teams::leadership::Route>,
    ) -> Result<bool> {
        let was_busy = matches!(
            self.cli.lock().unwrap().map(|(s, _)| s),
            Some(CliState::Busy | CliState::Background)
        );
        let controller_guard = if let Some(auth) = leader_auth {
            let controller = self.controller.lock().unwrap();
            let attendees = self.attendees.lock().unwrap();
            Self::check_team_leader_input_locked(&controller, &attendees, auth)
                .map_err(anyhow::Error::new)?;
            drop(attendees);
            Some(controller)
        } else {
            None
        };
        {
            let mut queue = self.queue.lock().unwrap();
            if let Some(route) = route {
                queue.push_to_leader_with_origins(
                    texts,
                    at,
                    origin,
                    notice,
                    origins,
                    route,
                    |_, _| Ok(()),
                )?;
            } else {
                queue.push_many_with_origins(texts, at, origin, notice, origins)?;
            }
        }
        drop(controller_guard);
        self.touch();
        Ok(was_busy)
    }

    pub fn kick(&self, caller: &str, target: &str) {
        self.remove_attendee(target, Some(caller));
    }

    pub fn leave(&self, id: &str) {
        self.remove_attendee(id, None);
    }

    /// 一般離線只撤下 socket；明確斷開控制端才撤銷保留權。舊 socket 不能搶在 Kick 通知送達前取回。
    fn remove_attendee(&self, id: &str, kicked_by: Option<&str>) {
        let mut controller = self.controller.lock().unwrap();
        let mut attendees = self.attendees.lock().unwrap();
        if kicked_by.is_some_and(|caller| {
            caller == id || !attendees.connected.iter().any(|p| p.id == caller)
        }) {
            return;
        }
        let Some(at) = attendees.connected.iter().position(|p| p.id == id) else {
            return;
        };
        let leaving = attendees.connected.remove(at);
        let leaving_relay = attendees.relayed.remove(id).map(|relayed| relayed.device);
        let held = controller.as_deref() == Some(id);
        if held {
            attendees.reserved_relay = leaving_relay;
        }
        if held {
            *controller = None;
            if kicked_by.is_some() {
                attendees.last_owner = None;
                attendees.dismissed = leaving.owner();
            }
        }
        drop(attendees);
        drop(controller);
        if kicked_by.is_some() {
            let _ = self.events.send(Event::Kick(id.to_owned()));
        }
        let _ = self
            .events
            .send(if held { Event::Control } else { Event::Devices });
    }

    /// 頁面回報它正在看（分頁選中、頁面在前景）或沒在看這個會話；變了才通知。
    pub fn presence(&self, id: &str, active: bool) {
        let mut attendees = self.attendees.lock().unwrap();
        let Some(attendee) = attendees
            .connected
            .iter_mut()
            .find(|attendee| attendee.id == id)
        else {
            return;
        };
        if attendee.active == active {
            return;
        }
        attendee.active = active;
        drop(attendees);
        let _ = self.events.send(Event::Devices);
    }

    /// 給頁面的「设备」：連著的頁面，正在輸入的那一個標上 `controlling`。經中轉的頁面照原本那一台寫：`device` 是中轉
    /// 那台的憑據加上原裝置的識別（頁面照它算台數、認同一台的其他頁面），`name` 是原裝置的名稱，`via` 是中轉那台的名稱。
    pub fn devices_message(&self) -> serde_json::Value {
        let holder = self.controller.lock().unwrap().clone();
        let attendees = self.attendees.lock().unwrap();
        let items: Vec<serde_json::Value> = attendees
            .connected
            .iter()
            .map(|attendee| {
                let mut item = serde_json::to_value(attendee).unwrap_or_default();
                item["controlling"] = (holder.as_deref() == Some(attendee.id.as_str())).into();
                if let Some(relayed) = attendees.relayed.get(&attendee.id) {
                    item["device"] = format!("{}:{}", attendee.device, relayed.device).into();
                    if let Some(name) = &relayed.name {
                        item["name"] = name.clone().into();
                    }
                    item["via"] = relayed.via.clone().into();
                }
                item
            })
            .collect();
        serde_json::json!({ "type": "devices", "items": items })
    }

    /// 經 HTTP 寫進 CLI 或修改佇列的操作（待發送佇列的排入／修改／刪除／現在插入／重送、啟動時的信任畫面）
    /// 照會話串流的輸入權核對，跟終端 WebSocket 的輸入同一個規則：別台握著輸入權時，這台不能把字送進同一個 CLI
    /// （以前佇列與信任畫面不核對，兩台同時送時字會交錯）。
    /// - 帶著頁面識別碼的：只有握著輸入權的那一頁可以送；輸入權空著、也沒保留給離線的裝置時也可以。
    /// - 沒帶的（目前用戶端與腳本皆走此路）：分不出同一台的哪一頁，照裝置核對：握著輸入權或保留著輸入權的是同一個憑據
    ///   （經中轉的另比對原裝置識別）才可以送；空著、沒保留時可以送。
    /// 帶著識別碼的也一樣：保留給離線的正是這一台時可以送（它的串流還沒接回來）。
    pub fn verify_http_input(
        &self,
        auth: HttpInputAuth<'_>,
    ) -> std::result::Result<(), LeaderControlDenial> {
        // 先鎖輸入權再鎖清單，與 `attend`、`claim_control`、`remove_attendee` 順序一致。
        let controller = self.controller.lock().unwrap();
        let attendees = self.attendees.lock().unwrap();
        Self::verify_http_input_locked(&controller, &attendees, auth)
    }

    /// 在持著 `controller` 鎖的同一臨界區內完成輸入權核對與佇列寫入，避免核對後、入列前被另一台接管插入。
    /// 鎖順序為 `controller` → `attendees`（釋放後）→ 呼叫端 `work` 內的 `queue`，與 `enqueue_team_parts_routed` 一致。
    pub fn with_http_input<T>(
        &self,
        auth: HttpInputAuth<'_>,
        work: impl FnOnce() -> T,
    ) -> std::result::Result<T, LeaderControlDenial> {
        let controller = self.controller.lock().unwrap();
        let attendees = self.attendees.lock().unwrap();
        Self::verify_http_input_locked(&controller, &attendees, auth)?;
        drop(attendees);
        let result = work();
        drop(controller);
        Ok(result)
    }

    fn verify_http_input_locked(
        controller: &Option<String>,
        attendees: &Attendance,
        auth: HttpInputAuth<'_>,
    ) -> std::result::Result<(), LeaderControlDenial> {
        let identified = auth.page.and_then(crate::stream::page_key).is_some()
            || auth.owner_key.and_then(crate::stream::page_key).is_some();
        let relay_device = auth.relay_device.and_then(crate::stream::page_key);
        if identified {
            if let Some(holder_id) = controller.as_deref() {
                let holder_relay = attendees
                    .relayed
                    .get(holder_id)
                    .map(|relayed| relayed.device.as_str());
                if holder_relay != relay_device.as_deref() {
                    return Err(LeaderControlDenial::Occupied);
                }
            } else if attendees.last_owner.is_some()
                && attendees.reserved_relay.as_deref() != relay_device.as_deref()
            {
                return Err(LeaderControlDenial::Reserved);
            }
            let leader_auth = LeaderInputAuth {
                credential_id: auth.credential_id,
                page: auth.page,
                owner_key: auth.owner_key,
                freshly_woken: false,
            };
            return match Self::check_team_leader_input_locked(controller, attendees, leader_auth) {
                Err(LeaderControlDenial::Unclaimed) => Ok(()),
                other => other,
            };
        }
        match controller.as_deref() {
            Some(holder) => {
                let same_device = attendees
                    .connected
                    .iter()
                    .find(|attendee| attendee.id == holder)
                    .is_some_and(|attendee| {
                        attendee.device == auth.credential_id
                            && attendees
                                .relayed
                                .get(&attendee.id)
                                .map(|relayed| relayed.device.as_str())
                                == relay_device.as_deref()
                    });
                if same_device {
                    Ok(())
                } else {
                    Err(LeaderControlDenial::Occupied)
                }
            }
            // 保留給離線的那一台：同一個憑據（經中轉的另比對原裝置識別）照樣可以送，它的串流還沒接回來。
            None => match &attendees.last_owner {
                Some(owner)
                    if owner.credential() != auth.credential_id
                        || attendees.reserved_relay.as_deref() != relay_device.as_deref() =>
                {
                    Err(LeaderControlDenial::Reserved)
                }
                _ => Ok(()),
            },
        }
    }

    /// 你正在看這個會話（任何一台裝置）：記到現在。`unread` 時退回到這一輪做完之前，
    /// 也就是「标为未读」。
    pub fn mark_seen(&self, unread: bool) {
        let since = self.cli.lock().unwrap().map(|(_, since)| since);
        let mut seen = self.seen.lock().unwrap();
        *seen = if unread {
            since.map(|since| since.saturating_sub(1))
        } else {
            Some(now().max(since.unwrap_or(0)))
        };
        drop(seen);
        self.touch();
    }

    pub fn touch(&self) {
        self.revision.fetch_add(1, Ordering::Relaxed);
    }

    /// 記錄輸出時間，並採用 CLI 送出的訊號；響鈴在 3 秒內只算一次。
    pub fn observe(&self, at: u64, signals: &mut Vec<Signal>) -> Observed {
        let mut observed = Observed {
            attention: false,
            title: false,
        };
        self.output_at.store(at, Ordering::Relaxed);
        // 尺寸剛變（剛打開頁面、重新連線、別台開關終端畫面）時 CLI 照新尺寸整個重畫：不算「最後
        // 輸出」，會話列與標題不會寫「输出中」，看起來像在工作。
        let redraw = at.saturating_sub(self.resized_at.load(Ordering::Relaxed)) < REDRAW_MS;
        let mut activity = self.activity.lock().unwrap();
        if !redraw {
            activity.last_output_at = Some(at);
        }
        // 接回 CLI 後的第一框可能先響鈴、再回報完成；整框先確認是否有明確狀態，避免把完成鈴聲當成待回應。
        let reports_state = self.program.lock().unwrap().is_some()
            || signals
                .iter()
                .any(|signal| matches!(signal, Signal::Program { .. }));
        // 狀態序列也可能被切到下一框：收到明確狀態後，先前暫存的終端提醒就失效，必須通知頁面更新。
        if reports_state && activity.attention.take().is_some() {
            observed.attention = true;
        }
        for signal in signals.drain(..) {
            match signal {
                Signal::Title(title) => {
                    let title = (!title.is_empty()).then_some(title);
                    let mut info = self.info.lock().unwrap();
                    if info.terminal_title != title {
                        info.terminal_title = title;
                        observed.title = true;
                    }
                }
                // 會回報自己狀態的 CLI（Codex）：終端沒有焦點時，一輪做完、停下來等你之前都會響一聲。等你要照
                // 它回報的 blocked 判斷（紀錄外掛的 `state`），響鈴與通知不當成提醒，不然一輪做完也像在等你。
                Signal::Bell | Signal::Notify { .. } if reports_state => {}
                Signal::Program { state, kind } => {
                    *self.program.lock().unwrap() = Some((state, kind));
                }
                Signal::Bell => {
                    let recent = activity
                        .attention
                        .as_ref()
                        .is_some_and(|current| at.saturating_sub(current.at) < 3000);
                    if !recent {
                        activity.attention = Some(Attention {
                            at,
                            kind: "bell",
                            title: None,
                            message: None,
                        });
                        observed.attention = true;
                    }
                }
                // 記下來：後端重啟、接回保管程序拿著的 CLI 時看不到它啟動時開的那一下（見 `restored_paste`）。
                Signal::Paste(on) => {
                    if self.bracketed.swap(on, Ordering::Relaxed) != on {
                        let _ = self
                            .journal
                            .lock()
                            .unwrap()
                            .write_aux(PASTE_FILE, if on { b"1" } else { b"0" });
                    }
                }
                Signal::Notify { title, body } => {
                    activity.attention = Some(Attention {
                        at,
                        kind: "notify",
                        title,
                        message: (!body.is_empty()).then_some(body),
                    });
                    observed.attention = true;
                }
            }
        }
        drop(activity);
        // 只是又有輸出：不必送整份會話，事件連線只送最後輸出的時間（重畫不送）。
        if observed.title || observed.attention {
            self.touch();
        } else if !redraw {
            self.pulse.fetch_add(1, Ordering::Relaxed);
        }
        observed
    }

    /// 使用者已看到這個會話，清除待處理的提醒。
    pub fn clear_attention(&self) -> bool {
        let cleared = self.activity.lock().unwrap().attention.take().is_some();
        if cleared {
            self.touch();
        }
        cleared
    }

    /// 頁面直接送來的按鍵（終端裡打字、方向鍵、回車）：輸入權在這個頁面才寫。有一則訊息正在送時
    /// 等它送完再寫，不會插在粘貼與回車之間。會阻塞（最多等一則訊息送完）。
    pub fn input(&self, attachment: &str, data: &[u8]) -> Result<()> {
        self.input_with_ticket(attachment, data, self.handover_ticket())
    }

    pub(crate) fn input_with_ticket(
        &self,
        attachment: &str,
        data: &[u8],
        ticket: u64,
    ) -> Result<()> {
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)?;
        // 拿到入口之後才看輸入權（等入口時被別台接管了就不寫），看完到寫完不讓別台接管。
        let controller = self.controller.lock().unwrap();
        if controller.as_deref() != Some(attachment) {
            bail!("not_controller");
        }
        self.write(data)?;
        self.terminal_input_at.store(now(), Ordering::Relaxed);
        if let Some(typing) = leaves_text(data) {
            self.set_typing(typing);
        }
        Ok(())
    }

    /// 頁面送來的一則訊息（對話頁的輸入卡、選單命令）：輸入權在這個頁面才送，跟排隊、插入當前回合
    /// 走同一個入口。`enter` 為假時只貼進輸入框。CLI 沒開括號粘貼時多行的訊息送不進去，不送。
    pub fn submit_from(&self, attachment: &str, text: &str, enter: bool) -> Result<()> {
        self.submit_from_ticket(attachment, text, enter, self.handover_ticket())
    }

    pub(crate) fn submit_from_ticket(
        &self,
        attachment: &str,
        text: &str,
        enter: bool,
        ticket: u64,
    ) -> Result<()> {
        self.submit_from_ticket_observed(attachment, text, enter, ticket, || Ok(()))
            .map_err(|failure| anyhow::anyhow!(failure.message()))
    }

    pub(crate) fn submit_from_ticket_observed(
        &self,
        attachment: &str,
        text: &str,
        enter: bool,
        ticket: u64,
        before_write: impl FnOnce() -> std::result::Result<(), SendFailure>,
    ) -> std::result::Result<(), SendFailure> {
        if self.controller.lock().unwrap().as_deref() != Some(attachment) {
            return Err(SendFailure {
                reason: "not_controller".into(),
                partial: false,
            });
        }
        if !self.bracketed.load(Ordering::Relaxed) && text.contains(['\r', '\n']) {
            return Err(SendFailure {
                reason: "multiline_unsupported".into(),
                partial: false,
            });
        }
        self.send_message(text, enter, Some(attachment), ticket, || true, before_write)
            .map(|_| ())
    }

    /// 後端替你把一則訊息貼進 CLI 再按 Enter（排隊的訊息輪到了，或你要它插入當前回合）。會阻塞。
    pub fn submit(&self, text: &str) -> std::result::Result<(), SendFailure> {
        self.submit_if(text, || true).map(|_| ())
    }

    /// 轉向可能要等另一則訊息貼完；取得輸入權後才確認 CLI 沒有等使用者回應。
    pub(crate) fn submit_if(
        &self,
        text: &str,
        ready: impl FnOnce() -> bool,
    ) -> std::result::Result<bool, SendFailure> {
        self.submit_observed(text, ready, || Ok(()))
    }

    pub(crate) fn submit_observed(
        &self,
        text: &str,
        ready: impl FnOnce() -> bool,
        before_write: impl FnOnce() -> std::result::Result<(), SendFailure>,
    ) -> std::result::Result<bool, SendFailure> {
        self.send_message(
            text,
            true,
            None,
            self.handover_ticket(),
            ready,
            before_write,
        )
    }

    /// 後端替你按一次中斷鍵（`key` 由 `Manager::interrupt_turn` 照 CLI 外掛決定）。拿著輸入的入口，不插進
    /// 正在貼上的一則訊息中間。
    fn press_interrupt(&self, key: defs::Interrupt) -> Result<()> {
        let ticket = self.handover_ticket();
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)?;
        self.write(interrupt_bytes(key))?;
        self.touch();
        Ok(())
    }

    /// 一則訊息：粘貼與回車分兩次寫，等 CLI 把粘貼畫出來、安靜下來再按（至少 120 毫秒、最多 1.5 秒）。
    /// 太快的回車可能在 CLI 還在處理粘貼時被吃掉，訊息就留在輸入框裡。整段拿著輸入的入口。
    /// `from` 是頁面送來的（哪一個連線）：拿到入口之後再看一次輸入權，等入口時被別台接管了就不送；
    /// 已經貼上的會把回車按完（一則訊息不留一半）。後端自己送的（排隊、插入當前回合）是 None。
    fn send_message(
        &self,
        text: &str,
        enter: bool,
        from: Option<&str>,
        ticket: u64,
        ready: impl FnOnce() -> bool,
        before_write: impl FnOnce() -> std::result::Result<(), SendFailure>,
    ) -> std::result::Result<bool, SendFailure> {
        /// 送完（或出錯）就少算一則。
        struct Sending<'a>(&'a AtomicUsize);
        impl Drop for Sending<'_> {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::Relaxed);
            }
        }
        self.sending.fetch_add(1, Ordering::Relaxed);
        let _sending = Sending(&self.sending);
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)
            .map_err(|error| SendFailure {
                reason: error.to_string(),
                partial: false,
            })?;
        self.wait_started();
        if !ready() {
            return Ok(false);
        }
        if self.startup_prompt().is_some() {
            return Err(SendFailure {
                reason: STARTUP_PROMPT.into(),
                partial: false,
            });
        }
        if let Some(from) = from {
            if self.controller.lock().unwrap().as_deref() != Some(from) {
                return Err(SendFailure {
                    reason: "not_controller".into(),
                    partial: false,
                });
            }
        }
        before_write()?;
        let start = now();
        // 粘貼之後有沒有新的輸出看輸出的序號：回顯常在同一毫秒內就到，比時間可靠。
        let before = self.journal.lock().unwrap().latest();
        {
            let controller = from.map(|_| self.controller.lock().unwrap());
            if let (Some(from), Some(controller)) = (from, &controller) {
                if controller.as_deref() != Some(from) {
                    return Err(SendFailure {
                        reason: "not_controller".into(),
                        partial: false,
                    });
                }
            }
            self.write_part(
                crate::queue::paste(text, self.bracketed.load(Ordering::Relaxed)).as_bytes(),
                false,
            )?;
        }
        if !enter {
            // 只貼上：字留在 CLI 的輸入框裡。
            self.set_typing(true);
            return Ok(true);
        }
        loop {
            std::thread::sleep(std::time::Duration::from_millis(30));
            let at = now();
            let echoed = self.journal.lock().unwrap().latest() > before;
            let last = self.output_at.load(Ordering::Relaxed);
            let waited = at.saturating_sub(start);
            if waited >= 1_500 || (waited >= 120 && echoed && at.saturating_sub(last) >= 150) {
                break;
            }
        }
        // 貼上了、回車沒按成：訊息留在 CLI 的輸入框裡，算寫進了一部分。
        self.write_part(b"\r", true)?;
        // 輸入卡、排隊與插入當前回合送進去的一則，跟終端裡按的回車一樣算「有人交給它新的事」（`entered`）：
        // 團隊看守靠它分辨 CLI 轉忙是排著的下一則開了新的一輪（`teams.rs` 的 `settled_cli`）。
        self.entered.store(now(), Ordering::Relaxed);
        self.set_typing(false);
        Ok(true)
    }

    /// 還停在啟動時的選擇畫面（見 startup.rs）：Claude Code 還沒有程序登記、Codex 第一輪還沒開始時，
    /// 最近的輸出是選擇畫面。
    pub fn startup_prompt(&self) -> Option<crate::startup::Prompt> {
        if self.started == 0 || self.registered.load(Ordering::Relaxed) {
            return None;
        }
        let cli = Kind::of(&self.info.lock().unwrap().agent).cli()?;
        // 尺寸記的是（欄，列）。
        let (cols, rows) = *self.size.lock().unwrap();
        let prompt = cli.startup_prompt(&self.recent_output(), rows.into(), cols.into());
        if prompt.is_some() {
            self.saw_startup_prompt.store(true, Ordering::Relaxed);
        }
        prompt
    }

    /// 在啟動時的選擇畫面上替你選「信任」那一項（信任這個資料夾、Codex 的「Trust all and continue」；
    /// 游標在哪裡照 harness/ 的 `Cli::startup_cursor`）：游標不在那一項就按方向鍵，等它重畫、確認游標停在
    /// 那一項才按回車；確認不了就不按，留給你在終端裡選。拿著輸入的入口，不跟別的輸入交錯。
    pub fn accept_startup(&self, prompt: crate::startup::Prompt) -> Result<()> {
        self.saw_startup_prompt.store(true, Ordering::Relaxed);
        let ticket = self.handover_ticket();
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)?;
        let Some(cli) = Kind::of(&self.info.lock().unwrap().agent).cli() else {
            bail!("该会话不支持此操作");
        };
        if self.startup_prompt() != Some(prompt) {
            bail!(match prompt {
                crate::startup::Prompt::Hooks => format!("{} 当前未询问是否信任 hook", cli.name()),
                _ => format!("{} 当前未询问是否信任该文件夹", cli.name()),
            });
        }
        let cursor = || {
            // 尺寸記的是（欄，列）。
            let (cols, rows) = *self.size.lock().unwrap();
            cli.startup_cursor(prompt, &self.recent_output(), rows.into(), cols.into())
        };
        let mut at = cursor();
        for _ in 0..4 {
            if at == Some(std::cmp::Ordering::Equal) {
                break;
            }
            self.write(if at == Some(std::cmp::Ordering::Greater) {
                b"\x1b[A"
            } else {
                b"\x1b[B"
            })?;
            // 等游標換了位置（畫面可能分幾次重畫）；沒反應就不再按。
            let start = now();
            let mut moved = cursor();
            while moved == at && now().saturating_sub(start) < 1_500 {
                std::thread::sleep(std::time::Duration::from_millis(30));
                moved = cursor();
            }
            if moved == at {
                break;
            }
            // 等這一幀畫完。
            std::thread::sleep(std::time::Duration::from_millis(60));
            at = cursor();
        }
        if at != Some(std::cmp::Ordering::Equal) {
            bail!("未能确认光标停在信任的选项上，请在终端中选择");
        }
        self.write(b"\r")
    }

    /// 最近的輸出（啟動畫面只有幾 KB）。
    fn recent_output(&self) -> Vec<u8> {
        let batch = self.journal.lock().unwrap().tail(16 * 1024, 400);
        batch
            .frames
            .into_iter()
            .flat_map(|frame| frame.data)
            .collect()
    }

    /// 目前會話是否有尚未收場的終端畫面審批（含短暫去抖期）。
    pub fn has_open_screen_approval(&self) -> bool {
        self.approvals
            .lock()
            .unwrap()
            .iter()
            .any(|pending| pending.is_screen())
    }

    /// 讀取當下終端畫面解析結果與對應的輸出序號。
    /// 輸出序號、尺寸紀錄與目前視窗大小皆未改變時直接命中快取，避免重複重放畫面；
    /// 未命中時依 `Batch.sizes` 按序號套用每次改大小後交給外掛解析。
    pub fn screen_prompt_snapshot(&self) -> (Option<crate::approvals::ScreenPrompt>, u64) {
        let (prompt, _, latest) = self.screen_snapshot(true);
        (prompt, latest)
    }

    /// 同一次重放的畫面審批解析與等待區域原文（退路卡片），連同對應的輸出序號；兩者共用同一份快取。
    /// `allow_rebuild` 僅對阻塞呼叫者開啟，避免在 async 工作執行緒上執行完整記憶體回放重建。
    fn screen_snapshot(
        &self,
        allow_rebuild: bool,
    ) -> (
        Option<crate::approvals::ScreenPrompt>,
        Option<crate::approvals::ScreenWait>,
        u64,
    ) {
        let Some(cli) = Kind::of(&self.info.lock().unwrap().agent).cli() else {
            return (None, None, 0);
        };
        if !cli.uses_screen_approvals() {
            return (None, None, 0);
        }
        let mut cache = self.screen_cache.lock().unwrap();
        let (prompt, wait, latest, notify_screen) =
            self.screen_snapshot_locked(cli, &mut cache, allow_rebuild);
        drop(cache);
        if notify_screen
            && self.cli.lock().unwrap().map(|(state, _)| state) == Some(CliState::Waiting)
        {
            let _ = self.events.send(Event::Screen);
            self.touch();
        }
        (prompt, wait, latest)
    }

    /// 非阻塞讀取等待區域：async 路徑（`snapshot`、`screen_message`、`screen_wait_shown`）不觸發完整重建，
    /// 若 `screen_cache` 正被阻塞執行緒用於重建，透過 `try_lock` 直接沿用上一次完成的快取副本。
    fn screen_wait_cached(&self) -> Option<crate::approvals::ScreenWait> {
        let cli = Kind::of(&self.info.lock().unwrap().agent).cli()?;
        if !cli.uses_screen_approvals() {
            return None;
        }
        match self.screen_cache.try_lock() {
            Ok(mut cache) => self.screen_snapshot_locked(cli, &mut cache, false).1,
            Err(std::sync::TryLockError::WouldBlock) => {
                self.last_screen_wait.lock().unwrap().clone()
            }
            Err(std::sync::TryLockError::Poisoned(err)) => {
                let mut cache = err.into_inner();
                self.screen_snapshot_locked(cli, &mut cache, false).1
            }
        }
    }

    fn screen_snapshot_locked(
        &self,
        cli: &'static dyn crate::harness::cli::Cli,
        cache: &mut ScreenPromptCache,
        allow_rebuild: bool,
    ) -> (
        Option<crate::approvals::ScreenPrompt>,
        Option<crate::approvals::ScreenWait>,
        u64,
        bool,
    ) {
        const INCREMENTAL_LIMIT: usize = 64 * 1024;
        let (cols, rows) = *self.size.lock().unwrap();
        let inputs = self.inputs.load(Ordering::Acquire);
        let journal = self.journal.lock().unwrap();
        let latest = journal.latest();
        let stamp = journal.size_stamp();
        let key = (latest, stamp.0, stamp.1, cols, rows, inputs);
        let quiet = now().saturating_sub(self.output_at.load(Ordering::Relaxed)) >= 1000;
        let cached = cache.key == Some(key);
        if cached && !(allow_rebuild && quiet && cache.retry_when_quiet) {
            return (cache.prompt.clone(), cache.wait.clone(), latest, false);
        }
        let parse_screen = |screen: &crate::startup::Screen| {
            let lines = screen.lines();
            let keys = cli.screen_raw_keys();
            let wait = (!keys.is_empty())
                .then(|| cli.screen_wait_region(&lines, screen.cols()))
                .flatten()
                .map(|region| crate::approvals::ScreenWait::new(region, screen.cols(), keys));
            (cli.screen_prompt_from_lines(&lines, screen.cols()), wait)
        };
        let prev_wait_fp = cache.wait_fp.clone();
        let mut rebuilt_now = false;

        // 尚未停筆時保存快速結果；已有完整重建畫面時對小量連續新輸出直接增量餵入，不退回 64 KiB 檔尾。
        let (mut prompt, mut wait) = if cached {
            drop(journal);
            (cache.prompt.clone(), cache.wait.clone())
        } else {
            enum Fetch {
                ReuseRebuilt,
                Incremental(crate::replay::Batch),
                Tail(crate::replay::Batch),
            }
            let fetch = if let Some(rebuilt) = cache.rebuilt.as_ref() {
                if rebuilt.stamp == stamp
                    && rebuilt.cols == cols
                    && rebuilt.rows == rows
                    && latest >= rebuilt.seq
                {
                    if latest == rebuilt.seq {
                        Fetch::ReuseRebuilt
                    } else {
                        let delta = journal.after(rebuilt.seq);
                        let delta_bytes: usize = delta.frames.iter().map(|f| f.data.len()).sum();
                        if !delta.gap && delta_bytes <= INCREMENTAL_LIMIT {
                            Fetch::Incremental(delta)
                        } else {
                            cache.rebuilt = None;
                            Fetch::Tail(journal.tail(64 * 1024, 800))
                        }
                    }
                } else {
                    cache.rebuilt = None;
                    Fetch::Tail(journal.tail(64 * 1024, 800))
                }
            } else {
                Fetch::Tail(journal.tail(64 * 1024, 800))
            };
            drop(journal);
            match fetch {
                Fetch::ReuseRebuilt => {
                    cache.retry_when_quiet = false;
                    parse_screen(&cache.rebuilt.as_ref().unwrap().screen)
                }
                Fetch::Incremental(delta) => {
                    let rebuilt = cache.rebuilt.as_mut().unwrap();
                    for frame in &delta.frames {
                        rebuilt.screen.feed(&frame.data);
                    }
                    rebuilt.seq = delta.latest;
                    cache.retry_when_quiet = false;
                    parse_screen(&rebuilt.screen)
                }
                Fetch::Tail(tail) => {
                    let (prompt, wait) = if tail.frames.is_empty() {
                        (None, None)
                    } else {
                        let screen =
                            crate::startup::Screen::replay_batch(&tail, rows.into(), cols.into());
                        parse_screen(&screen)
                    };
                    cache.retry_when_quiet = tail.first > 1
                        && prompt.is_none()
                        && wait.as_ref().is_none_or(|w| w.text && w.choices.is_none());
                    (prompt, wait)
                }
            }
        };

        if allow_rebuild && quiet && cache.retry_when_quiet {
            // 只用仍在記憶體的回放（上限 8 MiB），避免讀取已結束會話的磁碟分段。新輸出留給下一個快取鍵。
            let full = {
                let journal = self.journal.lock().unwrap();
                (journal.latest() == latest
                    && journal.size_stamp() == stamp
                    && journal.memory_bytes() > 0)
                    .then(|| journal.after(0))
            };
            if let Some(full) = full {
                if !full.frames.is_empty() {
                    let screen =
                        crate::startup::Screen::replay_batch(&full, rows.into(), cols.into());
                    (prompt, wait) = parse_screen(&screen);
                    cache.rebuilt = Some(RebuiltScreen {
                        screen,
                        seq: full.latest,
                        stamp,
                        cols,
                        rows,
                    });
                } else {
                    (prompt, wait) = (None, None);
                    cache.rebuilt = None;
                }
                rebuilt_now = true;
                #[cfg(test)]
                {
                    cache.full_replays += 1;
                }
            }
            cache.retry_when_quiet = false;
        }

        // 換代：指紋變了，或上次解析之後終端收到過輸入。逐字相同的面板再次出現時，中間一定有輸入（回答了上一個）或
        // 看得到的變化，代數就不同，舊畫面的按鍵送不出去。
        let wait = wait.map(|mut wait| {
            if cache.wait_fp.as_deref() != Some(wait.fingerprint.as_str())
                || cache.wait_inputs != inputs
            {
                cache.wait_generation += 1;
            }
            cache.wait_fp = Some(wait.fingerprint.clone());
            cache.wait_inputs = inputs;
            wait.generation = cache.wait_generation;
            wait
        });
        if wait.is_none() {
            cache.wait_fp = None;
        }
        let notify_screen = rebuilt_now && cache.wait_fp != prev_wait_fp;
        cache.key = Some(key);
        cache.prompt = prompt.clone();
        cache.wait = wait.clone();
        *self.last_screen_wait.lock().unwrap() = wait.clone();
        (prompt, wait, latest, notify_screen)
    }

    /// 透過外掛介面從當下終端畫面判讀是否正處於斷線重連中；輸出序號與尺寸未變時命中快取，避免重複重放。
    pub fn screen_reconnecting(&self) -> Option<crate::harness::CliReconnecting> {
        let cli = Kind::of(&self.info.lock().unwrap().agent).cli()?;
        if !cli.detects_screen_reconnecting() {
            return None;
        }
        let (cols, rows) = *self.size.lock().unwrap();
        let (latest, size_stamp) = {
            let journal = self.journal.lock().unwrap();
            (journal.latest(), journal.size_stamp())
        };
        let key = (latest, size_stamp.0, size_stamp.1, cols, rows);
        if let Some(cached) = {
            let cache = self.screen_cache.lock().unwrap();
            (cache.reconnecting_key == Some(key)).then_some(cache.reconnecting)
        } {
            return cached;
        }
        let (batch, actual_stamp) = {
            let journal = self.journal.lock().unwrap();
            (journal.tail(64 * 1024, 800), journal.size_stamp())
        };
        let reconnecting = if batch.frames.is_empty() {
            None
        } else {
            let screen = crate::startup::Screen::replay_batch(&batch, rows.into(), cols.into());
            cli.screen_reconnecting_from_lines(&screen.lines())
        };
        let actual_key = (batch.latest, actual_stamp.0, actual_stamp.1, cols, rows);
        let mut cache = self.screen_cache.lock().unwrap();
        cache.reconnecting_key = Some(actual_key);
        cache.reconnecting = reconnecting;
        reconnecting
    }

    /// CLI 在等你、沒有結構化卡片、等待區域又讀不出選項（也不是主輸入框與啟動信任畫面）時記一筆日誌（每一段等你只記一筆）：
    /// 只記結構與最下面幾列（`approvals::unreadable_screen_note`），不記全文。不走畫面審批的 CLI 沒有等待區域，不會記。
    pub fn note_unreadable_screen(&self) {
        if self.cli.lock().unwrap().map(|(state, _)| state) != Some(CliState::Waiting) {
            return;
        }
        // 啟動時的「信任此資料夾」畫面由啟動選擇另外建卡，不屬於讀不出的審批面板。
        let trust_detail =
            self.cli_extra.lock().unwrap().detail.prompt == Some(crate::startup::Prompt::Trust);
        if trust_detail || self.startup_prompt() == Some(crate::startup::Prompt::Trust) {
            return;
        }
        let (prompt, wait, _) = self.screen_snapshot(true);
        // 畫面最下面是 CLI 的主輸入框（`text` 是 false）：答完之後、等你的狀態還沒更新的那一下，不是讀不出的面板。
        let Some(wait) =
            wait.filter(|wait| prompt.is_none() && wait.choices.is_none() && wait.text)
        else {
            return;
        };
        {
            let mut cache = self.screen_cache.lock().unwrap();
            if cache.unreadable_noted {
                return;
            }
            cache.unreadable_noted = true;
        }
        let (id, agent) = {
            let info = self.info.lock().unwrap();
            (info.id.clone(), info.agent.clone())
        };
        crate::log_warn!(
            "未能识别终端等待画面的选项（会话 {id}，{agent}）：{}",
            crate::approvals::unreadable_screen_note(&wait)
        );
    }

    /// 現在的等待區域原文（快取命中時不重放；有新輸出、改了大小或收到輸入時重新解析一次）。
    pub fn screen_wait(&self) -> Option<crate::approvals::ScreenWait> {
        self.screen_snapshot(true).1
    }

    /// 會話串流的 `screen` 訊息：CLI 等你時是等待區域的全文（原文、指紋、代數、按鍵、要不要文字欄），不等你時是 null。
    /// 屬於 async 讀取路徑，不觸發完整記憶體重建，快取鎖被佔用時沿用上一次結果。
    pub fn screen_message(&self) -> Value {
        let waiting = self.cli.lock().unwrap().map(|(state, _)| state) == Some(CliState::Waiting);
        let screen = waiting.then(|| self.screen_wait_cached()).flatten();
        serde_json::json!({ "type": "screen", "screen": screen })
    }

    /// 給頁面看的等待區域（指紋、代數）：只在 CLI 等你時才有。畫面同步的執行緒照它決定要不要推送——CLI 工作中的
    /// 旋轉圖示讓畫面一直變，不能每次都推送整份會話清單。
    pub fn screen_wait_shown(&self) -> Option<(String, u64)> {
        if self.cli.lock().unwrap().map(|(state, _)| state) != Some(CliState::Waiting) {
            return None;
        }
        self.screen_wait_cached()
            .map(|wait| (wait.fingerprint, wait.generation))
    }

    /// 退路卡片（`cli.screen`）上按的一個鍵或一段文字：持輸入鎖與輸入權，照當下畫面重新計算等待區域，指紋與代數都與卡片上的
    /// 那一份相同才寫進終端，一次只送這一個輸入，不替你按其他任何鍵。
    /// - CLI 不在等你、會話已結束、正在替卡片代按時不送。
    /// - 上一個輸入送出後終端還沒有任何輸出（還沒照它重畫）時，同一份畫面不接受第二個輸入，免得連按兩下把第二下
    ///   送進下一個畫面；[`SCREEN_INPUT_SETTLE_MS`] 後放行（按了沒反應的鍵）。
    /// - 寫入後記成終端輸入的時間：卡片的代按照既有的冷卻期等這一下結束，不跟它搶游標。
    /// - 送出之後與回「畫面已變」時都送 `Event::Screen`：寫入一定換代，但終端沒有輸出（按了 agy 不理會的鍵）時畫面同步的
    ///   執行緒不會跑，串流收不到新的一代，卡片會一直帶舊的代數被拒。
    pub fn send_screen_input<F>(
        &self,
        expected_fp: &str,
        expected_generation: u64,
        input: crate::approvals::ScreenInput<'_>,
        verify_auth: F,
    ) -> std::result::Result<(), crate::approvals::AnswerError>
    where
        F: FnOnce() -> std::result::Result<(), crate::approvals::AnswerError>,
    {
        use crate::approvals::AnswerError;
        let cli = Kind::of(&self.info.lock().unwrap().agent)
            .cli()
            .ok_or_else(|| AnswerError::Invalid("当前会话不支持在卡片上操作终端".into()))?;
        let keys = cli.screen_raw_keys();
        if !cli.uses_screen_approvals() || keys.is_empty() {
            return Err(AnswerError::Invalid(
                "当前会话不支持在卡片上操作终端".into(),
            ));
        }
        let bytes = input.bytes(keys)?;

        let ticket = self.handover_ticket();
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)
            .map_err(|err| AnswerError::Invalid(err.to_string()))?;
        verify_auth()?;

        if self.info.lock().unwrap().status != "running" {
            return Err(AnswerError::Gone);
        }
        if self.cli.lock().unwrap().map(|(state, _)| state) != Some(CliState::Waiting) {
            return Err(AnswerError::Gone);
        }
        if self
            .approvals
            .lock()
            .unwrap()
            .iter()
            .any(|pending| pending.is_answering())
        {
            return Err(AnswerError::InProgress);
        }
        // 把這一份等待區域（新的代數）推給連著這個會話的頁面（見 `screen_message`）。
        let refresh = || {
            let _ = self.events.send(Event::Screen);
        };
        let latest = self.journal.lock().unwrap().latest();
        {
            let state = self.screen_approval.lock().unwrap();
            if state.input_seq == Some(latest)
                && now().saturating_sub(state.input_at) < SCREEN_INPUT_SETTLE_MS
            {
                refresh();
                return Err(AnswerError::Stale(
                    "终端尚未响应上一次按键，未发送，请稍后重试".into(),
                ));
            }
        }
        let (_, wait, seq) = self.screen_snapshot(true);
        let current = wait.filter(|wait| {
            wait.fingerprint == expected_fp && wait.generation == expected_generation
        });
        // 重放之後又有新的輸出：畫面可能已經變了，不照舊的那一份送。
        let Some(current) = current.filter(|_| self.journal.lock().unwrap().latest() == seq) else {
            refresh();
            return Err(AnswerError::Stale(
                if matches!(input, crate::approvals::ScreenInput::Choice { .. }) {
                    SCREEN_CHOICE_CHANGED
                } else {
                    "终端画面已变化，未发送按键，请查看最新画面后重试"
                }
                .into(),
            ));
        };
        if let crate::approvals::ScreenInput::Choice { index, .. } = input {
            return self.send_screen_choice(
                cli.screen_key_bindings(),
                current,
                index,
                &bytes,
                refresh,
            );
        }
        // 主輸入框（卡片不給文字欄）：在那裡打字等於寫訊息，交給輸入卡。
        if matches!(input, crate::approvals::ScreenInput::Text(_)) && !current.text {
            return Err(AnswerError::Invalid(
                "当前画面不接受文字输入，请使用输入框发送消息".into(),
            ));
        }
        self.write(&bytes)
            .map_err(|err| AnswerError::Invalid(format!("无法向终端发送按键：{err}")))?;
        let at = now();
        {
            let mut state = self.screen_approval.lock().unwrap();
            state.input_seq = Some(seq);
            state.input_at = at;
        }
        self.terminal_input_at.store(at, Ordering::Relaxed);
        refresh();
        Ok(())
    }

    /// 卡片上的一個選項（`ScreenInput::Choice`，呼叫端已持輸入鎖並核對過指紋與代數）：照核對過的那一份選項，逐鍵移動
    /// 游標。每一鍵都等終端照它重畫，重新解析的選項與原本相同、游標換了才按下一鍵；游標停在目標選項上才輸入文字、
    /// 按最後一個鍵。中途畫面變了就停下，不再送任何鍵：已送出的只有方向鍵，只移動游標、不會選擇。
    fn send_screen_choice(
        &self,
        bindings: Option<crate::approvals::ScreenKeyBindings>,
        current: crate::approvals::ScreenWait,
        index: usize,
        text: &[u8],
        refresh: impl Fn(),
    ) -> std::result::Result<(), crate::approvals::AnswerError> {
        use crate::approvals::{AnswerError, ScreenChoices};
        /// 每一鍵等終端重畫的上限（毫秒）。
        const REDRAW_MS: u64 = 1_200;
        let choices = current
            .choices
            .ok_or_else(|| AnswerError::Invalid("当前画面未能识别选项，请在终端中处理".into()))?;
        let option = choices
            .options
            .get(index)
            .cloned()
            .ok_or_else(|| AnswerError::Invalid("选项不存在，请重新选择".into()))?;
        if option.text && text.is_empty() {
            return Err(AnswerError::Invalid("请输入内容".into()));
        }
        if !option.text && !text.is_empty() {
            return Err(AnswerError::Invalid("该选项不接受文字".into()));
        }
        // 說明輸入列已有文字（在終端中打過）：送出的會與它拼在一起，不送。
        if option.text
            && choices
                .typed
                .as_deref()
                .is_some_and(|typed| !typed.is_empty())
        {
            return Err(AnswerError::Invalid(
                "终端的说明栏中已有文字，请在终端中处理".into(),
            ));
        }
        let mut sent = false;
        let send = |bytes: &[u8], sent: bool| {
            self.write(bytes).map_err(|err| {
                if sent {
                    AnswerError::Uncertain(format!(
                        "已发送部分按键，之后发送失败（{err}），请在终端中确认"
                    ))
                } else {
                    AnswerError::Invalid(format!("无法向终端发送按键：{err}"))
                }
            })
        };
        // 送過鍵之後停下：記成終端輸入（卡片代按照冷卻期等），並把最新的一份推給頁面，卡片照它重新顯示。
        let stop = |error: AnswerError| {
            let at = now();
            {
                let mut state = self.screen_approval.lock().unwrap();
                state.input_seq = Some(self.journal.lock().unwrap().latest());
                state.input_at = at;
            }
            self.terminal_input_at.store(at, Ordering::Relaxed);
            refresh();
            error
        };
        let changed = || AnswerError::Stale(SCREEN_CHOICE_CHANGED.into());
        // 等終端重畫出同一個請求、而且符合 `ready` 的選項（重畫到一半讀不出時繼續等）；換成別的請求（問句、內容或選項
        // 文字不同）就停下。逾時回 None。
        let await_same = |scrolled: bool,
                          ready: &dyn Fn(&ScreenChoices) -> bool|
         -> std::result::Result<Option<ScreenChoices>, AnswerError> {
            let start = now();
            while now().saturating_sub(start) < REDRAW_MS {
                std::thread::sleep(std::time::Duration::from_millis(25));
                match self.screen_snapshot(true).1.and_then(|wait| wait.choices) {
                    Some(next)
                        if (if scrolled {
                            choices.same_request_scrolled(&next)
                        } else {
                            next.same_request(&choices)
                        }) =>
                    {
                        if ready(&next) {
                            return Ok(Some(next));
                        }
                    }
                    Some(_) => return Err(changed()),
                    None => {}
                }
            }
            Ok(None)
        };
        if let Some(target) = option.target {
            let (Some(bindings), Some(mut cursor)) = (bindings, choices.cursor) else {
                return Err(AnswerError::Invalid(
                    "当前画面不支持移动选项，请在终端中处理".into(),
                ));
            };
            for _ in 0..choices.options.len() + 2 {
                if cursor == target {
                    break;
                }
                let key = if target > cursor {
                    bindings.next_option
                } else {
                    bindings.prev_option
                };
                send(key, sent).map_err(|error| if sent { stop(error) } else { error })?;
                sent = true;
                let from = cursor;
                let moved = await_same(false, &|next| {
                    next.cursor.is_some() && next.cursor != Some(from)
                })
                .map_err(stop)?
                .and_then(|next| next.cursor);
                cursor = moved.ok_or_else(|| stop(changed()))?;
            }
            if cursor != target {
                return Err(stop(changed()));
            }
            // 按最後一個鍵之前再核對一次：還是同一個請求、游標停在目標選項上。
            if sent {
                let settled =
                    await_same(false, &|next| next.cursor == Some(target)).map_err(stop)?;
                if settled.is_none() {
                    return Err(stop(changed()));
                }
            }
        }
        if option.text {
            send(text, sent).map_err(|error| if sent { stop(error) } else { error })?;
            sent = true;
            // 回顯：還是同一個請求的說明輸入列，而且輸入列上的文字就是送出的那段（折行與空白不計），才按 Enter。窄畫面上
            // 長的說明折行時畫面往上捲，內容最上面幾列捲出畫面也算同一個請求（問句與選項不變）。面板已收掉時文字會落在主
            // 輸入框，按 Enter 會變成一則新訊息，所以不送。
            let wanted: String = String::from_utf8_lossy(text)
                .chars()
                .filter(|ch| !ch.is_whitespace())
                .collect();
            let echoed = await_same(true, &|next| {
                next.typed.as_deref().is_some_and(|typed| {
                    typed
                        .chars()
                        .filter(|ch| !ch.is_whitespace())
                        .collect::<String>()
                        == wanted
                })
            })
            .map_err(|_| {
                stop(AnswerError::Uncertain(
                    "已输入说明，但画面上已不是同一个请求的说明栏，未按 Enter，请在终端中确认"
                        .into(),
                ))
            })?;
            if echoed.is_none() {
                return Err(stop(AnswerError::Uncertain(
                    "已输入说明，但未能确认说明栏中的文字，未按 Enter，请在终端中确认后提交".into(),
                )));
            }
        }
        let latest = self.journal.lock().unwrap().latest();
        send(option.key, sent)?;
        let at = now();
        {
            let mut state = self.screen_approval.lock().unwrap();
            state.input_seq = Some(latest);
            state.input_at = at;
        }
        self.terminal_input_at.store(at, Ordering::Relaxed);
        refresh();
        Ok(())
    }

    /// 透過外掛解析當下終端畫面中的原生審批或提問提示（含與會話紀錄核對補齊），連同輸出序號。
    fn resolved_screen_prompt(&self) -> (Option<crate::approvals::ScreenPrompt>, u64) {
        let (card_opt, seq) = self.screen_prompt_snapshot();
        let Some(mut card) = card_opt else {
            return (None, seq);
        };
        if !card.is_question || card.write_in_mode {
            return (Some(card), seq);
        }
        let Some((native, dir)) = &self.screen_record_source else {
            return (Some(card), seq);
        };
        let info = self.info.lock().unwrap().clone();
        let Some(h) = native.harness(&info.agent) else {
            return (Some(card), seq);
        };
        if !h.uses_question_record() {
            return (Some(card), seq);
        }
        let mut cache = self.question_cache.lock().unwrap();
        let status = Uuid::parse_str(&info.id)
            .ok()
            .and_then(|_| QuestionFileStamp::of(dir.join(format!("{}.json", info.id))));
        match status {
            Some(stamp) if !cache.status.as_ref().is_some_and(|(old, _)| *old == stamp) => {
                cache.status = std::fs::read(&stamp.0)
                    .ok()
                    .and_then(|data| serde_json::from_slice(&data).ok())
                    .map(|value| (stamp, value));
            }
            None => cache.status = None,
            _ => {}
        }
        let stamp = h
            .question_record(&info, cache.status.as_ref().map(|(_, v)| v))
            .and_then(QuestionFileStamp::of);
        let Some(stamp) = stamp else {
            cache.record = None;
            if !h.resolve_question_card(None, &mut card) {
                return (None, seq);
            }
            return (Some(card), seq);
        };
        if !cache.record.as_ref().is_some_and(|(old, _)| *old == stamp) {
            let tail = h.read_question_record_tail(&stamp.0);
            #[cfg(test)]
            {
                cache.reads += 1;
            }
            cache.record = Some((stamp, tail));
        }
        let record = cache.record.as_ref().and_then(|(_, v)| v.as_ref());
        if !h.resolve_question_card(record, &mut card) {
            return (None, seq);
        }
        (Some(card), seq)
    }

    /// 透過外掛解析當下終端畫面中的原生審批或提問提示；不走終端審批的 CLI 一律傳回 None。
    pub fn screen_prompt(&self) -> Option<crate::approvals::ScreenPrompt> {
        self.resolved_screen_prompt().0
    }

    fn has_pending_unmatched_question(&self) -> bool {
        self.screen_prompt_snapshot()
            .0
            .is_some_and(|card| card.is_question && !card.write_in_mode)
    }

    fn uses_question_record(&self) -> bool {
        let Some((native, _)) = &self.screen_record_source else {
            return false;
        };
        let agent = self.info.lock().unwrap().agent.clone();
        native
            .harness(&agent)
            .is_some_and(|h| h.uses_question_record())
    }

    fn has_waiting_screen_panel(&self) -> bool {
        let agent = self.info.lock().unwrap().agent.clone();
        let Some(cli) = Kind::of(&agent).cli() else {
            return false;
        };
        if !cli.uses_screen_approvals() {
            return false;
        }
        self.screen_wait()
            .is_some_and(|wait| wait.choices.is_some() || cli.has_waiting_screen(&wait.lines))
    }

    /// 測試輔助：調整送鍵後等畫面離開上限與送鍵前安靜時間。
    #[cfg(test)]
    pub(crate) fn set_screen_drive_timings_for_test(&self, leave_timeout_ms: u64, quiet_ms: u64) {
        self.screen_leave_timeout_ms
            .store(leave_timeout_ms, Ordering::Relaxed);
        self.screen_quiet_ms.store(quiet_ms, Ordering::Relaxed);
    }

    /// 在終端畫面審批／提問上安全代為作答（核心不硬編碼任何 CLI 按鍵，全由外掛 `Cli` 提供）：
    /// - 持 `input_gate` 後於 `screen_approval` → `approvals` 鎖內確認 id 仍在、未在作答中、
    ///   不在墓碑中，原子標記 `answering = true`；送出最終按鍵後記下墓碑並等待畫面確實離開，
    ///   期限內未離開不當成功（回 `Uncertain`）且保留墓碑防止卡片復活。
    /// - 所有能力檢查於送出第一個按鍵前完成；Amend 僅認當下畫面的結構化 `amend_mode`，
    ///   絕不掃描歷史輸出，並等文字回顯後才提交。
    /// - 送最終鍵前先寫入 `Outcome::Decided`、確認無新輸出且安靜至少 100ms、
    ///   中途半幀不誤中斷、已送部分按鍵失敗時說明終端當下狀態。
    pub fn drive_screen_approval<F>(
        &self,
        approval_id: &str,
        expected_fp: &str,
        request: crate::approvals::ScreenActionRequest<'_>,
        verify_auth: F,
    ) -> std::result::Result<(), crate::approvals::AnswerError>
    where
        F: FnOnce() -> std::result::Result<(), crate::approvals::AnswerError>,
    {
        use crate::approvals::AnswerError;

        /// 終端剛有使用者直接鍵盤輸入時的保護冷卻期（毫秒），避免與使用者搶奪選單游標。
        const TERMINAL_INPUT_COOLDOWN_MS: u64 = 1_500;

        let cli = Kind::of(&self.info.lock().unwrap().agent)
            .cli()
            .ok_or_else(|| AnswerError::Invalid("当前会话不支持终端画面审批".into()))?;
        let keys = cli
            .screen_key_bindings()
            .ok_or_else(|| AnswerError::Invalid("当前会话未提供终端画面按键定义".into()))?;

        let ticket = self.handover_ticket();
        let _gate = self.input_gate.lock().unwrap();
        self.require_handover_input(ticket)
            .map_err(|err| AnswerError::Invalid(err.to_string()))?;
        verify_auth()?;

        // 最近剛有使用者在終端直接輸入按鍵，拒絕搶奪游標。
        let last_term_in = self.terminal_input_at.load(Ordering::Relaxed);
        if last_term_in > 0 && now().saturating_sub(last_term_in) < TERMINAL_INPUT_COOLDOWN_MS {
            return Err(AnswerError::TerminalBusy("终端正在操作，请稍后重试".into()));
        }

        // 持 `input_gate` 後再鎖 `screen_approval` → `approvals`，原子佔住這張卡。
        {
            let screen_state = self.screen_approval.lock().unwrap();
            let mut approvals = self.approvals.lock().unwrap();
            if screen_state.answered_tombstone.as_deref() == Some(expected_fp) {
                return Err(AnswerError::Gone);
            }
            let Some(pending) = approvals
                .iter_mut()
                .find(|pending| pending.id == approval_id && pending.is_screen())
            else {
                return Err(AnswerError::Gone);
            };
            if pending.is_answering() {
                return Err(AnswerError::InProgress);
            }
            if pending.screen_fingerprint() != Some(expected_fp) {
                return Err(AnswerError::Stale(
                    "终端提示已变化，未发送任何按键，请刷新后重试".into(),
                ));
            }
            pending.set_answering(true);
        }

        /// RAII 保護：任何路徑結束時清理 `answering` 標記（卡片尚在時）。
        struct AnsweringGuard<'a> {
            runtime: &'a Runtime,
            id: &'a str,
        }
        impl Drop for AnsweringGuard<'_> {
            fn drop(&mut self) {
                let mut approvals = self.runtime.approvals.lock().unwrap();
                if let Some(pending) = approvals.iter_mut().find(|p| p.id == self.id) {
                    pending.set_answering(false);
                }
            }
        }
        let _answering_guard = AnsweringGuard {
            runtime: self,
            id: approval_id,
        };

        // 讀取當下畫面，並於零按鍵前由外掛完成全部能力／角色／計畫驗證。
        let initial_prompt = self
            .screen_prompt()
            .filter(|p| p.fingerprint == expected_fp)
            .ok_or_else(|| AnswerError::Stale("终端提示已变化，请刷新后重试".into()))?;
        let mut group = initial_prompt.questions.len() > 1;
        if group && request.decision == crate::approvals::Decision::Answer {
            if let Some(ans) = request.answers {
                let has_first = initial_prompt
                    .questions
                    .first()
                    .is_some_and(|q| ans.contains_key(&q.question));
                let has_later = initial_prompt
                    .questions
                    .iter()
                    .skip(1)
                    .any(|q| ans.contains_key(&q.question));
                if has_first && !has_later {
                    group = false;
                }
            }
        }
        if group && request.decision != crate::approvals::Decision::Answer {
            return Err(AnswerError::Invalid(
                "请一次回答全部题目，或在终端中操作".into(),
            ));
        }
        let sequence = initial_prompt.questions;
        let count = if group { sequence.len() } else { 1 };
        // 整份請求持有同一把輸入鎖。每次依當下游標與勾選狀態重新規劃這一題的按鍵。
        for index in 0..count {
            let cur = self
                .resolved_screen_prompt()
                .0
                .ok_or_else(|| AnswerError::Stale("终端提示已关闭".into()))?;
            if (group && !cur.matches_screen_question(&sequence[index]))
                || (!group && cur.fingerprint != expected_fp)
            {
                return Err(AnswerError::Stale(
                    "终端题目或选项已变化，已停止作答".into(),
                ));
            }
            self.drive_screen_panel(
                approval_id,
                expected_fp,
                cur,
                request,
                keys,
                if group { sequence.last() } else { None },
                if group { sequence.get(index + 1) } else { None },
            )?;
        }
        Ok(())
    }

    fn drive_screen_panel(
        &self,
        approval_id: &str,
        card_fp: &str,
        initial_prompt: crate::approvals::ScreenPrompt,
        request: crate::approvals::ScreenActionRequest<'_>,
        keys: crate::approvals::ScreenKeyBindings,
        last_question: Option<&crate::approvals::Question>,
        next: Option<&crate::approvals::Question>,
    ) -> std::result::Result<(), crate::approvals::AnswerError> {
        use crate::approvals::{AnswerError, Outcome, ScreenActionPlan, ScreenPrompt};
        let expected = initial_prompt.fingerprint.clone();
        let expected_fp = expected.as_str();
        let cli = Kind::of(&self.info.lock().unwrap().agent)
            .cli()
            .ok_or(AnswerError::Gone)?;
        let plan = cli.plan_screen_action(&initial_prompt, &request)?;

        let decision = request.decision;
        let reason_text = request
            .reason
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_string);
        let leave_timeout_ms = self.screen_leave_timeout_ms.load(Ordering::Relaxed);
        let quiet_ms = self.screen_quiet_ms.load(Ordering::Relaxed);
        let mut sent_any_key = false;

        let describe_state = |prompt: Option<&ScreenPrompt>| -> String {
            match prompt {
                None => "未检测到有效选择面板".into(),
                Some(p) if p.write_in_mode => format!("自定义回答输入栏「{}」", p.summary),
                Some(p) if p.amend_mode => format!("说明输入栏「{}」", p.summary),
                Some(p) => {
                    let cur_label = p
                        .options
                        .get(p.cursor)
                        .map(|o| o.label.as_str())
                        .unwrap_or("未知选项");
                    format!("「{}」第 {} 项（{}）", p.summary, p.cursor + 1, cur_label)
                }
            }
        };

        let abort_err = |sent: bool, prompt: Option<&ScreenPrompt>, detail: &str| -> AnswerError {
            if sent {
                AnswerError::Uncertain(format!(
                    "已发送部分按键，{detail}（终端当前停在：{}），请在终端中确认处理",
                    describe_state(prompt)
                ))
            } else {
                AnswerError::Stale(format!("{detail}，未发送任何按键，请刷新后重试"))
            }
        };

        let send_bytes =
            |bytes: &[u8], sent_flag: &mut bool| -> std::result::Result<(), AnswerError> {
                self.write(bytes).map_err(|err| {
                    if *sent_flag {
                        AnswerError::Uncertain(format!(
                            "已发送部分按键，但后续写入终端失败（{err}），请在终端中确认处理"
                        ))
                    } else {
                        AnswerError::Invalid(format!("无法向终端发送按键：{err}"))
                    }
                })?;
                *sent_flag = true;
                Ok(())
            };

        let same_question_text = |a: &str, b: &str| -> bool {
            let mut ai = a.chars().filter(|c| !c.is_whitespace());
            let mut bi = b.chars().filter(|c| !c.is_whitespace());
            loop {
                match (ai.next(), bi.next()) {
                    (Some(ca), Some(cb)) if ca == cb => {}
                    (None, None) => return true,
                    _ => return false,
                }
            }
        };

        let prev_header = initial_prompt
            .questions
            .first()
            .map(|q| q.header.clone())
            .unwrap_or_default();
        let prev_question = initial_prompt
            .questions
            .first()
            .map(|q| q.question.clone())
            .unwrap_or_default();

        // 移動游標時容忍重畫半幀（None），僅在畫面切到不同指紋時中止；每步皆核對游標停在實際可見的對應編號上。
        let move_cursor = |mut prompt: ScreenPrompt,
                           target: usize,
                           sent_flag: &mut bool|
         -> std::result::Result<ScreenPrompt, AnswerError> {
            let max_steps = prompt.options.len().saturating_add(2);
            for _ in 0..max_steps {
                if prompt.cursor == target
                    && prompt
                        .options
                        .get(target)
                        .is_some_and(|o| o.visible && o.selected && o.number == target + 1)
                {
                    return Ok(prompt);
                }
                let prev = prompt.cursor;
                let key = if target > prev {
                    keys.next_option
                } else {
                    keys.prev_option
                };
                let current = self.resolved_screen_prompt().0;
                if !current.as_ref().is_some_and(|p| {
                    p.fingerprint == expected_fp
                        && p.cursor == prev
                        && p.options
                            .get(prev)
                            .is_some_and(|o| o.visible && o.selected && o.number == prev + 1)
                }) {
                    return Err(abort_err(
                        *sent_flag,
                        current.as_ref(),
                        "移动光标前终端提示已变化",
                    ));
                }
                self.write(key).map_err(|err| {
                    if *sent_flag {
                        AnswerError::Uncertain(format!(
                            "已发送部分按键，移动光标失败（{err}），请在终端中确认处理"
                        ))
                    } else {
                        AnswerError::Invalid(format!("无法向终端发送按键：{err}"))
                    }
                })?;
                *sent_flag = true;
                let start = now();
                let mut moved = false;
                while now().saturating_sub(start) < 1_200 {
                    std::thread::sleep(std::time::Duration::from_millis(25));
                    match self.resolved_screen_prompt().0 {
                        Some(next) if next.fingerprint == expected_fp => {
                            if next.cursor != prev
                                && next.options.get(next.cursor).is_some_and(|o| {
                                    o.visible && o.selected && o.number == next.cursor + 1
                                })
                            {
                                prompt = next;
                                moved = true;
                                break;
                            }
                        }
                        Some(other) => {
                            return Err(abort_err(
                                *sent_flag,
                                Some(&other),
                                "移动光标期间终端提示已变化",
                            ));
                        }
                        None => {
                            // 僅在畫面已明確切成非提問或不同題目時立即中止；同題逐行重畫半幀（如 ↑/↓ N more 尚未刷完）繼續輪詢。
                            if let Some(raw) = self.screen_prompt_snapshot().0 {
                                let switched_away = !raw.is_question
                                    || raw.questions.first().is_none_or(|q| {
                                        (!q.header.is_empty() && q.header != prev_header)
                                            || (!raw.incomplete_screen
                                                && !same_question_text(&q.question, &prev_question))
                                    });
                                if switched_away {
                                    return Err(abort_err(
                                        *sent_flag,
                                        Some(&raw),
                                        "移动光标期间终端提示已变化",
                                    ));
                                }
                            }
                        }
                    }
                }
                if !moved {
                    break;
                }
            }
            let (final_opt, _) = self.resolved_screen_prompt();
            match final_opt {
                Some(verified)
                    if verified.fingerprint == expected_fp
                        && verified.cursor == target
                        && verified
                            .options
                            .get(target)
                            .is_some_and(|o| o.visible && o.selected && o.number == target + 1) =>
                {
                    Ok(verified)
                }
                other => Err(abort_err(
                    *sent_flag,
                    other.as_ref(),
                    "未能确认光标停在目标选项上",
                )),
            }
        };

        // 送出最終確認鍵前確認輸出已安靜至少 quiet_ms 且自核對快照後無任何新幀。
        let wait_quiet_and_verify = |sent_flag: bool,
                                     check: &dyn Fn(&ScreenPrompt) -> bool,
                                     what: &str|
         -> std::result::Result<ScreenPrompt, AnswerError> {
            for _attempt in 0..4 {
                let (snap_opt, snap_seq) = self.resolved_screen_prompt();
                let Some(snap) = snap_opt else {
                    return Err(abort_err(sent_flag, None, what));
                };
                if !check(&snap) {
                    return Err(abort_err(sent_flag, Some(&snap), what));
                }
                if quiet_ms > 0 {
                    let start = now();
                    loop {
                        let last_out = self.output_at.load(Ordering::Relaxed);
                        let cur = now();
                        let quiet_done = last_out == 0 || cur.saturating_sub(last_out) >= quiet_ms;
                        let elapsed_enough = cur.saturating_sub(start) >= quiet_ms;
                        if quiet_done && (elapsed_enough || last_out == 0) {
                            break;
                        }
                        if cur.saturating_sub(start) >= quiet_ms.saturating_mul(4).max(400) {
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(20));
                    }
                }
                let latest_seq = self.journal.lock().unwrap().latest();
                if latest_seq == snap_seq {
                    return Ok(snap);
                }
            }
            let (last_opt, _) = self.resolved_screen_prompt();
            Err(abort_err(
                sent_flag,
                last_opt.as_ref(),
                "终端画面仍在持续变化，未送出最终确认",
            ))
        };

        // 送入文字後等終端回顯序號增加，並確認仍停在預期的輸入模式。
        let type_and_wait_echo = |text: &str,
                                  sent_flag: &mut bool,
                                  check_mode: &dyn Fn(&ScreenPrompt) -> bool,
                                  mode_label: &str|
         -> std::result::Result<(), AnswerError> {
            let (before, before_seq) = self.resolved_screen_prompt();
            if !before.as_ref().is_some_and(check_mode) {
                return Err(abort_err(
                    *sent_flag,
                    before.as_ref(),
                    "写入文字前终端提示已变化",
                ));
            }
            self.write(text.as_bytes()).map_err(|err| {
                AnswerError::Uncertain(format!(
                    "已进入{mode_label}，但写入文本失败（{err}），请在终端中确认处理"
                ))
            })?;
            *sent_flag = true;
            let start = now();
            let mut echoed = false;
            while now().saturating_sub(start) < 1_000 {
                std::thread::sleep(std::time::Duration::from_millis(25));
                if self.journal.lock().unwrap().latest() > before_seq {
                    echoed = true;
                    break;
                }
            }
            if !echoed {
                let (cur, _) = self.resolved_screen_prompt();
                return Err(abort_err(
                    *sent_flag,
                    cur.as_ref(),
                    &format!("已输入文本但未收到{mode_label}回显"),
                ));
            }
            let (cur, _) = self.resolved_screen_prompt();
            if !cur.as_ref().is_some_and(check_mode) {
                return Err(abort_err(
                    *sent_flag,
                    cur.as_ref(),
                    &format!("输入文本后已离开{mode_label}"),
                ));
            }
            Ok(())
        };

        // 送最後一鍵前先寫入 Decided outcome，送出後寫下墓碑並等畫面確實離開；
        // 期限內未離開絕不當成功，回報 Uncertain 並保留墓碑防止同指紋卡片復活。
        let commit_final_key = |final_key: &[u8],
                                active_fp: &str,
                                sent_flag: &mut bool|
         -> std::result::Result<(), AnswerError> {
            if let Some(next) = next {
                self.write(final_key)
                    .map_err(|_| AnswerError::Uncertain("提交当前题失败，请在终端确认".into()))?;
                let start = now();
                let mut mismatch_since: Option<u64> = None;
                while now().saturating_sub(start) < leave_timeout_ms {
                    if let Some(p) = self.resolved_screen_prompt().0 {
                        if p.matches_screen_question(next) {
                            return Ok(());
                        }
                        if p.fingerprint != active_fp && p.fingerprint != expected_fp {
                            return Err(AnswerError::Stale(
                                "下一题与原请求不符，已停止作答".into(),
                            ));
                        }
                        mismatch_since = None;
                    } else if let Some(raw) = self.screen_prompt_snapshot().0 {
                        if !raw.is_question {
                            return Err(AnswerError::Stale(
                                "下一题与原请求不符，已停止作答".into(),
                            ));
                        }
                        let moved_header = !raw.write_in_mode
                            && raw
                                .questions
                                .first()
                                .is_some_and(|q| !q.header.is_empty() && q.header != prev_header);
                        if moved_header {
                            // 完整未收合畫面已與紀錄矛盾時立即停止；收合畫面容忍極短暫的逐行重畫半幀（120ms）。
                            let since = *mismatch_since.get_or_insert_with(now);
                            if !raw.incomplete_screen || now().saturating_sub(since) >= 120 {
                                return Err(AnswerError::Stale(
                                    "下一题与原请求不符，已停止作答".into(),
                                ));
                            }
                        } else {
                            mismatch_since = None;
                        }
                    }
                    std::thread::sleep(std::time::Duration::from_millis(25));
                }
                return Err(AnswerError::Uncertain(
                    "当前题已提交，未能确认下一题".into(),
                ));
            }
            let outcome = Outcome::Decided {
                decision,
                message: reason_text.clone(),
            };
            {
                let mut approvals = self.approvals.lock().unwrap();
                if let Some(pending) = approvals.iter_mut().find(|p| p.id == approval_id) {
                    pending.set_outcome(outcome);
                }
            }
            self.write(final_key).map_err(|err| {
                // 寫入失敗，清回未定 outcome 避免誤報已決定。
                let mut approvals = self.approvals.lock().unwrap();
                if let Some(pending) = approvals.iter_mut().find(|p| p.id == approval_id) {
                    let _ = pending.take_outcome();
                }
                AnswerError::Uncertain(format!(
                    "发送最终确认按键失败（{err}），请在终端中确认当前状态"
                ))
            })?;
            *sent_flag = true;
            {
                let mut screen_state = self.screen_approval.lock().unwrap();
                screen_state.answered_tombstone = Some(
                    if last_question.is_some() {
                        expected_fp
                    } else {
                        card_fp
                    }
                    .to_string(),
                );
                screen_state.tombstone_missing_since = None;
            }
            let start = now();
            let mut absent_since = None;
            loop {
                let (cur, _) = self.resolved_screen_prompt();
                let left = match &cur {
                    None if last_question.is_some() => {
                        now().saturating_sub(*absent_since.get_or_insert_with(now))
                            >= crate::approvals::SCREEN_LEAVE_CONFIRM_MS.min(leave_timeout_ms / 2)
                    }
                    None => true,
                    Some(p) => {
                        absent_since = None;
                        p.fingerprint != expected_fp
                            && p.fingerprint != active_fp
                            && !last_question.is_some_and(|q| {
                                p.is_question
                                    && p.questions.first().is_some_and(|cur_q| {
                                        cur_q.header == q.header
                                            && same_question_text(&cur_q.question, &q.question)
                                    })
                            })
                    }
                };
                if left {
                    // 畫面已確認切換到不同面板時可立即清墓碑；若變為 None 則留給 sync 去抖滿門檻後清除。
                    if cur.is_some() {
                        let mut screen_state = self.screen_approval.lock().unwrap();
                        if screen_state.answered_tombstone.as_deref()
                            == Some(if last_question.is_some() {
                                expected_fp
                            } else {
                                card_fp
                            })
                        {
                            screen_state.answered_tombstone = None;
                            screen_state.tombstone_missing_since = None;
                        }
                    }
                    return Ok(());
                }
                if now().saturating_sub(start) >= leave_timeout_ms {
                    // Write-in 提交後可能仍停在文字欄，或退回同題選單；抑制實際留在畫面上的卡。
                    if last_question.is_some() {
                        if let Some(screen) = &cur {
                            self.screen_approval.lock().unwrap().answered_tombstone =
                                Some(screen.fingerprint.clone());
                        }
                    }
                    // 期限內未確認終端畫面離開時，把先前預寫的 Decided 覆寫成 Uncertain，
                    // 避免團隊時間線誤記成「已允许」／「已拒绝权限请求，任务已暂停」。
                    {
                        let mut approvals = self.approvals.lock().unwrap();
                        if let Some(pending) = approvals.iter_mut().find(|p| p.id == approval_id) {
                            pending.set_outcome(Outcome::Uncertain);
                        }
                    }
                    return Err(AnswerError::Uncertain(format!(
                        "已发送确认按键，但终端画面尚未变化（当前停在：{}），请在终端中确认处理",
                        describe_state(cur.as_ref())
                    )));
                }
                std::thread::sleep(std::time::Duration::from_millis(30));
            }
        };

        match plan {
            ScreenActionPlan::SelectOption { target } => {
                let _ = move_cursor(initial_prompt, target, &mut sent_any_key)?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| {
                        p.fingerprint == expected_fp
                            && !p.amend_mode
                            && p.cursor == target
                            && p.options
                                .get(target)
                                .is_some_and(|o| o.visible && o.selected && o.number == target + 1)
                    },
                    "提交前未能确认光标停在目标选项",
                )?;
                commit_final_key(keys.submit, expected_fp, &mut sent_any_key)
            }
            ScreenActionPlan::Skip => {
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| p.fingerprint == expected_fp && p.skippable,
                    "跳过前终端提示已变化",
                )?;
                commit_final_key(keys.skip, expected_fp, &mut sent_any_key)
            }
            ScreenActionPlan::Amend { target, note } => {
                // 絕不掃描歷史輸出；必須透過結構化解析確認已進入同面板的 `amend_mode` 才打字。
                if !initial_prompt.amend_mode {
                    let _ = move_cursor(initial_prompt, target, &mut sent_any_key)?;
                    let _ = wait_quiet_and_verify(
                        sent_any_key,
                        &|p| p.fingerprint == expected_fp && p.cursor == target,
                        "进入说明输入前未能确认光标停在拒绝选项",
                    )?;
                    send_bytes(keys.enter_amend, &mut sent_any_key)?;
                    let start = now();
                    let mut amend_entered = false;
                    while now().saturating_sub(start) < 1_200 {
                        std::thread::sleep(std::time::Duration::from_millis(30));
                        match self.resolved_screen_prompt().0 {
                            Some(p) if p.fingerprint == expected_fp && p.amend_mode => {
                                amend_entered = true;
                                break;
                            }
                            Some(other) if other.fingerprint != expected_fp => {
                                return Err(abort_err(
                                    sent_any_key,
                                    Some(&other),
                                    "等待说明输入栏期间终端提示已变化",
                                ));
                            }
                            _ => {}
                        }
                    }
                    if !amend_entered {
                        let (cur, _) = self.resolved_screen_prompt();
                        return Err(abort_err(
                            sent_any_key,
                            cur.as_ref(),
                            "未能确认已进入说明输入栏，已停止输入文本",
                        ));
                    }
                }
                type_and_wait_echo(
                    &note,
                    &mut sent_any_key,
                    &|p| p.fingerprint == expected_fp && p.amend_mode,
                    "说明输入栏",
                )?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| p.fingerprint == expected_fp && p.amend_mode,
                    "提交说明前未能确认仍处于说明输入栏",
                )?;
                commit_final_key(keys.submit, expected_fp, &mut sent_any_key)
            }
            ScreenActionPlan::WriteInDirect { text } => {
                type_and_wait_echo(
                    &text,
                    &mut sent_any_key,
                    &|p| p.fingerprint == expected_fp && p.write_in_mode,
                    "自定义回答输入栏",
                )?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| p.fingerprint == expected_fp && p.write_in_mode,
                    "提交自定义回答前画面已变化",
                )?;
                commit_final_key(keys.submit, expected_fp, &mut sent_any_key)
            }
            ScreenActionPlan::EnterWriteIn {
                target,
                text,
                expected_header,
                expected_question,
            } => {
                // 進入 Write-in 後嚴格核對題目（header 與 question）一致，並以新指紋核對打字前畫面。
                let _ = move_cursor(initial_prompt, target, &mut sent_any_key)?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| {
                        p.fingerprint == expected_fp
                            && p.cursor == target
                            && p.options
                                .get(target)
                                .is_some_and(|o| o.visible && o.selected && o.number == target + 1)
                    },
                    "进入自定义回答前未能确认光标位置",
                )?;
                send_bytes(keys.submit, &mut sent_any_key)?;
                let start = now();
                let mut write_in_fp = None;
                while now().saturating_sub(start) < 1_200 {
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    if let Some(p) = self.resolved_screen_prompt().0 {
                        if p.write_in_mode {
                            let matched_q = p.questions.first().is_some_and(|q| {
                                q.header == expected_header
                                    && same_question_text(&q.question, &expected_question)
                            });
                            if matched_q {
                                write_in_fp = Some(p.fingerprint);
                                break;
                            }
                            return Err(abort_err(
                                sent_any_key,
                                Some(&p),
                                "进入的自定义回答题目与原题不符，已停止输入",
                            ));
                        } else if p.fingerprint != expected_fp {
                            return Err(abort_err(
                                sent_any_key,
                                Some(&p),
                                "等待自定义回答输入栏期间终端提示已变化",
                            ));
                        }
                    }
                }
                let Some(wi_fp) = write_in_fp else {
                    let (cur, _) = self.resolved_screen_prompt();
                    return Err(abort_err(
                        sent_any_key,
                        cur.as_ref(),
                        "未能进入对应题目的自定义回答输入栏，已停止输入",
                    ));
                };
                type_and_wait_echo(
                    &text,
                    &mut sent_any_key,
                    &|p| p.fingerprint == wi_fp && p.write_in_mode,
                    "自定义回答输入栏",
                )?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| p.fingerprint == wi_fp && p.write_in_mode,
                    "提交自定义回答前未能确认仍处于同一题输入栏",
                )?;
                commit_final_key(keys.submit, &wi_fp, &mut sent_any_key)
            }
            ScreenActionPlan::MultiSelect {
                toggles,
                expected_checked,
                submit_cursor,
            } => {
                // 逐項勾選前已完成整份計畫驗證；中途任何一步失敗立刻停手並回報終端狀態。
                let mut current = initial_prompt;
                for (idx, want) in toggles {
                    current = move_cursor(current, idx, &mut sent_any_key)?;
                    if current.options.get(idx).and_then(|opt| opt.checked) == Some(want)
                        && current.options.get(idx).is_some_and(|opt| opt.visible)
                    {
                        continue;
                    }
                    send_bytes(keys.toggle, &mut sent_any_key)?;
                    let start = now();
                    let mut toggled = false;
                    while now().saturating_sub(start) < 1_000 {
                        std::thread::sleep(std::time::Duration::from_millis(25));
                        match self.resolved_screen_prompt().0 {
                            Some(next) if next.fingerprint == expected_fp => {
                                if next
                                    .options
                                    .get(idx)
                                    .is_some_and(|opt| opt.visible && opt.checked == Some(want))
                                {
                                    current = next;
                                    toggled = true;
                                    break;
                                }
                            }
                            Some(other) => {
                                return Err(abort_err(
                                    sent_any_key,
                                    Some(&other),
                                    "多选勾选期间终端提示已变化",
                                ));
                            }
                            None => {
                                if let Some(raw) = self.screen_prompt_snapshot().0 {
                                    let switched_away = !raw.is_question
                                        || raw.questions.first().is_none_or(|q| {
                                            (!q.header.is_empty() && q.header != prev_header)
                                                || (!raw.incomplete_screen
                                                    && !same_question_text(
                                                        &q.question,
                                                        &prev_question,
                                                    ))
                                        });
                                    if switched_away {
                                        return Err(abort_err(
                                            sent_any_key,
                                            Some(&raw),
                                            "多选勾选期间终端提示已变化",
                                        ));
                                    }
                                }
                            }
                        }
                    }
                    if !toggled {
                        let (cur, _) = self.resolved_screen_prompt();
                        return Err(abort_err(
                            sent_any_key,
                            cur.as_ref(),
                            &format!("未能确认第 {} 项的勾选状态", idx + 1),
                        ));
                    }
                }
                // 送 Enter 提交前，將游標移至非 Write-in 選項，並驗證畫面內可見的核取方塊狀態與預期相符。
                let _ = move_cursor(current, submit_cursor, &mut sent_any_key)?;
                let _ = wait_quiet_and_verify(
                    sent_any_key,
                    &|p| {
                        p.fingerprint == expected_fp
                            && p.cursor == submit_cursor
                            && p.options.get(submit_cursor).is_some_and(|o| {
                                o.visible && o.selected && o.number == submit_cursor + 1
                            })
                            && expected_checked.iter().all(|(idx, want)| {
                                p.options
                                    .get(*idx)
                                    .is_some_and(|opt| !opt.visible || opt.checked == Some(*want))
                            })
                    },
                    "提交多选前未能确认全部勾选状态与光标位置一致",
                )?;
                commit_final_key(keys.submit, expected_fp, &mut sent_any_key)
            }
        }
    }

    /// 剛啟動的 CLI（例如部署後恢復對話）還在載入、把對話整段重畫：這時貼進去的訊息畫得出來，
    /// 回車卻常常沒按成，留在輸入框裡。等它啟動滿 2.5 秒、輸出安靜 0.5 秒再送；最多等到啟動後
    /// 8 秒。啟動很久的 CLI 不等（工作中插入的話，轉圈一直在輸出，不能等它安靜）。停在啟動時的
    /// 選擇畫面（信任這個資料夾）很久才選的，從過了那個畫面（第一次看到程序登記）時算起。
    fn wait_started(&self) {
        if self.started == 0 {
            return;
        }
        let started = self.started.max(self.ready.load(Ordering::Relaxed));
        let fresh = !self.resumed
            && !self.worked.load(Ordering::Relaxed)
            && !self.queue.lock().unwrap().has_worked();
        loop {
            let at = now();
            let last = self.output_at.load(Ordering::Relaxed);
            if settled(at, started, last) || (fresh && self.fresh_started_ready(at, started, last))
            {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    }

    fn fresh_started_ready(&self, at: u64, started: u64, last_output: u64) -> bool {
        if self.registered.load(Ordering::Relaxed)
            || matches!(*self.cli.lock().unwrap(), Some((CliState::Idle, _)))
        {
            return true;
        }
        !self.saw_startup_prompt.load(Ordering::Relaxed)
            && at.saturating_sub(started) >= 300
            && last_output >= started
            && at.saturating_sub(last_output) >= 250
    }

    /// 寫一則訊息的一部分（粘貼或回車）。進程已經結束時什麼都沒寫；寫到一半出錯時不知道寫了多少，
    /// 都算可能寫進了一部分。`pasted`：前面已經貼上了。
    fn write_part(&self, data: &[u8], pasted: bool) -> std::result::Result<(), SendFailure> {
        self.input_at.store(now(), Ordering::Relaxed);
        let mut writer = self.writer.lock().unwrap();
        let Some(writer) = writer.as_mut() else {
            return Err(SendFailure {
                reason: "会话进程已结束".into(),
                partial: pasted,
            });
        };
        writer
            .write_all(data)
            .and_then(|_| writer.flush())
            .map_err(|error| SendFailure {
                reason: format!("写入终端失败：{error}"),
                partial: true,
            })
    }

    /// 記下 CLI 的輸入框裡有沒有還沒送出的字；變了、又在等重新連接時通知各頁面。
    fn set_typing(&self, typing: bool) {
        if self.typing.swap(typing, Ordering::Relaxed) != typing
            && self.reconnect.lock().unwrap().active()
        {
            self.touch();
        }
    }

    fn write(&self, data: &[u8]) -> Result<()> {
        self.input_at.store(now(), Ordering::Relaxed);
        // 先記一次輸入再寫：之後解析的等待區域一定換代（寫入失敗也只是多換一代，較保守）。
        self.inputs.fetch_add(1, Ordering::AcqRel);
        let mut writer = self.writer.lock().unwrap();
        let writer = writer.as_mut().context("会话进程已结束")?;
        writer.write_all(data).map_err(|error| {
            crate::log_warn!("无法写入会话终端：{error}");
            anyhow::Error::new(error).context("无法写入会话终端")
        })?;
        writer.flush().map_err(|error| {
            crate::log_warn!("无法写入会话终端：{error}");
            anyhow::Error::new(error).context("无法写入会话终端")
        })?;
        if data.iter().any(|byte| matches!(byte, b'\r' | b'\n')) {
            self.entered.store(now(), Ordering::Relaxed);
        }
        Ok(())
    }
    pub fn resize(&self, attachment: &str, cols: u16, rows: u16) -> Result<()> {
        let controller = self.controller.lock().unwrap();
        if controller.as_deref() != Some(attachment) {
            bail!("not_controller");
        }
        drop(controller);
        self.apply_size(cols, rows)
    }

    /// 頁面回報自己是否正在看終端畫面，以及終端在它那裡剛好塞滿的欄列數。
    /// PTY 取正在看的頁面中最寬的那一個：電腦一直是全寬；比它窄的手機在網頁端
    /// 改用依手機寬度重新換行的閱讀版，不縮小也不左右捲動。只有手機在看時就用手機的尺寸。
    /// 看對話或在背景的頁面不參與。決定尺寸的頁面離開時不立刻縮小（回傳 true，
    /// 呼叫端 10 秒後再呼叫 `settle`），切換分頁很快回來就不會讓 CLI 重排。
    pub fn view(&self, attachment: &str, size: Option<(u16, u16)>) -> bool {
        {
            let mut views = self.views.lock().unwrap();
            match size {
                Some((cols, rows)) if (10..=500).contains(&cols) && (2..=300).contains(&rows) => {
                    views.insert(attachment.into(), (cols, rows))
                }
                _ => views.remove(attachment),
            };
        }
        self.negotiate(false)
    }

    /// 延遲時間到了：原本決定尺寸的頁面還沒回來，就改用目前最寬的頁面。
    pub fn settle(&self) {
        self.negotiate(true);
    }

    fn negotiate(&self, force: bool) -> bool {
        let views = self.views.lock().unwrap();
        let Some((id, (cols, rows))) = views
            .iter()
            .max_by_key(|(_, (cols, rows))| (*cols, *rows))
            .map(|(id, size)| (id.clone(), *size))
        else {
            return false;
        };
        let mut owner = self.owner.lock().unwrap();
        let owner_left = owner
            .as_ref()
            .is_some_and(|owner| !views.contains_key(owner));
        drop(views);
        let current = *self.size.lock().unwrap();
        if !force && owner_left && cols < current.0 {
            return true;
        }
        *owner = Some(id);
        drop(owner);
        let _ = self.apply_size(cols, rows);
        false
    }

    fn apply_size(&self, cols: u16, rows: u16) -> Result<()> {
        if !(10..=500).contains(&cols) || !(2..=300).contains(&rows) {
            bail!("终端尺寸超出范围");
        }
        let held = self.held.lock().unwrap().clone();
        if let Some(link) = held {
            link.resize(cols, rows)?;
        } else {
            self.master
                .lock()
                .unwrap()
                .as_ref()
                .context("会话进程已结束")?
                .resize(PtySize {
                    rows,
                    cols,
                    pixel_width: 0,
                    pixel_height: 0,
                })?;
        }
        // 在回放的鎖裡記下、送出：輸出也是在這個鎖裡寫進回放、送給頁面，記下的位置（在第幾框之後）跟各頁面收到的
        // 順序一樣，之後接上的頁面照順序改大小再解析，畫面跟當時看著的那一台一樣。
        let failed = {
            let mut journal = self.journal.lock().unwrap();
            let mut size = self.size.lock().unwrap();
            if *size == (cols, rows) {
                return Ok(());
            }
            *size = (cols, rows);
            self.resized_at.store(now(), Ordering::Relaxed);
            let failed = journal.resized(cols, rows).err();
            let _ = self.events.send(Event::Resize { cols, rows });
            failed
        };
        if let Some(error) = failed {
            crate::log_warn!("终端尺寸记录写入失败：{error:#}");
        }
        Ok(())
    }
}

/// 頁面直接送來的按鍵會不會在 CLI 的輸入框裡留下還沒送出的字：有回車（送出）或 Ctrl+C（清掉）是
/// 不會；跳脫序列（方向鍵、滑鼠、粘貼的頭尾）以外有看得見的字是會；只有方向鍵這類是不知道（`None`）。
fn leaves_text(data: &[u8]) -> Option<bool> {
    if data.iter().any(|byte| matches!(byte, b'\r' | 0x03)) {
        return Some(false);
    }
    let mut index = 0;
    let mut text = false;
    while index < data.len() {
        if data[index] == 0x1b {
            index += 1;
            match data.get(index) {
                // CSI：參數一直到結尾的字元（0x40–0x7e）。
                Some(b'[') => {
                    index += 1;
                    while index < data.len() && !(0x40..=0x7e).contains(&data[index]) {
                        index += 1;
                    }
                    index += 1;
                }
                // SS3（應用模式的方向鍵）：ESC O 加一個字元。
                Some(b'O') => index += 2,
                _ => index += 1,
            }
            continue;
        }
        if data[index] >= 0x20 && data[index] != 0x7f {
            text = true;
        }
        index += 1;
    }
    text.then_some(true)
}

/// PTY 尺寸變了之後這麼久的輸出當成 CLI 照新尺寸重畫（見 `Runtime::observe`）。
const REDRAW_MS: u64 = 1_500;

/// 剛啟動的 CLI 安頓下來了沒（見 `Runtime::wait_started`）：啟動滿 2.5 秒、之後畫過東西、
/// 輸出安靜 0.5 秒；啟動 8 秒後一律算好了。
fn settled(at: u64, started: u64, last_output: u64) -> bool {
    const SETTLED_MS: u64 = 2_500;
    const QUIET_MS: u64 = 500;
    const LIMIT_MS: u64 = 8_000;
    let since = at.saturating_sub(started);
    since >= LIMIT_MS
        || (since >= SETTLED_MS
            && last_output >= started
            && at.saturating_sub(last_output) >= QUIET_MS)
}

#[cfg(test)]
impl Runtime {
    /// 測試用：等終端裡的殼層回到提示字元（最後一次輸入之後有輸出，且輸出已安靜 300 毫秒），最多 30 秒，
    /// 之後才結束它。互動的 bash 剛啟動（讀設定檔、還沒進到 readline）或正在處理 Ctrl+C 時收到 SIGHUP，
    /// 偶爾一直不結束，要再收到一次才結束（實測啟動後 0–30 毫秒送 300 次有 4 次、按 Ctrl+C
    /// 後立刻送 400 次有 23 次；等到這裡的條件再送，各 400 次都結束）。整套測試平行跑時這段時間更長，
    /// 等程序結束的測試因此偶爾逾時。
    pub(crate) fn wait_shell_ready(&self) {
        let start = std::time::Instant::now();
        loop {
            let output = self.output_at.load(Ordering::Relaxed);
            let input = self.input_at.load(Ordering::Relaxed);
            if output > 0 && output >= input && now().saturating_sub(output) >= 300 {
                return;
            }
            assert!(
                start.elapsed() < std::time::Duration::from_secs(30),
                "终端 30 秒内未回到提示符（最后输出 {output}，最后输入 {input}）"
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::native::encode_cwd;
    use serde_json::json;
    use std::fs;

    const BOUND: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";
    const CLEARED: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";

    struct Fixture {
        _directory: tempfile::TempDir,
        manager: Manager,
        store: Arc<Store>,
        project_id: String,
        project_path: String,
    }

    fn fixture() -> Fixture {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let app = directory.path().join("app");
        fs::create_dir_all(&app).unwrap();
        let project = store.add_project("应用", app.to_str().unwrap()).unwrap();
        let native = Arc::new(Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        ));
        Fixture {
            manager: Manager::new(directory.path().join("replay"), Arc::clone(&store), native),
            store,
            project_id: project.id,
            project_path: project.path,
            _directory: directory,
        }
    }

    #[cfg(unix)]
    #[test]
    fn terminals_use_the_login_shell_when_the_service_has_no_shell() {
        let real = "/bin/sh".to_string();
        let other = std::env::current_exe().unwrap().display().to_string();
        // 服務的環境有 SHELL 就用它。
        assert_eq!(pick_shell(Some(other.clone()), Some(real.clone())), other);
        // systemd 的系統服務沒有 SHELL：用使用者資料庫裡的登入殼層，不落到 /bin/sh。
        assert_eq!(pick_shell(None, Some(other.clone())), other);
        assert_eq!(pick_shell(Some("  ".into()), Some(other.clone())), other);
        // SHELL 指向不存在的程式時也改用登入殼層。
        assert_eq!(
            pick_shell(
                Some("/nonexistent/tap-code-shell".into()),
                Some(other.clone())
            ),
            other
        );
        assert_eq!(pick_shell(None, None), "/bin/sh");
        // 終端那一個 Agent 照這個規則挑，找得到程式。
        let fixture = fixture();
        assert!(fixture.manager.agent("shell").unwrap().available);
    }

    #[test]
    fn the_interrupt_key_follows_the_cli_and_is_pressed_only_mid_turn() {
        // 照 CLI 外掛的中斷鍵：Claude Code、Codex 是 Esc，終端是 Ctrl+C。
        assert_eq!(interrupt_bytes(defs::Interrupt::Escape), [0x1b]);
        assert_eq!(interrupt_bytes(defs::Interrupt::Control), [0x03]);
        for agent in ["claude", "codex"] {
            assert_eq!(
                interrupt_bytes(defs::interrupt_of(agent, &[])),
                [0x1b],
                "{agent}"
            );
        }
        assert_eq!(interrupt_bytes(defs::interrupt_of("shell", &[])), [0x03]);
        // 只在正在做這一輪、停下來等你時按：空著時連按兩次 Ctrl+C 會讓 CLI 退出。
        assert!(interrupts(CliState::Busy));
        assert!(interrupts(CliState::Waiting));
        for state in [CliState::Idle, CliState::Background, CliState::Unknown] {
            assert!(!interrupts(state), "{state:?}");
        }
    }

    #[test]
    fn task_tools_settings_are_persisted_per_agent_and_change_the_launch_fingerprint() {
        let fixture = fixture();
        for id in ["codex", "claude"] {
            assert_eq!(fixture.manager.agent_task_tools(id), Some(false));
        }
        // Antigravity 的 update_steps 本來就有；終端沒有任務清單。
        assert_eq!(fixture.manager.agent_task_tools("agy"), None);
        assert_eq!(fixture.manager.agent_task_tools("shell"), None);
        assert!(fixture.manager.set_task_tools("agy", true).is_err());

        let profiles = fixture.manager.profiles("codex").unwrap();
        let profile = profiles.pick(None);
        let before = fixture
            .manager
            .launch_fingerprint("codex", "codex", profile)
            .unwrap();
        assert_eq!(
            fixture
                .manager
                .set_task_tools("codex", true)
                .unwrap()
                .task_tools,
            Some(true)
        );
        assert_eq!(
            fixture
                .store
                .setting(&agents::task_tools_key("codex"))
                .unwrap()
                .as_deref(),
            Some("true")
        );
        assert_eq!(fixture.manager.agent_task_tools("claude"), Some(false));
        // 打開後指紋不同（正在跑的會話要重新連接才生效）；關回去跟從沒打開過一樣。
        let on = fixture
            .manager
            .launch_fingerprint("codex", "codex", profile)
            .unwrap();
        assert_ne!(on, before);
        fixture.manager.set_task_tools("codex", false).unwrap();
        assert_eq!(
            fixture
                .manager
                .launch_fingerprint("codex", "codex", profile)
                .unwrap(),
            before
        );
    }

    #[test]
    fn non_tui_settings_are_persisted_per_agent() {
        let fixture = fixture();
        for id in ["codex", "claude", "agy"] {
            assert_eq!(fixture.manager.agent_no_tui(id), Some(true));
        }
        assert_eq!(
            fixture.manager.set_no_tui("codex", false).unwrap().no_tui,
            Some(false)
        );
        assert_eq!(
            fixture
                .store
                .setting(&agents::no_tui_key("codex"))
                .unwrap()
                .as_deref(),
            Some("false")
        );
        assert_eq!(fixture.manager.agent_no_tui("claude"), Some(true));
        assert_eq!(fixture.manager.agent_no_tui("agy"), Some(true));
        assert_eq!(
            fixture.manager.set_no_tui("codex", true).unwrap().no_tui,
            Some(true)
        );
        assert_eq!(fixture.manager.agent_no_tui("shell"), None);
        assert!(fixture.manager.set_no_tui("shell", true).is_err());
    }

    fn session(fixture: &Fixture, agent: &str, binding: Option<&str>) -> SessionInfo {
        let info = SessionInfo {
            context_window: None,
            directory: None,
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            hibernated: false,
            team_id: None,
            team_name: None,
            member_name: None,
            owner_backend_id: None,
            owner_project_id: None,
            pool_share_id: None,
            pool_replica_id: None,
            id: Uuid::new_v4().to_string(),
            project_id: fixture.project_id.clone(),
            title: "测试".into(),
            agent: agent.into(),
            executable: agent.into(),
            args: vec![],
            created_at: 1_767_225_600_000,
            status: "exited".into(),
            exit_code: Some(0),
            terminal_title: None,
            agent_session_id: binding.map(String::from),
            replaces: None,
            worktree: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
        };
        fixture.store.save_session(&info).unwrap();
        info
    }

    fn write_transcript(fixture: &Fixture, id: &str, prompt: &str) {
        let directory = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.project_path));
        fs::create_dir_all(&directory).unwrap();
        let line = json!({"type":"user","uuid":"u1","timestamp":"2026-01-01T00:00:05Z","cwd":fixture.project_path,"message":{"content":prompt}});
        fs::write(directory.join(format!("{id}.jsonl")), format!("{line}\n")).unwrap();
    }

    fn reason(fixture: &Fixture, id: &str) -> Option<&'static str> {
        let page = fixture
            .manager
            .transcript(id, Window::Tail)
            .unwrap()
            .unwrap();
        assert!(!page.available);
        page.reason
    }

    #[test]
    fn leftovers_are_reaped_only_after_the_session_has_ended_for_a_while() {
        use std::time::Duration;
        let ask = |status: Option<&str>| {
            let status = status.map(str::to_string);
            move || status
        };
        // 這個後端看著結束的：滿 `REAP_AFTER` 才收，不必再查資料庫（刪掉的會話也查不到）。
        assert!(!reap_due(Some(Duration::from_secs(3)), || unreachable!()));
        assert!(reap_due(
            Some(crate::resources::REAP_AFTER),
            || unreachable!()
        ));
        // 之前就結束的照資料庫：已結束、重啟停掉的收；執行中的（還沒接回來）與不認得的（別的
        // Tap-Code 開的）不收。
        assert!(reap_due(None, ask(Some("exited"))));
        assert!(reap_due(None, ask(Some("interrupted"))));
        assert!(!reap_due(None, ask(Some("running"))));
        assert!(!reap_due(None, ask(None)));
        // 下一次收：等最早結束、還沒滿時間的那一個（多 50 毫秒）；都滿了就沒有要等的。
        let after = crate::resources::REAP_AFTER;
        let since = [Duration::from_secs(4), Duration::from_secs(7), after * 3];
        assert_eq!(
            next_reap(since.into_iter()),
            Some(after - Duration::from_secs(7) + Duration::from_millis(50))
        );
        assert_eq!(next_reap([after * 2].into_iter()), None);
        assert_eq!(next_reap(std::iter::empty()), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn ended_sessions_are_marked_for_reaping_and_release_their_output() {
        let fixture = fixture();
        let wait = |mut done: Box<dyn FnMut() -> bool + '_>| {
            (0..200).any(|_| {
                std::thread::sleep(std::time::Duration::from_millis(25));
                done()
            })
        };
        let shell = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let runtime = fixture.manager.find(&shell.id).unwrap();
        let printed = |runtime: &Runtime| {
            runtime
                .journal
                .lock()
                .unwrap()
                .after(0)
                .frames
                .iter()
                .any(|frame| String::from_utf8_lossy(&frame.data).contains("marker-42"))
        };
        assert!(wait(Box::new(
            || runtime.journal.lock().unwrap().latest() > 0
        )));
        runtime.write(b"echo marker-$((40+2))\r").unwrap();
        assert!(wait(Box::new(|| printed(&runtime))));
        assert!(runtime.journal.lock().unwrap().memory_bytes() > 0);
        fixture.manager.terminate(&shell.id).unwrap();
        // 結束的會話記著時間（之後收掉它留下的程式）；輸出不再留在記憶體，從檔案讀出來的照樣在。
        assert!(wait(Box::new(|| fixture
            .manager
            .ended
            .lock()
            .unwrap()
            .contains_key(&shell.id))));
        assert_eq!(runtime.info.lock().unwrap().status, "exited");
        assert_eq!(runtime.journal.lock().unwrap().memory_bytes(), 0);
        assert!(printed(&runtime));
        // 從資料庫打開（另一台裝置連上來）也一樣：不讀進記憶體，要送時才讀。
        fixture.manager.live.lock().unwrap().remove(&shell.id);
        let reopened = fixture.manager.find(&shell.id).unwrap();
        assert_eq!(reopened.journal.lock().unwrap().memory_bytes(), 0);
        assert!(printed(&reopened));
    }

    #[test]
    fn watch_targets_cover_the_record_and_its_subagents() {
        let fixture = fixture();
        let bound = session(&fixture, "claude", Some(BOUND));
        let manager = &fixture.manager;
        // 還沒有紀錄檔：盯它會出現的位置（目錄還不存在時盯上層，等它建立）。
        let expected = manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.project_path))
            .join(format!("{BOUND}.jsonl"));
        let targets = manager.watch_targets(&bound.id, &[]).unwrap();
        assert!(targets.files.contains(&expected));
        assert!(!targets.dirs.is_empty());
        write_transcript(&fixture, BOUND, "修复登录");
        let targets = manager.watch_targets(&bound.id, &[]).unwrap();
        assert!(targets.files.contains(&expected));
        // 子代理的目錄還沒有：盯紀錄檔所在的目錄等它出現。
        assert!(targets
            .dirs
            .contains(&expected.parent().unwrap().to_path_buf()));
        let folder = crate::harness::claude::subagents::folder(&expected);
        fs::create_dir_all(&folder).unwrap();
        let targets = manager.watch_targets(&bound.id, &[]).unwrap();
        assert_eq!(targets.folders, std::slice::from_ref(&folder));
        assert_eq!(
            manager.subagent_targets(&bound.id, "abc").unwrap().files,
            [folder.join("agent-abc.jsonl")]
        );
        assert!(manager.subagent_targets(&bound.id, "../x").is_none());
        // 不是 Claude Code、Codex 的會話、不存在的會話不用盯。
        assert!(manager
            .watch_targets(&session(&fixture, "shell", None).id, &[])
            .is_none());
        assert!(manager
            .watch_targets(&Uuid::new_v4().to_string(), &[])
            .is_none());
    }

    #[test]
    fn transcript_with_observes_and_attaches_message_origin_and_preface_end_to_end() {
        use crate::message_origin::{OriginSource, PrefaceKind, QueuedOrigin, TapCodeKind};

        let fixture = fixture();
        let bound = session(&fixture, "claude", Some(BOUND));
        let path = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.project_path))
            .join(format!("{BOUND}.jsonl"));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "").unwrap();

        let t0 = now();
        let preface = "【Tap-Code 团队说明】统筹说明\n\n以下是用户的消息：";
        let user_body = "请排查日志接口";
        let combined = format!("{preface}\n{user_body}");
        let fake_notice_by_user = "【Tap-Code 团队通知】这是用户自己输入的标题";
        let tap_notice = "【Tap-Code 团队通知】成员有新的进展（由 Tap-Code 自动发送，不是用户的消息）：\n1. 已完成";

        // 1. 記錄三筆送訊（帶前言的使用者訊息、使用者自打「【Tap-Code」、Tap-Code 團隊通知）；
        //    並故意不預先呼叫 observe，驗證 transcript_with 讀取時自動就地配對並附掛。
        let record_send = |offset_ms: u64, text: &str, meta: QueuedOrigin| {
            let baseline = crate::teams::replies::eof_cursor(&path).unwrap();
            let id = crate::message_origin::begin_raw(
                &fixture.store,
                &bound.id,
                Some(BOUND),
                None,
                text,
                &meta,
                Some(baseline),
                t0 + offset_ms,
            )
            .unwrap();
            crate::message_origin::finish(&fixture.store, &id, t0 + offset_ms + 5, None).unwrap();
        };

        let write_claude_user = |uuid: &str, ts: &str, content: &str| {
            let line = json!({
                "type": "user",
                "uuid": uuid,
                "timestamp": ts,
                "message": { "role": "user", "content": content }
            });
            let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
            writeln!(file, "{line}").unwrap();
        };

        // 寫出時間需 >= t0：使用未來偏移 1 秒起（ISO 8601 UTC）。
        let iso = |ms: u64| {
            let secs = (ms / 1000) as i64;
            let millis = ms % 1000;
            // 簡易格式化：以 Unix epoch 算 UTC 時間。
            let days = secs.div_euclid(86_400);
            let rem = secs.rem_euclid(86_400);
            let (h, m, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
            // Howard Hinnant civil_from_days
            let z = days + 719_468;
            let era = z.div_euclid(146_097);
            let doe = z.rem_euclid(146_097) as u64;
            let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
            let y = yoe as i64 + era * 400;
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
            let mp = (5 * doy + 2) / 153;
            let d = doy - (153 * mp + 2) / 5 + 1;
            let mo = if mp < 10 { mp + 3 } else { mp - 9 };
            let y = if mo <= 2 { y + 1 } else { y };
            format!("{y:04}-{mo:02}-{d:02}T{h:02}:{m:02}:{s:02}.{millis:03}Z")
        };

        record_send(
            0,
            &combined,
            QueuedOrigin::user_with_preface(
                vec![PrefaceKind::Briefing],
                preface.into(),
                user_body.into(),
            ),
        );
        // 模擬 CLI 將前言＋正文包進 <pasted_content>。
        write_claude_user(
            "u-prefaced",
            &iso(t0 + 100),
            &format!("<pasted_content id=\"1a2b\">\n{combined}\n</pasted_content id=\"1a2b\">"),
        );

        record_send(200, fake_notice_by_user, QueuedOrigin::user());
        write_claude_user("u-typed-head", &iso(t0 + 300), fake_notice_by_user);

        record_send(400, tap_notice, QueuedOrigin::tapcode(TapCodeKind::Notice));
        write_claude_user("u-tap-notice", &iso(t0 + 500), tap_notice);

        // 第 4 則：終端直接輸入（未經 Tap-Code 送出）。
        write_claude_user("u-terminal", &iso(t0 + 700), "终端手打的消息");

        let page = fixture
            .manager
            .transcript_with(&bound.id, Window::Tail, 0, 0, None)
            .unwrap()
            .unwrap();
        assert_eq!(page.parser, fixture.manager.parser_mark("claude"));
        assert_eq!(page.events.len(), 4);

        // 驗證第 1 則：user + preface（含 bodyStart 與乾淨 body）。
        match &page.events[0] {
            transcript::Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("prefaced user origin");
                assert_eq!(origin.source, OriginSource::User);
                assert!(origin.kind.is_none());
                let p = origin.preface.as_ref().expect("preface");
                assert_eq!(p.kinds, vec![PrefaceKind::Briefing]);
                assert_eq!(p.body, user_body);
                assert!(p.body_start.is_some());
            }
            other => panic!("unexpected: {other:?}"),
        }
        // 驗證第 2 則：使用者自打「【Tap-Code 团队通知】」標成 user 且無 kind / preface。
        match &page.events[1] {
            transcript::Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("typed header origin");
                assert_eq!(origin.source, OriginSource::User);
                assert!(origin.kind.is_none());
                assert!(origin.preface.is_none());
            }
            other => panic!("unexpected: {other:?}"),
        }
        // 驗證第 3 則：Tap-Code 團隊通知標成 tapcode + notice。
        match &page.events[2] {
            transcript::Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("tapcode notice origin");
                assert_eq!(origin.source, OriginSource::Tapcode);
                assert_eq!(origin.kind, Some(TapCodeKind::Notice));
            }
            other => panic!("unexpected: {other:?}"),
        }
        // 驗證第 4 則：終端手打無 origin，JSON 序列化不帶 origin 鍵。
        match &page.events[3] {
            transcript::Event::User { origin, .. } => {
                assert!(origin.is_none());
                let raw = serde_json::to_value(&page.events[3]).unwrap();
                assert!(raw.get("origin").is_none());
            }
            other => panic!("unexpected: {other:?}"),
        }

        // 驗證增量讀取（After(cursor)）剛落盤的新事件在「先讀頁再配對」下首次即帶 origin。
        let cursor = page.cursor;
        let late_msg = "【Tap-Code 团队通知】增量推送刚落盘的消息";
        record_send(900, late_msg, QueuedOrigin::tapcode(TapCodeKind::Notice));
        write_claude_user("u-late-push", &iso(t0 + 950), late_msg);
        let inc = fixture
            .manager
            .transcript_with(&bound.id, Window::After(cursor), 0, 0, None)
            .unwrap()
            .unwrap();
        assert_eq!(inc.events.len(), 1);
        match &inc.events[0] {
            transcript::Event::User { origin, .. } => {
                let origin = origin
                    .as_ref()
                    .expect("incremental push must carry origin on first read");
                assert_eq!(origin.source, OriginSource::Tapcode);
                assert_eq!(origin.kind, Some(TapCodeKind::Notice));
            }
            other => panic!("unexpected incremental event: {other:?}"),
        }

        // 驗證移除專案時一併清空該專案下所有會話的 session_message_origins（含前言正文）。
        fixture.manager.remove_project(&fixture.project_id).unwrap();
        let left: i64 = fixture
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM session_message_origins WHERE session_id=?1 OR conversation_id=?2",
                rusqlite::params![bound.id, BOUND],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(left, 0, "移除專案後應清光其會話的訊息來源與前言正文");
    }

    #[test]
    fn two_viewers_concurrently_reading_incremental_transcript_both_get_origin() {
        use crate::message_origin::{OriginSource, QueuedOrigin, TapCodeKind};
        use std::sync::{Arc, Barrier};

        let fixture = fixture();
        let bound = session(&fixture, "claude", Some(BOUND));
        let path = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.project_path))
            .join(format!("{BOUND}.jsonl"));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "").unwrap();

        let iso = |ms: u64| {
            let secs = (ms / 1000) as i64;
            let millis = ms % 1000;
            let days = secs.div_euclid(86_400);
            let rem = secs.rem_euclid(86_400);
            let (h, m, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
            let z = days + 719_468;
            let era = z.div_euclid(146_097);
            let doe = z.rem_euclid(146_097) as u64;
            let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
            let y = yoe as i64 + era * 400;
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
            let mp = (5 * doy + 2) / 153;
            let d = doy - (153 * mp + 2) / 5 + 1;
            let mo = if mp < 10 { mp + 3 } else { mp - 9 };
            let y = if mo <= 2 { y + 1 } else { y };
            format!("{y:04}-{mo:02}-{d:02}T{h:02}:{m:02}:{s:02}.{millis:03}Z")
        };

        let manager = Arc::new(fixture.manager);
        let t0 = now();
        let mut cursor = 0u64;

        // 連續 50 輪模擬兩個裝置（兩條執行緒）同時對同一則剛落盤的新事件執行增量讀取，兩邊都必須首次就帶 origin。
        for round in 0..50u64 {
            let text = format!("【Tap-Code 团队通知】双端并发首推测试第 {round} 轮");
            let baseline = crate::teams::replies::eof_cursor(&path).unwrap();
            let rec_id = crate::message_origin::begin_raw(
                &fixture.store,
                &bound.id,
                Some(BOUND),
                None,
                &text,
                &QueuedOrigin::tapcode(TapCodeKind::Notice),
                Some(baseline),
                t0 + round * 100,
            )
            .unwrap();
            crate::message_origin::finish(&fixture.store, &rec_id, t0 + round * 100 + 2, None)
                .unwrap();

            let line = json!({
                "type": "user",
                "uuid": format!("u-conc-{round}"),
                "timestamp": iso(t0 + round * 100 + 10),
                "message": { "role": "user", "content": text }
            });
            let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
            writeln!(file, "{line}").unwrap();
            drop(file);

            let barrier = Arc::new(Barrier::new(2));
            let m1 = Arc::clone(&manager);
            let m2 = Arc::clone(&manager);
            let sid1 = bound.id.clone();
            let sid2 = bound.id.clone();
            let b1 = Arc::clone(&barrier);
            let b2 = Arc::clone(&barrier);
            let window = Window::After(cursor);

            let h1 = std::thread::spawn(move || {
                b1.wait();
                m1.transcript_with(&sid1, window, 0, 0, None)
                    .unwrap()
                    .unwrap()
            });
            let h2 = std::thread::spawn(move || {
                b2.wait();
                m2.transcript_with(&sid2, window, 0, 0, None)
                    .unwrap()
                    .unwrap()
            });
            let p1 = h1.join().unwrap();
            let p2 = h2.join().unwrap();
            cursor = p1.cursor;

            for (label, page) in [("viewer-1", &p1), ("viewer-2", &p2)] {
                assert_eq!(page.events.len(), 1, "round {round} {label}");
                match &page.events[0] {
                    transcript::Event::User { origin, .. } => {
                        let origin = origin
                            .as_ref()
                            .unwrap_or_else(|| panic!("round {round} {label} 首推不應漏帶 origin"));
                        assert_eq!(origin.source, OriginSource::Tapcode);
                        assert_eq!(origin.kind, Some(TapCodeKind::Notice));
                    }
                    other => panic!("unexpected event in round {round} {label}: {other:?}"),
                }
            }
        }
    }

    #[test]
    fn child_media_anchors_are_local_to_the_record() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let session = session(&fixture, "claude", Some(BOUND));
        write_transcript(&fixture, BOUND, "图片");
        let (_, parent) = manager.record(&session.id).unwrap();
        let folder = crate::harness::claude::subagents::folder(&parent);
        fs::create_dir_all(&folder).unwrap();
        let child = folder.join("agent-child.jsonl");
        for (path, encoded) in [(&parent, "YQ=="), (&child, "Yg==")] {
            let entry = json!({"type":"user","uuid":"shared","message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":encoded}}]}});
            fs::write(path, format!("{entry}\n")).unwrap();
        }
        for (agent, expected) in [(None, b'a'), (Some("child"), b'b')] {
            let (harness, path) = manager.media_record(&session.id, agent).unwrap();
            let image = harness
                .image(
                    &path,
                    &crate::harness::ImageRequest {
                        anchor: "shared",
                        index: 0,
                        tool: None,
                        src: None,
                        project: None,
                    },
                )
                .unwrap();
            assert_eq!(image.bytes, [expected]);
        }
        assert!(manager.media_record(&session.id, Some("missing")).is_none());
        assert!(manager
            .media_record(&session.id, Some("../child"))
            .is_none());
    }

    #[test]
    fn stored_sessions_read_only_their_exact_binding() {
        let fixture = fixture();
        let bound = session(&fixture, "claude", Some(BOUND));
        write_transcript(&fixture, BOUND, "修复登录");
        let page = fixture
            .manager
            .transcript(&bound.id, Window::Tail)
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::to_value(&page).unwrap(),
            json!({
                "parser":fixture.manager.parser_mark("claude"),"available":true,"agentSessionId":BOUND,"start":0,"cursor":page.size,"size":page.size,"more":false,"roundsBefore":0,
                "events":[{"kind":"user","uuid":"u1","at":1_767_225_605_000u64,"text":"修复登录"}]
            })
        );
        let page = fixture
            .manager
            .transcript(&bound.id, Window::After(page.cursor))
            .unwrap()
            .unwrap();
        assert!(page.events.is_empty() && page.available);

        assert_eq!(
            reason(&fixture, &session(&fixture, "shell", None).id),
            Some("unsupported")
        );
        // 沒有精確綁定時不猜測：即使專案目錄裡有時間相近的逐字稿。
        write_transcript(&fixture, CLEARED, "别的对话");
        assert_eq!(
            reason(&fixture, &session(&fixture, "claude", None).id),
            Some("unbound")
        );
        let missing = session(
            &fixture,
            "claude",
            Some("11111111-2222-4333-8444-555555555555"),
        );
        let page = fixture
            .manager
            .transcript(&missing.id, Window::Tail)
            .unwrap()
            .unwrap();
        assert_eq!((page.available, page.reason), (false, Some("missing")));
        assert_eq!(
            page.agent_session_id.as_deref(),
            Some("11111111-2222-4333-8444-555555555555")
        );
        assert!(fixture
            .manager
            .transcript(&Uuid::new_v4().to_string(), Window::Tail)
            .unwrap()
            .is_none());
        assert!(fixture
            .manager
            .transcript("../etc", Window::Tail)
            .unwrap()
            .is_none());
    }

    /// 寫進去的位元組照順序記下來（測試輸入會不會交錯）。
    #[derive(Clone, Default)]
    struct Captured(Arc<Mutex<Vec<u8>>>);

    impl Write for Captured {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    /// 一個在跑的會話：寫進去的都記在 `captured`，輸入權在 `"me"`。
    fn writable(fixture: &Fixture, captured: &Captured) -> Arc<Runtime> {
        live(fixture, captured, None, 0)
    }

    #[test]
    fn a_session_list_waiting_for_approval_does_not_block_input_or_other_connections() {
        use std::{sync::mpsc, time::Duration};

        let fixture = fixture();
        let manager = &fixture.manager;
        let runtime = writable(&fixture, &Captured::default());
        let id = runtime.info.lock().unwrap().id.clone();
        manager.live.lock().unwrap().insert(id, runtime.clone());
        let approval = runtime.approvals.lock().unwrap();
        std::thread::scope(|scope| {
            let (started, ready) = mpsc::sync_channel(0);
            let (finished, result) = mpsc::channel();
            scope.spawn(move || {
                started.send(()).unwrap();
                finished.send(manager.list().unwrap()).unwrap();
            });
            ready.recv().unwrap();
            assert!(matches!(
                result.recv_timeout(Duration::from_millis(150)),
                Err(mpsc::RecvTimeoutError::Timeout)
            ));
            // 先放掉刻意保留的審批鎖再斷言，舊版也能結束測試，不把測試程序卡住。
            let registry_available = manager.live.try_lock().is_ok();
            let queue_available = runtime.queue.try_lock().is_ok();
            drop(approval);
            assert_eq!(
                result.recv_timeout(Duration::from_secs(5)).unwrap().len(),
                1
            );
            assert!(queue_available, "等候審批時不得扣住輸入佇列");
            assert!(registry_available, "等候單一會話時不得扣住全域會話清單");
        });
    }

    /// 同上，程序是 `pid`、在 `started` 啟動（讀程序登記、看啟動畫面的測試用）。
    fn live(
        fixture: &Fixture,
        captured: &Captured,
        pid: Option<u32>,
        started: u64,
    ) -> Arc<Runtime> {
        let mut info = session(fixture, "claude", Some(BOUND));
        info.status = "running".into();
        let journal = Journal::open(&fixture.manager.root.join(&info.id), 1024, 4096).unwrap();
        let (events, _) = broadcast::channel(1);
        Arc::new(Runtime {
            info: Mutex::new(info),
            journal: Mutex::new(journal),
            controller: Mutex::new(Some("me".into())),
            events,
            disk_error: Mutex::new(None),
            activity: Mutex::new(Activity::default()),
            revision: AtomicU64::new(1),
            pulse: AtomicU64::new(0),
            attendees: Mutex::default(),
            output_at: AtomicU64::new(0),
            resized_at: AtomicU64::new(0),
            size: Mutex::new((80, 28)),
            pid,
            profile_dir: None,
            guard_root: None,
            guard_version: None,
            name: Mutex::new(None),
            topic: Mutex::new(None),
            review: Mutex::new(None),
            ports: Mutex::new(Vec::new()),
            pinned: Mutex::new(None),
            hidden: Mutex::new(None),
            bracketed: AtomicBool::new(true),
            program: Mutex::new(None),
            registered: AtomicBool::new(false),
            saw_startup_prompt: AtomicBool::new(false),
            resumed: false,
            trust_launch_binding: AtomicBool::new(false),
            worked: AtomicBool::new(false),
            streak: Mutex::new(None),
            entered: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            started,
            sending: AtomicUsize::new(0),
            input_gate: Mutex::new(()),
            queue: Mutex::new(Queue::default()),
            cli: Mutex::new(None),
            cli_extra: Default::default(),
            step: Default::default(),
            ending: AtomicBool::new(false),
            reaped_exit: Default::default(),
            hibernating: AtomicBool::new(false),
            held: Mutex::new(None),
            held_ack: Default::default(),
            merge_after: AtomicU64::new(0),
            seen: Mutex::new(None),
            approvals: Mutex::new(Vec::new()),
            screen_approval: Mutex::new(Default::default()),
            question_cache: Default::default(),
            screen_record_source: fixture
                .manager
                .statusline_dir()
                .map(|dir| (fixture.manager.native.clone(), dir)),
            screen_cache: Mutex::new(Default::default()),
            last_screen_wait: Mutex::new(None),
            confirm_wait_since: AtomicU64::new(0),
            terminal_input_at: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            screen_leave_timeout_ms: AtomicU64::new(1_200),
            screen_quiet_ms: AtomicU64::new(100),
            shown: Mutex::new(Default::default()),
            hooks: Vec::new(),
            granted: Mutex::new(Vec::new()),
            reconnect: Mutex::new(Default::default()),
            input_at: AtomicU64::new(0),
            typing: AtomicBool::new(false),
            views: Mutex::new(HashMap::new()),
            owner: Mutex::new(None),
            writer: Mutex::new(Some(Box::new(captured.clone()))),
            master: Mutex::new(None),
            killer: Mutex::new(None),
        })
    }

    /// Claude Code 2.1.308 在沒信任過的資料夾裡啟動時畫的信任畫面（實際錄下來的，段落省略）。
    const TRUST_DIALOG: &[u8] = b"\x1b[2G\x1b[1mAccessing\x1b[12Gworkspace:\x1b[22m\r\r\n\r\r\n\x1b[2G\x1b[1m/work/app\x1b[22m\r\r\n\r\r\n\x1b[2G\x1b[38;5;153m\xe2\x9d\xaf\x1b[4GNo,\x1b[8Gexit\x1b[39m\r\r\n\x1b[4GYes,\x1b[9GI\x1b[11Gtrust\x1b[17Gthis\x1b[22Gfolder\r\r\n\r\r\n\x1b[2G\x1b[38;5;246mEnter\x1b[8Gto\x1b[11Gconfirm\x1b[19G\xc2\xb7\x1b[21GEsc\x1b[25Gto\x1b[28Gcancel\x1b[39m\r\r\n\x1b[1C\x1b[4A";
    /// 按一次「↓」之後重畫的那兩行（實際錄下來的）。
    const TRUST_DOWN: &[u8] = b"\x1b[1D\x1b[4B\r\x1b[1C\x1b[4A \x1b[4GNo, exit\r\x1b[1C\x1b[1B\x1b[38;5;153m\xe2\x9d\xaf\x1b[4GYes, I trust this folder\x1b[39m\r\r\n\r\n\r\n\x1b[1C\x1b[3A";

    #[test]
    fn a_cli_at_the_trust_dialog_waits_for_you_and_takes_no_messages() {
        // 照 Claude Code 2.1.308 實測：沒信任過的資料夾裡啟動（恢復對話也是）先問要不要信任，這時還沒有
        // 程序登記；貼進去的字被畫面吃掉，回車選中預設的「No, exit」，CLI 就結束了。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = live(&fixture, &captured, Some(424_244), 1);
        runtime
            .journal
            .lock()
            .unwrap()
            .append(TRUST_DIALOG)
            .unwrap();
        assert_eq!(
            fixture.manager.cli_view(&runtime),
            (
                CliState::Waiting,
                CliDetail {
                    prompt: Some(crate::startup::Prompt::Trust),
                    ..CliDetail::default()
                }
            )
        );
        assert!(runtime.observe_cli(CliState::Waiting, fixture.manager.cli_view(&runtime).1, 5));
        assert_eq!(runtime.snapshot()["cli"]["prompt"], "trust");
        // 頁面送來的訊息不貼進去（輸入框裡的字留著，見 stream.rs 的 startup_prompt）。
        let error = runtime.submit_from("me", "接着做", true).unwrap_err();
        assert_eq!(error.to_string(), STARTUP_PROMPT);
        assert!(captured.0.lock().unwrap().is_empty());

        // 在對話頁按「信任这个文件夹」：先按「↓」，等它重畫、游標停在「Yes, I trust this folder」才按回車。
        let redraw = {
            let runtime = Arc::clone(&runtime);
            let captured = captured.clone();
            std::thread::spawn(move || {
                while !captured.0.lock().unwrap().ends_with(b"\x1b[B") {
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                runtime.journal.lock().unwrap().append(TRUST_DOWN).unwrap();
            })
        };
        runtime
            .accept_startup(crate::startup::Prompt::Trust)
            .unwrap();
        redraw.join().unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b[B\r");

        // CLI 進到輸入畫面、寫下程序登記：照登記算，不再看啟動畫面，訊息照常送。
        let info = runtime.info.lock().unwrap().clone();
        let registry = fixture.manager.native.claude_dir.join("sessions");
        fs::create_dir_all(&registry).unwrap();
        let value = json!({"pid":424_244,"sessionId":BOUND,"startedAt":info.created_at,"status":"idle","statusUpdatedAt":info.created_at + 1});
        fs::write(registry.join("424244.json"), value.to_string()).unwrap();
        assert_eq!(
            fixture.manager.cli_view(&runtime),
            (CliState::Idle, CliDetail::default())
        );
        assert_eq!(runtime.startup_prompt(), None);
        assert!(runtime
            .accept_startup(crate::startup::Prompt::Trust)
            .is_err());
        // 過了啟動畫面的時間記下來：送訊息從這時起等它把恢復的對話重畫完（測試裡不真的等）。
        assert!(runtime.ready.load(Ordering::Relaxed) > 1);
        runtime.ready.store(1, Ordering::Relaxed);
        runtime.submit_from("me", "接着做", true).unwrap();
        assert!(captured.0.lock().unwrap().ends_with(b"\r"));
    }

    #[test]
    fn trusting_from_the_page_never_presses_enter_on_an_unconfirmed_option() {
        // 按了「↓」卻看不到游標停在「Yes, I trust this folder」（畫面不一樣、沒重畫）：不按回車，
        // 留給你在終端裡選。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = live(&fixture, &captured, Some(424_245), 1);
        runtime
            .journal
            .lock()
            .unwrap()
            .append(TRUST_DIALOG)
            .unwrap();
        let error = runtime
            .accept_startup(crate::startup::Prompt::Trust)
            .unwrap_err();
        assert!(error.to_string().contains("请在终端中选择"));
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b[B");
        // 不是信任畫面（別的啟動時的選擇）：什麼都不按。
        let other = live(&fixture, &Captured::default(), Some(424_246), 1);
        other
            .journal
            .lock()
            .unwrap()
            .append(b"New MCP server found in .mcp.json\r\n\xe2\x9d\xaf 1. Use this MCP server\r\n Enter to confirm \xc2\xb7 Esc to reject\r\n")
            .unwrap();
        assert_eq!(other.startup_prompt(), Some(crate::startup::Prompt::Choice));
        assert!(other.accept_startup(crate::startup::Prompt::Trust).is_err());
    }

    /// 會依收到的按鍵自動向會話回放寫入對應畫面的假終端（供完整代按流程測試使用）。
    struct ReactiveTerminal {
        runtime: std::sync::Weak<Runtime>,
        sent: Arc<Mutex<Vec<Vec<u8>>>>,
        on_write: Box<dyn Fn(&[u8], &Runtime) + Send>,
    }

    impl Write for ReactiveTerminal {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            self.sent.lock().unwrap().push(data.to_vec());
            if let Some(rt) = self.runtime.upgrade() {
                (self.on_write)(data, &rt);
            }
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    fn append_screen_bytes(runtime: &Runtime, bytes: &[u8]) {
        let mut journal = runtime.journal.lock().unwrap();
        for chunk in bytes.chunks(2048) {
            journal.append(chunk).unwrap();
        }
        drop(journal);
        runtime.output_at.store(now(), Ordering::Relaxed);
    }

    fn install_reactive(
        runtime: &Arc<Runtime>,
        on_write: impl Fn(&[u8], &Runtime) + Send + 'static,
    ) -> Arc<Mutex<Vec<Vec<u8>>>> {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let writer = ReactiveTerminal {
            runtime: Arc::downgrade(runtime),
            sent: Arc::clone(&sent),
            on_write: Box::new(on_write),
        };
        *runtime.writer.lock().unwrap() = Some(Box::new(writer));
        sent
    }

    fn agy_live(fixture: &Fixture, captured: &Captured, pid: u32) -> Arc<Runtime> {
        let runtime = live(fixture, captured, Some(pid), 1);
        runtime.info.lock().unwrap().agent = "agy".into();
        *runtime.size.lock().unwrap() = (120, 36);
        let id = runtime.info.lock().unwrap().id.clone();
        // 實錄樣本可達數 KB 且連續重畫，測試用較大的回放緩衝（與正式 8 MB 行為一致）。
        *runtime.journal.lock().unwrap() =
            Journal::open(&fixture.manager.root.join(&id), 32 * 1024, 128 * 1024).unwrap();
        runtime
    }

    #[test]
    fn reviewing_unreadable_notification_uses_runtime_detail() {
        let (f, rt) = reviewing_runtime();
        append_screen_bytes(&rt, b"partial redraw");
        let (state, detail) = f.manager.cli_view(&rt);
        assert_eq!(state, CliState::Waiting);
        rt.observe_cli(state, detail, now());
        crate::push::tests::check_waiting_bell(&rt, "已生成文件，请在终端中查看");
        for agent in ["claude", "codex"] {
            rt.info.lock().unwrap().agent = agent.into();
            rt.observe_cli(CliState::Waiting, Default::default(), now());
            crate::push::tests::check_waiting_bell(&rt, "在等你回应");
        }
    }

    fn reviewing_runtime() -> (Fixture, Arc<Runtime>) {
        let mut f = fixture();
        let root = f._directory.path();
        f.manager.native = Arc::new(
            Native::new(root.join("claude"), root.join("codex")).with_agy_dir(root.join("agy")),
        );
        let rt = agy_live(&f, &Captured::default(), 424_302);
        *rt.size.lock().unwrap() = (174, 60);
        let id = rt.info.lock().unwrap().id.clone();
        *rt.journal.lock().unwrap() =
            Journal::open(&f.manager.root.join(&id), 1024 * 1024, 8 * 1024 * 1024).unwrap();
        let dir = f.manager.statusline_dir().unwrap();
        fs::create_dir_all(&dir).unwrap();
        let line = json!({
            "product": "antigravity", "at": now(),
            "agent_state": "reviewing", "conversation_id": BOUND,
        });
        fs::write(dir.join(format!("{id}.json")), line.to_string()).unwrap();
        (f, rt)
    }

    fn reconstructed_review() -> (Fixture, Arc<Runtime>) {
        let (f, rt) = reviewing_runtime();
        let initial = concat!(
            "\x1b[54;1H1. First point\r\n2. Second point\r\n",
            "             6 artifacts · /artifact to review\r\n",
            "────────────────────────────────────────────────────────────\r\n> \r\n",
            "────────────────────────────────────────────────────────────\r\n",
            "? for shortcuts                      auto · Test model · high"
        );
        append_screen_bytes(&rt, initial.as_bytes());
        let row = format!("\x1b[2;1H{}", "x".repeat(144));
        for _ in 0..1100 {
            append_screen_bytes(&rt, row.as_bytes());
        }
        rt.output_at.store(now() - 1001, Ordering::Relaxed);
        assert_eq!(f.manager.cli_view(&rt).0, CliState::Idle);
        assert_eq!(rt.screen_cache.lock().unwrap().full_replays, 1);
        (f, rt)
    }

    #[test]
    fn reconstructed_review_stays_idle_across_titles_and_timers() {
        use crate::push::{Facts, Notice, Tracker};
        let (f, rt) = reconstructed_review();
        let mut tracker = Tracker::default();
        let mut facts = Facts {
            running: true,
            cli: CliState::Busy,
            queued: false,
            attention: None,
        };
        assert_eq!(tracker.observe(&facts, 1000), None);
        facts.cli = f.manager.cli_view(&rt).0;
        assert_eq!(tracker.observe(&facts, 2000), None);
        assert_eq!(
            tracker.observe(&facts, 3000),
            Some(Notice::Finished { detail: None })
        );
        for cycle in 0..4 {
            append_screen_bytes(
                &rt,
                format!("\x1b]0;title {cycle}\x07\x1b[3;1Htimer {cycle}").as_bytes(),
            );
            for tick in 0..3 {
                rt.output_at.store(
                    if tick == 0 { u64::MAX } else { now() - 1001 },
                    Ordering::Relaxed,
                );
                facts.cli = f.manager.cli_view(&rt).0;
                assert_eq!(facts.cli, CliState::Idle);
                assert_eq!(
                    tracker.observe(&facts, 4000 + cycle * 3000 + tick * 1000),
                    None
                );
            }
        }
        // 全程增量餵入保留的畫面，未退回 64 KiB 檔尾或重做完整重建。
        assert_eq!(rt.screen_cache.lock().unwrap().full_replays, 1);
    }

    #[test]
    fn reconstructed_review_immediately_recognizes_menu() {
        let (f, rt) = reconstructed_review();
        append_screen_bytes(
            &rt,
            "\x1b[2J\x1b[HArtifact Review\r\n> 1. Open\r\n  2. Back\r\n  ↑/↓ Navigate".as_bytes(),
        );
        rt.output_at.store(u64::MAX, Ordering::Relaxed);
        let state = f.manager.cli_view(&rt).0;
        assert_eq!(state, CliState::Waiting);
        assert!(!state.takes_input());
        assert!(rt.screen_wait().unwrap().choices.is_some());
        assert_eq!(rt.screen_cache.lock().unwrap().full_replays, 1);
    }

    #[test]
    fn reconstructed_review_publishes_choices_without_new_output() {
        let (f, rt) = reviewing_runtime();
        append_screen_bytes(
            &rt,
            "\x1b[57;1HArtifact Review\r\n> 1. Open\r\n  2. Back\r\n  ↑/↓ Navigate".as_bytes(),
        );
        for _ in 0..1800 {
            append_screen_bytes(&rt, b"\x1b[2;1Hshort repaint\r\n");
        }
        rt.output_at.store(u64::MAX, Ordering::Relaxed);
        let (state, detail) = f.manager.cli_view(&rt);
        assert_eq!(state, CliState::Waiting);
        rt.observe_cli(state, detail, now());
        let mut events = rt.events.subscribe();
        let before = rt.screen_message();
        let rev_before = rt.revision.load(Ordering::Relaxed);
        assert!(before["screen"]["choices"].is_null());

        // 停筆滿 1 秒後，async 讀取路徑（screen_message / snapshot）不得觸發完整重建。
        rt.output_at.store(now() - 1001, Ordering::Relaxed);
        assert_eq!(rt.screen_message(), before);
        assert_eq!(
            rt.snapshot()["cli"]["screen"]["generation"],
            before["screen"]["generation"]
        );
        assert_eq!(rt.screen_cache.lock().unwrap().full_replays, 0);

        // 阻塞的狀態判讀觸發重建後，主動送出 Event::Screen 並更新修訂號。
        assert_eq!(f.manager.cli_view(&rt).0, CliState::Waiting);
        assert!(matches!(events.try_recv(), Ok(Event::Screen)));
        assert!(rt.revision.load(Ordering::Relaxed) > rev_before);
        let after = rt.screen_message();
        assert_eq!(
            after["screen"]["choices"]["options"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        assert_ne!(
            before["screen"]["generation"],
            after["screen"]["generation"]
        );
        assert_eq!(f.manager.cli_view(&rt).0, CliState::Waiting);
        assert!(events.try_recv().is_err());
    }

    #[test]
    fn cached_screen_readers_never_block_while_rebuilding_and_drop_rebuilt_on_resize_or_burst() {
        let (f, rt) = reconstructed_review();
        let (state, detail) = (CliState::Waiting, CliDetail::default());
        rt.observe_cli(state, detail, now());
        let cached_msg = rt.screen_message();
        let cached_shown = rt.screen_wait_shown();
        assert!(cached_shown.is_some());

        // 模擬阻塞執行緒正持有 screen_cache 鎖進行完整重建：async 路徑透過 try_lock 立即沿用上次快取，不阻塞。
        {
            let _busy = rt.screen_cache.lock().unwrap();
            assert_eq!(rt.screen_message(), cached_msg);
            assert_eq!(rt.screen_wait_shown(), cached_shown);
            assert_eq!(
                rt.snapshot()["cli"]["screen"]["generation"],
                cached_msg["screen"]["generation"]
            );
        }

        // 單次新輸出超過 64 KiB 時丟棄增量畫面，退回檔尾路徑。
        let burst = vec![b'y'; 70 * 1024];
        append_screen_bytes(&rt, &burst);
        rt.output_at.store(u64::MAX, Ordering::Relaxed);
        let _ = f.manager.cli_view(&rt);
        assert!(rt.screen_cache.lock().unwrap().rebuilt.is_none());

        // 停筆重新建立增量畫面後，視窗尺寸改變也會立即丟棄舊畫面（停筆滿一秒才以新尺寸重建）。
        rt.output_at.store(now() - 1001, Ordering::Relaxed);
        let _ = f.manager.cli_view(&rt);
        assert!(rt.screen_cache.lock().unwrap().rebuilt.is_some());
        rt.output_at.store(u64::MAX, Ordering::Relaxed);
        *rt.size.lock().unwrap() = (120, 40);
        let _ = f.manager.cli_view(&rt);
        assert!(rt.screen_cache.lock().unwrap().rebuilt.is_none());
    }

    fn check_reviewing_long_redraw(frame: &[u8], count: usize) {
        use crate::push::{Facts, Notice, Tracker};
        let (f, rt) = reviewing_runtime();
        let initial = concat!(
            "\x1b[54;1H1. First point\r\n2. Second point\r\n",
            "             6 artifacts · /artifact to review\r\n",
            "────────────────────────────────────────────────────────────\r\n> \r\n",
            "────────────────────────────────────────────────────────────\r\n",
            "? for shortcuts                      auto · Test model · high"
        );
        append_screen_bytes(&rt, initial.as_bytes());
        for _ in 0..count {
            append_screen_bytes(&rt, frame);
        }
        // 先命中未穩定的局部畫面。停止輸出後，即使序號沒變也必須再確認一次。
        rt.output_at.store(u64::MAX, Ordering::Relaxed);
        assert_eq!(f.manager.cli_view(&rt).0, CliState::Waiting);
        rt.output_at.store(now() - 1001, Ordering::Relaxed);
        let (cli, detail) = f.manager.cli_view(&rt);
        assert_eq!(cli, CliState::Idle);
        rt.observe_cli(cli, detail, now());
        let mut tracker = Tracker::default();
        let bell = Attention {
            at: 2000,
            kind: "bell",
            title: None,
            message: None,
        };
        let mut facts = Facts {
            running: true,
            cli: CliState::Busy,
            queued: false,
            attention: None,
        };
        assert_eq!(tracker.observe(&facts, 1000), None);
        facts.cli = cli;
        facts.attention = Some(&bell);
        assert_eq!(tracker.observe(&facts, 2000), None);
        facts.cli = f.manager.cli_view(&rt).0;
        assert_eq!(
            tracker.observe(&facts, 3000),
            Some(Notice::Finished { detail: None })
        );
        assert_eq!(tracker.observe(&facts, 5000), None);
        assert_eq!(rt.screen_cache.lock().unwrap().full_replays, 1);
        let menu = "\x1b[2J\x1b[HArtifact Review\r\n> 1. Open\r\n  2. Back\r\n  ↑/↓ Navigate";
        append_screen_bytes(&rt, menu.as_bytes());
        assert_eq!(f.manager.cli_view(&rt).0, CliState::Waiting);
    }
    #[test]
    fn reviewing_long_redraw_over_128_kib_finishes() {
        check_reviewing_long_redraw(format!("\x1b[2;1H{}", "x".repeat(144)).as_bytes(), 1100);
    }
    #[test]
    fn reviewing_long_redraw_over_1600_lines_finishes() {
        check_reviewing_long_redraw(b"\x1b[2;1Hshort repaint\r\n", 1800);
    }

    /// 退路卡片：CLI 在等你時快照帶等待區域原文；按鍵只在指紋與代數都與當下畫面相同時送出，一次一個，終端還沒照上一下
    /// 輸出前不收下一下；文字不得帶換行或控制字元、最多 2000 字；不在等你時一個鍵都不送。
    #[test]
    fn agy_screen_input_sends_one_verified_key_at_a_time() {
        use crate::approvals::{AnswerError, ScreenInput};
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_301);
        let rewind = |rt: &Runtime| {
            rt.screen_approval.lock().unwrap().input_at = now() - SCREEN_INPUT_SETTLE_MS - 10;
        };
        // Ctrl+G 展開頁：執行內核不建卡，只有等待區域。
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-ctrl-g-collapsed.bin"),
        );
        assert!(runtime.screen_prompt().is_none());
        let wait = runtime.screen_wait().expect("應有等待區域");
        assert!(wait
            .lines
            .iter()
            .any(|l| l.contains("Requested Permission (Editable)")));
        assert!(wait.keys.contains(&"esc"));
        assert!(wait.text);
        assert_eq!(wait.cols, 120);
        let (fp, g0) = (wait.fingerprint.clone(), wait.generation);
        // 沒有新的輸出、輸入：再問一次是同一代。
        assert_eq!(runtime.screen_wait().unwrap().generation, g0);

        // CLI 不在等你：快照與串流都不帶畫面，也不送鍵。
        assert!(runtime.snapshot()["cli"]["screen"].is_null());
        assert_eq!(
            runtime.screen_message(),
            json!({"type": "screen", "screen": null})
        );
        assert!(matches!(
            runtime.send_screen_input(&fp, g0, ScreenInput::Key("esc"), || Ok(())),
            Err(AnswerError::Gone)
        ));
        // 開始等你：通知串流送最新的等待區域。
        let mut events = runtime.events.subscribe();
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let mut screen_events = 0;
        while let Ok(event) = events.try_recv() {
            if matches!(event, Event::Screen) {
                screen_events += 1;
            }
        }
        assert_eq!(screen_events, 1);
        // 會話清單只帶指紋與代數：畫面原文（可能有密鑰）不推給所有開著清單的頁面。
        let listed = runtime.snapshot()["cli"]["screen"].clone();
        assert_eq!(
            listed,
            json!({"fingerprint": fp, "generation": g0}),
            "清單不帶原文"
        );
        // 這個會話自己的串流帶全文。
        let shown = runtime.screen_message()["screen"].clone();
        assert_eq!(shown["fingerprint"], json!(fp));
        assert_eq!(shown["generation"], json!(g0));
        assert_eq!(shown["lines"], json!(wait.lines));
        assert_eq!(shown["text"], json!(true));
        assert!(shown["keys"].as_array().unwrap().contains(&json!("enter")));

        // 指紋或代數不同、認不得的鍵、帶換行或控制字元的文字、超過 2000 字：都不送。
        for (fingerprint, generation) in [("other", g0), (fp.as_str(), g0 + 1)] {
            assert!(matches!(
                runtime
                    .send_screen_input(fingerprint, generation, ScreenInput::Key("esc"), || Ok(())),
                Err(AnswerError::Stale(_))
            ));
        }
        let long = "x".repeat(crate::approvals::SCREEN_TEXT_LIMIT + 1);
        for bad in [
            ScreenInput::Key("ctrl+c"),
            ScreenInput::Text("a\nb"),
            ScreenInput::Text("a\x1b[Ab"),
            ScreenInput::Text("a\x03"),
            ScreenInput::Text(&long),
        ] {
            assert!(matches!(
                runtime.send_screen_input(&fp, g0, bad, || Ok(())),
                Err(AnswerError::Invalid(_))
            ));
        }
        // 輸入權核對失敗：不送。
        assert!(matches!(
            runtime.send_screen_input(&fp, g0, ScreenInput::Key("esc"), || {
                Err(AnswerError::InputControl("x".into()))
            }),
            Err(AnswerError::InputControl(_))
        ));
        assert!(captured.0.lock().unwrap().is_empty());

        // 核對通過才送一個鍵；終端還沒輸出前，同一份畫面的第二下不送。
        runtime
            .send_screen_input(&fp, g0, ScreenInput::Key("down"), || Ok(()))
            .unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b[B");
        assert!(matches!(
            runtime.send_screen_input(&fp, g0, ScreenInput::Key("down"), || Ok(())),
            Err(AnswerError::Stale(_))
        ));
        // 放行期過後（按了沒反應），舊的那一代也不能再用：送過輸入就換代，要照新的一代送。
        rewind(&runtime);
        assert!(matches!(
            runtime.send_screen_input(&fp, g0, ScreenInput::Key("down"), || Ok(())),
            Err(AnswerError::Stale(_))
        ));
        let g1 = runtime.screen_wait().unwrap().generation;
        assert!(g1 > g0);
        runtime
            .send_screen_input(&fp, g1, ScreenInput::Text("rm"), || Ok(()))
            .unwrap();
        rewind(&runtime);
        let g2 = runtime.screen_wait().unwrap().generation;
        runtime
            .send_screen_input(&fp, g2, ScreenInput::Text(&"x".repeat(2000)), || Ok(()))
            .unwrap();
        assert_eq!(captured.0.lock().unwrap().len(), 3 + 2 + 2000);

        // 終端照輸入重畫（按 Esc 回到確認面板）：舊畫面的指紋不再能送鍵，新的可以。
        let sent = install_reactive(&runtime, |bytes, rt| {
            if bytes == b"\x1b" {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
                );
            }
        });
        rewind(&runtime);
        let current = runtime.screen_wait().unwrap();
        runtime
            .send_screen_input(
                &current.fingerprint,
                current.generation,
                ScreenInput::Key("esc"),
                || Ok(()),
            )
            .unwrap();
        assert_eq!(sent.lock().unwrap().as_slice(), [b"\x1b".to_vec()]);
        let back = runtime.screen_wait().unwrap();
        assert_ne!(back.fingerprint, current.fingerprint);
        assert!(back.lines.iter().any(|l| l == "Run this command?"));
        assert!(matches!(
            runtime.send_screen_input(
                &current.fingerprint,
                current.generation,
                ScreenInput::Key("enter"),
                || Ok(())
            ),
            Err(AnswerError::Stale(_))
        ));
        assert_eq!(sent.lock().unwrap().len(), 1);
    }

    /// 卡片上的選項：照讀出的選項逐鍵移動游標，每一鍵都等終端重畫、游標換了才按下一鍵，停在目標選項上才按 Enter；
    /// 說明輸入列先輸入文字、畫面顯示後才按 Enter；Ctrl+G 展開頁可返回。選項不存在、文字與選項不符時一個鍵都不送；
    /// 移動到一半畫面換成別的選單時停下，回「画面已变化，请重新选择」。
    #[test]
    fn agy_screen_choices_send_the_whole_key_sequence() {
        use crate::approvals::{AnswerError, ScreenInput};
        let steps: [&'static [u8]; 5] = [
            include_bytes!("harness/agy/testdata/1.5.26-cursor60-0.bin"),
            include_bytes!("harness/agy/testdata/1.5.26-cursor60-1.bin"),
            include_bytes!("harness/agy/testdata/1.5.26-cursor60-2.bin"),
            include_bytes!("harness/agy/testdata/1.5.26-cursor60-3.bin"),
            include_bytes!("harness/agy/testdata/1.5.26-cursor60-4.bin"),
        ];
        let rewind = |rt: &Runtime| {
            rt.screen_approval.lock().unwrap().input_at = now() - SCREEN_INPUT_SETTLE_MS - 10;
        };
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_303);
        *runtime.size.lock().unwrap() = (60, 18);
        append_screen_bytes(&runtime, steps[0]);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        let choices = wait.choices.clone().expect("應讀出選項");
        assert_eq!(choices.cursor, Some(0));
        assert_eq!(choices.options.len(), 5);
        // 串流帶選項文字，不帶按鍵。
        let shown = runtime.screen_message()["screen"]["choices"].clone();
        assert_eq!(shown["options"][0]["label"], json!("Yes, run command"));
        assert_eq!(shown["options"][0]["text"], json!(false));
        assert!(shown["options"][0].get("key").is_none());
        assert_eq!(shown["cursor"], json!(0));

        // 選項不存在、文字與選項不符：不送。
        for bad in [
            ScreenInput::Choice {
                index: 9,
                text: None,
            },
            ScreenInput::Choice {
                index: 0,
                text: Some("x"),
            },
            ScreenInput::Choice {
                index: 0,
                text: Some("a\nb"),
            },
        ] {
            assert!(matches!(
                runtime.send_screen_input(&wait.fingerprint, wait.generation, bad, || Ok(())),
                Err(AnswerError::Invalid(_))
            ));
        }
        assert!(captured.0.lock().unwrap().is_empty());

        // 終端照方向鍵重畫（實錄的下一個前綴）；Enter 之後清掉面板。
        let at = Arc::new(AtomicUsize::new(0));
        let step = Arc::clone(&at);
        let sent = install_reactive(&runtime, move |bytes, rt| match bytes {
            b"\x1b[B" => {
                let from = step.fetch_add(1, Ordering::SeqCst);
                append_screen_bytes(rt, &steps[from + 1][steps[from].len()..]);
            }
            b"\r" => append_screen_bytes(rt, b"\x1b[2J\x1b[Hdone"),
            _ => {}
        });
        runtime
            .send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: 3,
                    text: None,
                },
                || Ok(()),
            )
            .unwrap();
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\r".to_vec()
            ]
        );

        // 說明輸入列：先輸入文字，畫面顯示後才按 Enter。
        let runtime = agy_live(&fixture, &captured, 424_304);
        *runtime.size.lock().unwrap() = (60, 18);
        append_screen_bytes(&runtime, steps[4]);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        let choices = wait.choices.clone().expect("應讀出輸入列");
        assert!(choices.options[0].text);
        assert!(matches!(
            runtime.send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: 0,
                    text: None
                },
                || Ok(())
            ),
            Err(AnswerError::Invalid(_))
        ));
        // agy 把打的字畫在說明輸入列（60×18 的第 15 列）上。
        let sent = install_reactive(&runtime, |bytes, rt| {
            if bytes != b"\r" {
                append_screen_bytes(rt, b"\x1b[15;5H> ");
                append_screen_bytes(rt, bytes);
            }
        });
        runtime
            .send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: 0,
                    text: Some("use a temp dir"),
                },
                || Ok(()),
            )
            .unwrap();
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[b"use a temp dir".to_vec(), b"\r".to_vec()]
        );
        // 說明欄已有文字（在終端中打過）：讀得出，但卡片上的選項不送。
        rewind(&runtime);
        let typed = runtime.screen_wait().unwrap();
        assert_eq!(
            typed.choices.as_ref().unwrap().typed.as_deref(),
            Some("use a temp dir")
        );
        assert!(matches!(
            runtime.send_screen_input(
                &typed.fingerprint,
                typed.generation,
                ScreenInput::Choice {
                    index: 0,
                    text: Some("more"),
                },
                || Ok(())
            ),
            Err(AnswerError::Invalid(_))
        ));

        // 輸入文字之後面板收掉、字落在主輸入框：沒有回顯在說明欄裡，不按 Enter（不然會變成一則新訊息）。
        let runtime = agy_live(&fixture, &captured, 424_310);
        *runtime.size.lock().unwrap() = (60, 18);
        append_screen_bytes(&runtime, steps[4]);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        let rule = "─".repeat(50);
        let sent = install_reactive(&runtime, move |bytes, rt| {
            if bytes != b"\r" {
                let main = format!(
                    "\x1b[2J\x1b[H{rule}\r\n> use a temp dir\r\n{rule}\r\n  ? for shortcuts"
                );
                append_screen_bytes(rt, main.as_bytes());
            }
        });
        assert!(matches!(
            runtime.send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: 0,
                    text: Some("use a temp dir"),
                },
                || Ok(())
            ),
            Err(AnswerError::Uncertain(_))
        ));
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[b"use a temp dir".to_vec()]
        );

        // 窄畫面（60、45 欄）的長說明：agy 把說明折成好幾列，畫面往上捲、內容最上面幾列捲出畫面；說明確實在說明欄裡，
        // 照樣按 Enter。
        for (cols, rows, step, text) in [
            (60usize, 18usize, steps[4], "x".repeat(160)),
            (60, 18, steps[4], "y".repeat(300)),
            (
                45,
                22,
                include_bytes!("harness/agy/testdata/1.5.26-cursor45-4.bin").as_slice(),
                "改用临时目录，并在结束后清理生成的全部文件，然后再重新执行一次完整的测试流程"
                    .to_string(),
            ),
        ] {
            let runtime = agy_live(&fixture, &captured, 424_312);
            *runtime.size.lock().unwrap() = (cols as u16, rows as u16);
            append_screen_bytes(&runtime, step);
            runtime.observe_cli(CliState::Waiting, Default::default(), now());
            let wait = runtime.screen_wait().unwrap();
            let base = wait.lines.clone();
            let input = base
                .iter()
                .position(|line| line.trim() == ">")
                .expect("說明輸入列");
            let sent = install_reactive(&runtime, move |bytes, rt| {
                if bytes == b"\r" {
                    return;
                }
                // 照 agy 的畫法折行：第一列接在「    > 」之後，之後每列縮排 6 欄；放不下時整個畫面往上捲。
                let typed: Vec<char> = String::from_utf8_lossy(bytes).chars().collect();
                let width = |ch: &char| if (*ch as u32) > 0x2e80 { 2 } else { 1 };
                let mut rows_out: Vec<String> = Vec::new();
                let mut row = String::from("    > ");
                let mut used = 6;
                for ch in typed {
                    if used + width(&ch) > cols {
                        rows_out.push(std::mem::replace(&mut row, String::from("      ")));
                        used = 6;
                    }
                    used += width(&ch);
                    row.push(ch);
                }
                rows_out.push(row);
                let mut screen: Vec<String> = base[..input].to_vec();
                screen.extend(rows_out);
                screen.extend(base[input + 1..].iter().cloned());
                let skip = screen.len().saturating_sub(rows);
                let body = screen[skip..].join("\r\n");
                append_screen_bytes(rt, format!("\x1b[2J\x1b[H{body}").as_bytes());
            });
            runtime
                .send_screen_input(
                    &wait.fingerprint,
                    wait.generation,
                    ScreenInput::Choice {
                        index: 0,
                        text: Some(&text),
                    },
                    || Ok(()),
                )
                .unwrap_or_else(|error| {
                    panic!("{cols} 欄、{} 字：{error:?}", text.chars().count())
                });
            assert_eq!(
                sent.lock().unwrap().as_slice(),
                &[text.as_bytes().to_vec(), b"\r".to_vec()],
                "{cols} 欄"
            );
        }

        // 移動游標途中換成選項文字相同的另一個請求：停下，不把 Enter 按在新的請求上。
        let panel = |title: &str, command: &str, cursor: usize| -> Vec<u8> {
            let rows: Vec<String> = ["Yes", "No, cancel", "No, and tell agy"]
                .iter()
                .enumerate()
                .map(|(index, label)| {
                    format!(
                        "{}{}. {label}",
                        if index == cursor { "> " } else { "  " },
                        index + 1
                    )
                })
                .collect();
            format!(
                "\x1b[2J\x1b[HRequesting permission for:\r\n   {command}\r\n\r\n{title}\r\n{}\r\n\r\n  \u{2191}/\u{2193} Navigate",
                rows.join("\r\n")
            )
            .into_bytes()
        };
        let runtime = agy_live(&fixture, &captured, 424_311);
        append_screen_bytes(&runtime, &panel("Run this command?", "ls ./a", 0));
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        assert_eq!(wait.choices.as_ref().unwrap().cursor, Some(0));
        let other = panel("Delete files?", "rm -rf ~/important", 1);
        let sent = install_reactive(&runtime, move |_, rt| append_screen_bytes(rt, &other));
        match runtime.send_screen_input(
            &wait.fingerprint,
            wait.generation,
            ScreenInput::Choice {
                index: 2,
                text: None,
            },
            || Ok(()),
        ) {
            Err(AnswerError::Stale(reason)) => assert_eq!(reason, SCREEN_CHOICE_CHANGED),
            other => panic!("應停下：{other:?}"),
        }
        assert_eq!(sent.lock().unwrap().as_slice(), &[b"\x1b[B".to_vec()]);

        // 移動到一半畫面換成別的選單：停下，只送出一個方向鍵。
        let runtime = agy_live(&fixture, &captured, 424_305);
        *runtime.size.lock().unwrap() = (60, 18);
        append_screen_bytes(&runtime, steps[0]);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        let sent = install_reactive(&runtime, |_, rt| {
            append_screen_bytes(rt, b"\x1b[2J\x1b[HPick one?\r\n> 1. Alpha\r\n  2. Beta\r\n\r\n  \xe2\x86\x91/\xe2\x86\x93 Navigate");
        });
        match runtime.send_screen_input(
            &wait.fingerprint,
            wait.generation,
            ScreenInput::Choice {
                index: 2,
                text: None,
            },
            || Ok(()),
        ) {
            Err(AnswerError::Stale(reason)) => assert_eq!(reason, SCREEN_CHOICE_CHANGED),
            other => panic!("應停下：{other:?}"),
        }
        assert_eq!(sent.lock().unwrap().len(), 1);
        // 舊的一份已不能再送：要照最新的一份重新選擇。
        rewind(&runtime);
        match runtime.send_screen_input(
            &wait.fingerprint,
            wait.generation,
            ScreenInput::Choice {
                index: 0,
                text: None,
            },
            || Ok(()),
        ) {
            Err(AnswerError::Stale(reason)) => assert_eq!(reason, SCREEN_CHOICE_CHANGED),
            other => panic!("應拒絕舊的一份：{other:?}"),
        }
        let latest = runtime.screen_wait().unwrap();
        assert_eq!(latest.choices.unwrap().title, "Pick one?");

        // Ctrl+G 展開頁：「查看完整命令」送 Ctrl+G，展開頁的「返回选项」送 Esc。
        let collapsed: &'static [u8] =
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command-collapsed.bin");
        let expanded: &'static [u8] =
            include_bytes!("harness/agy/testdata/1.5.26-ctrl-g-collapsed.bin");
        let back: &'static [u8] =
            include_bytes!("harness/agy/testdata/1.5.26-ctrl-g-return-collapsed.bin");
        let runtime = agy_live(&fixture, &captured, 424_306);
        append_screen_bytes(&runtime, collapsed);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let sent = install_reactive(&runtime, move |bytes, rt| match bytes {
            b"\x07" => append_screen_bytes(rt, &expanded[collapsed.len()..]),
            b"\x1b" => append_screen_bytes(rt, &back[expanded.len()..]),
            _ => {}
        });
        let wait = runtime.screen_wait().unwrap();
        let choices = wait.choices.clone().unwrap();
        let expand = choices
            .options
            .iter()
            .position(|option| option.label == "查看完整命令")
            .unwrap();
        runtime
            .send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: expand,
                    text: None,
                },
                || Ok(()),
            )
            .unwrap();
        rewind(&runtime);
        let wait = runtime.screen_wait().unwrap();
        let choices = wait.choices.clone().unwrap();
        assert_eq!(choices.title, "Expanded Tool Permission Editor");
        runtime
            .send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Choice {
                    index: 0,
                    text: None,
                },
                || Ok(()),
            )
            .unwrap();
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[b"\x07".to_vec(), b"\x1b".to_vec()]
        );
        assert_eq!(
            runtime.screen_wait().unwrap().choices.unwrap().title,
            "Run this command?"
        );
    }

    /// 讀不出選項的畫面：比等你的狀態早到時，開始等你的那一刻記一筆；同一段等你裡畫面再變（逐字打字、重畫）不再記，
    /// 不再等你之後的下一段才再記。讀得出選項、主輸入框都不記。
    #[test]
    fn unreadable_wait_screens_are_noted_once_per_wait() {
        let noted = |runtime: &Runtime| runtime.screen_cache.lock().unwrap().unreadable_noted;
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_307);
        *runtime.size.lock().unwrap() = (120, 40);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/onboarding-terms.bin"),
        );
        // 還不算等你：不記。
        runtime.note_unreadable_screen();
        assert!(!noted(&runtime));
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        assert!(runtime.screen_wait().unwrap().choices.is_none());
        assert!(noted(&runtime));
        // 同一段等你裡畫面變了：照樣只記過那一筆（旗標不重設）。
        append_screen_bytes(&runtime, b"x");
        runtime.note_unreadable_screen();
        assert!(noted(&runtime));
        // 不再等你：重設，下一段再記。
        runtime.observe_cli(CliState::Busy, Default::default(), now());
        assert!(!noted(&runtime));
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        assert!(noted(&runtime));

        // 讀得出選項的畫面：不記。
        let runtime = agy_live(&fixture, &captured, 424_308);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-ctrl-g-collapsed.bin"),
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        assert!(runtime.screen_wait().unwrap().choices.is_some());
        assert!(!noted(&runtime));

        // 答完之後回到主輸入框、等你的狀態還沒更新：不記。
        let runtime = agy_live(&fixture, &captured, 424_309);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        assert!(wait.choices.is_none() && !wait.text);
        assert!(!noted(&runtime));

        // 啟動時的「信任此資料夾」畫面由啟動選擇另外建卡：不記「未能识别」。
        let runtime = agy_live(&fixture, &captured, 424_310);
        *runtime.size.lock().unwrap() = (120, 40);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/trust-folder.bin"),
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        assert!(!noted(&runtime));
    }

    /// 逐字相同的面板再次出現（同一個命令再要求一次）：指紋一樣，但中間有過輸入，代數不同；頁面還拿著舊的一代時
    /// 不會把按鍵送到第二個請求上。從終端直接按鍵也一樣換代。
    #[test]
    fn identical_panel_reappearing_gets_a_new_generation() {
        use crate::approvals::{AnswerError, ScreenInput};
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_302);
        let panel = include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin");
        append_screen_bytes(&runtime, panel);
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let first = runtime.screen_wait().unwrap();
        // 回答第一個請求後 agy 立刻畫出逐字相同的第二個面板。
        let sent = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\r" {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(rt, panel);
            }
        });
        runtime
            .send_screen_input(
                &first.fingerprint,
                first.generation,
                ScreenInput::Key("enter"),
                || Ok(()),
            )
            .unwrap();
        let second = runtime.screen_wait().unwrap();
        assert_eq!(second.fingerprint, first.fingerprint);
        assert_ne!(second.generation, first.generation);
        // 頁面沒收到中間的變化，照舊畫面再按一次：不送。
        assert!(matches!(
            runtime.send_screen_input(
                &first.fingerprint,
                first.generation,
                ScreenInput::Key("enter"),
                || Ok(())
            ),
            Err(AnswerError::Stale(_))
        ));
        assert_eq!(sent.lock().unwrap().len(), 1);
        // 拿到新的一代才送得出去。
        runtime
            .send_screen_input(
                &second.fingerprint,
                second.generation,
                ScreenInput::Key("enter"),
                || Ok(()),
            )
            .unwrap();
        assert_eq!(sent.lock().unwrap().len(), 2);

        // 從終端（或卡片代按）寫進去的輸入也換代，畫面沒變也一樣。
        let before = runtime.screen_wait().unwrap();
        runtime.write(b"x").unwrap();
        let after = runtime.screen_wait().unwrap();
        assert_eq!(after.fingerprint, before.fingerprint);
        assert!(after.generation > before.generation);
    }

    /// 等待區域是主輸入框（卡片不給文字欄）時，送文字的請求不送（在那裡打字等於寫訊息）；按鍵照常。
    #[test]
    fn main_input_box_refuses_text() {
        use crate::approvals::{AnswerError, ScreenInput};
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_304);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let wait = runtime.screen_wait().unwrap();
        assert!(!wait.text);
        assert!(matches!(
            runtime.send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Text("hello"),
                || Ok(())
            ),
            Err(AnswerError::Invalid(_))
        ));
        assert!(captured.0.lock().unwrap().is_empty());
        runtime
            .send_screen_input(
                &wait.fingerprint,
                wait.generation,
                ScreenInput::Key("esc"),
                || Ok(()),
            )
            .unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b");
    }

    /// 按了終端沒有反應的鍵（沒有任何輸出）：送出後串流馬上收到新的一代（與會話清單的代數相同），卡片照新的一代
    /// 送下一個鍵；拿著舊的一代被拒時也再推一次，不會一直卡在舊的代數。
    #[test]
    fn key_without_output_pushes_the_new_generation_to_the_stream() {
        use crate::approvals::{AnswerError, ScreenInput};
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_305);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-ctrl-g-collapsed.bin"),
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let before = runtime.screen_wait().unwrap();
        let mut events = runtime.events.subscribe();
        let screens = |events: &mut broadcast::Receiver<Event>| {
            let mut count = 0;
            while let Ok(event) = events.try_recv() {
                if matches!(event, Event::Screen) {
                    count += 1;
                }
            }
            count
        };

        // 終端沒有任何輸出（Captured 只記下寫入的位元組）。
        runtime
            .send_screen_input(
                &before.fingerprint,
                before.generation,
                ScreenInput::Key("left"),
                || Ok(()),
            )
            .unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b[D");
        assert_eq!(screens(&mut events), 1, "送出之後推送新的一代");
        let streamed = runtime.screen_message()["screen"].clone();
        let listed = runtime.snapshot()["cli"]["screen"].clone();
        assert_eq!(streamed["fingerprint"], json!(before.fingerprint));
        assert_eq!(streamed["generation"], listed["generation"]);
        assert_ne!(streamed["generation"], json!(before.generation));

        // 放行期過後，拿著舊的一代：不送，但再推一次。
        runtime.screen_approval.lock().unwrap().input_at = now() - SCREEN_INPUT_SETTLE_MS - 10;
        assert!(matches!(
            runtime.send_screen_input(
                &before.fingerprint,
                before.generation,
                ScreenInput::Key("right"),
                || Ok(())
            ),
            Err(AnswerError::Stale(_))
        ));
        assert_eq!(screens(&mut events), 1, "被拒時也推送");
        assert_eq!(captured.0.lock().unwrap().len(), 3);

        // 照串流收到的那一代送：送得出去。
        let generation = streamed["generation"].as_u64().unwrap();
        runtime
            .send_screen_input(
                &before.fingerprint,
                generation,
                ScreenInput::Key("right"),
                || Ok(()),
            )
            .unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"\x1b[D\x1b[C");
    }

    /// CLI 工作中畫面一直變（旋轉圖示）：不比較、不推送；等你時原文或代數變了才推送。
    #[test]
    fn screen_wait_is_only_pushed_while_waiting() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_303);
        runtime.observe_cli(CliState::Busy, Default::default(), now());
        let mut shown = None;
        let mut pushes = 0;
        for frame in ["⠋ Working", "⠙ Working", "⠹ Working", "⠸ Working"] {
            append_screen_bytes(&runtime, format!("\r{frame}").as_bytes());
            let wait = runtime.screen_wait_shown();
            if wait != shown {
                shown = wait;
                pushes += 1;
            }
        }
        assert_eq!(pushes, 0, "工作中不推送");
        assert!(runtime.screen_wait().is_some());
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let waiting = runtime.screen_wait_shown();
        assert!(waiting.is_some());
        append_screen_bytes(&runtime, b"\r> 1. Yes");
        assert_ne!(runtime.screen_wait_shown(), waiting);
    }

    /// 不提供退路卡片的 CLI（Claude Code）：快照不帶 `cli.screen`，送鍵接口一律拒絕。
    #[test]
    fn screen_input_is_only_for_clis_that_offer_it() {
        use crate::approvals::{AnswerError, ScreenInput};
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        runtime.info.lock().unwrap().agent = "claude".into();
        append_screen_bytes(
            &runtime,
            b"Do you want to proceed?\r\n> 1. Yes\r\n  2. No\r\n",
        );
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        assert!(runtime.screen_wait().is_none());
        assert!(runtime.snapshot()["cli"]["screen"].is_null());
        assert!(matches!(
            runtime.send_screen_input("x", 1, ScreenInput::Key("enter"), || Ok(())),
            Err(AnswerError::Invalid(_))
        ));
        assert!(captured.0.lock().unwrap().is_empty());
    }

    #[test]
    fn agy_screen_approval_debounces_transient_redraw_and_allows_verified_answer() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_247);
        runtime.set_screen_drive_timings_for_test(400, 0);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let sent = install_reactive(&runtime, |bytes, rt| {
            if bytes == b"\r" {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                );
            }
        });

        let prompt = runtime.screen_prompt().expect("應解析出 agy 命令確認面板");
        let fp = prompt.fingerprint.clone();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt.clone()),
            10_000,
        ));
        let first = crate::approvals::first(&runtime).expect("應建立終端畫面審批卡");
        assert_eq!(first.tool, "Command");
        assert!(!first.drive);
        assert!(first.supports_amend);
        assert_eq!(first.options.len(), 4);
        assert_eq!(first.screen_fingerprint.as_deref(), Some(fp.as_str()));

        // 短暫重畫半幀（200ms < SCREEN_LEAVE_CONFIRM_MS）：不得移除審批卡，原 id 維持不變。
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            None,
            10_200,
        ));
        assert_eq!(
            crate::approvals::first(&runtime).map(|a| a.id),
            Some(first.id.clone())
        );

        // 畫面恢復同一指紋（未曾真正離開）：不重建卡片、維持同 id。
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt),
            10_350,
        ));
        assert_eq!(
            crate::approvals::first(&runtime).map(|a| a.id),
            Some(first.id.clone())
        );

        // 在指紋一致且游標已停在 Allow（索引 0）時直接允許：寫入 \r、確認畫面離開並收場。
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &first.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
        )
        .unwrap();
        assert_eq!(sent.lock().unwrap().as_slice(), &[b"\r".to_vec()]);
        assert!(crate::approvals::first(&runtime).is_none());
    }

    #[test]
    fn agy_screen_approval_concurrent_double_answer_and_slow_redraw_tombstone() {
        // (1) 兩個並行作答同一張卡：只送一次 Enter，第二個回 409 Gone／InProgress。
        // (2) 畫面超過 400ms 未離開：不當成功（回 Uncertain），墓碑阻擋下一次 sync 重建同一張卡；
        //     直到畫面確實離開超過門檻後再出現同一命令，才以新 id 建立新卡。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_250);
        runtime.set_screen_drive_timings_for_test(250, 0);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );

        // 不重畫的寫入器（模擬 agy 慢於逾時上限仍未離開）：同時兩個執行緒作答同一張卡。
        let prompt = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt.clone()),
            10_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        let (r1, r2) = std::thread::scope(|scope| {
            let store1 = Arc::clone(&fixture.store);
            let rt1 = Arc::clone(&runtime);
            let id1 = card.id.clone();
            let h1 = scope.spawn(move || {
                crate::approvals::answer_with_options(
                    &store1,
                    &rt1,
                    &id1,
                    crate::approvals::Decision::Allow,
                    None,
                    None,
                    None,
                )
            });
            // 改為有界輪詢等待第一條執行緒進入 answering 狀態，移除固定 sleep 競態。
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            let mut seen_answering = false;
            while std::time::Instant::now() < deadline {
                let busy = runtime
                    .approvals
                    .lock()
                    .unwrap()
                    .iter()
                    .any(|pending| pending.id == card.id && pending.is_answering());
                if busy {
                    seen_answering = true;
                    break;
                }
                std::thread::yield_now();
            }
            assert!(
                seen_answering,
                "應在期限內觀察到第一條作答進入 answering 狀態"
            );
            let r2 = crate::approvals::answer_with_options(
                &fixture.store,
                &runtime,
                &card.id,
                crate::approvals::Decision::Allow,
                None,
                None,
                None,
            );
            (h1.join().unwrap(), r2)
        });

        // 第一個因畫面 250ms 內未離開回 Uncertain（絕不當成功），第二個必為 InProgress 或 Gone，且終端僅收到一次 \r！
        assert!(matches!(
            r1,
            Err(crate::approvals::AnswerError::Uncertain(_))
        ));
        assert!(matches!(
            r2,
            Err(crate::approvals::AnswerError::InProgress | crate::approvals::AnswerError::Gone)
        ));
        assert_eq!(
            captured.0.lock().unwrap().as_slice(),
            b"\r",
            "同一張卡並行作答絕不可送出第二次按鍵"
        );
        assert!(crate::approvals::first(&runtime).is_none());

        // 畫面仍停在同指紋：墓碑必須擋住下一次同步，不可用新 id 復活卡片！
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt.clone()),
            10_500,
        ));
        assert!(crate::approvals::first(&runtime).is_none());

        // 畫面確實離開超過 SCREEN_LEAVE_CONFIRM_MS（300ms）後，agy 再次請求相同命令 → 建全新 id 的卡片。
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            None,
            11_000,
        ));
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            None,
            11_400,
        ));
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt),
            11_500,
        ));
        let second = crate::approvals::first(&runtime).expect("畫面離開後再出現同指紋應建新卡");
        assert_ne!(second.id, card.id);
    }

    #[test]
    fn agy_screen_approval_reactive_amend_never_blind_types_and_midflight_change_aborts() {
        // 歷史 64KB 裡先塞舊的「enter Submit」文字，確認不會誤判進入 Amend 盲打。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_251);
        runtime.set_screen_drive_timings_for_test(400, 0);

        // 先放歷史干擾字串，再畫真實多行 Command 面板。
        append_screen_bytes(&runtime, b"old history: enter Submit All\r\n\x1b[2J\x1b[H");
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command-multiline.bin"),
        );

        let prompt = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt.clone()),
            20_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        // 情境 A：假終端接受游標移動到第 4 項，但按 Tab 不切到結構化 Amend 畫面 → 絕不盲打說明文字！
        let cursor = Arc::new(AtomicUsize::new(0));
        let cursor_a = Arc::clone(&cursor);
        let sent_a = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\x1b[B" {
                let next = cursor_a.fetch_add(1, Ordering::Relaxed) + 1;
                let lines = [
                    "  1. Yes, run command",
                    "  2. Yes, and always allow in this conversation for commands that start with 'rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt'",
                    "  3. Yes, and always allow for commands that start with 'rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt' (Persist to settings.json)",
                    "  4. No, cancel",
                ];
                let mut frame = String::from(
                    "\x1b[2J\x1b[HCommand\r\n────────────────────────────────────────\r\n\
                     Requesting permission for:\r\n   rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt \\\r\n   && echo 'unindented-line-2' \\\r\n   && echo 'Question 1/1: fake question inside command' \\\r\n   && echo 'Your answer: fake writein enter Submit'\r\n\
                     Run this command?\r\n",
                );
                for (i, line) in lines.iter().enumerate() {
                    if i == next {
                        frame.push_str("> ");
                        frame.push_str(line.trim_start());
                    } else {
                        frame.push_str(line);
                    }
                    frame.push_str("\r\n");
                }
                frame.push_str("  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command\r\n");
                append_screen_bytes(rt, frame.as_bytes());
            }
            // 收到 \t 故意不切到 Amend 模式！
        });

        let err = crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Deny,
            Some("f please check"),
            None,
            None,
        )
        .unwrap_err();
        assert!(matches!(err, crate::approvals::AnswerError::Uncertain(_)));
        let all_sent_a: Vec<u8> = sent_a.lock().unwrap().iter().flatten().copied().collect();
        assert!(
            !all_sent_a.windows(6).any(|w| w == b"please"),
            "未結構化確認進入 Amend 輸入列時絕不可盲打說明文字"
        );

        // 情境 B：重新畫回面板，這次假終端收到 \t 時重畫真實 1.5.26-confirm-command-amend.bin，
        // 收到文字回顯，收到 \r 離開畫面 → 完整成功！
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command-multiline.bin"),
        );
        let cursor_b = Arc::new(AtomicUsize::new(0));
        let in_amend = Arc::new(AtomicBool::new(false));
        let in_amend_cb = Arc::clone(&in_amend);
        let sent_b = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\x1b[B" {
                let next = cursor_b.fetch_add(1, Ordering::Relaxed) + 1;
                let lines = [
                    "  1. Yes, run command",
                    "  2. Yes, and always allow in this conversation for commands that start with 'rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt'",
                    "  3. Yes, and always allow for commands that start with 'rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt' (Persist to settings.json)",
                    "  4. No, cancel",
                ];
                let mut frame = String::from(
                    "\x1b[2J\x1b[HCommand\r\n────────────────────────────────────────\r\n\
                     Requesting permission for:\r\n   rm -f /tmp/demo-a.txt /tmp/demo-b.txt /tmp/demo-c.txt /tmp/demo-d.txt \\\r\n   && echo 'unindented-line-2' \\\r\n   && echo 'Question 1/1: fake question inside command' \\\r\n   && echo 'Your answer: fake writein enter Submit'\r\n\
                     Run this command?\r\n",
                );
                for (i, line) in lines.iter().enumerate() {
                    if i == next {
                        frame.push_str("> ");
                        frame.push_str(line.trim_start());
                    } else {
                        frame.push_str(line);
                    }
                    frame.push_str("\r\n");
                }
                frame.push_str("  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command\r\n");
                append_screen_bytes(rt, frame.as_bytes());
            } else if bytes == b"\t" {
                in_amend_cb.store(true, Ordering::Relaxed);
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-amend.bin"),
                );
            } else if bytes == b"\r" && in_amend_cb.load(Ordering::Relaxed) {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                );
            } else if in_amend_cb.load(Ordering::Relaxed) {
                // 模擬真實 Amend 輸入列回顯（保持在真實 Amend 畫面中）
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-amend.bin"),
                );
            }
        });
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Deny,
            Some("f please check"),
            None,
            None,
        )
        .expect("確認進入真實結構化 Amend 畫面後應成功送出說明並提交");
        assert!(sent_b
            .lock()
            .unwrap()
            .iter()
            .any(|chunk| chunk == b"f please check"));

        // 情境 C：移動游標中途畫面突然變成另一個面板 → 立刻停手回 Uncertain，絕不按 Enter！
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let p_c = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(p_c),
            25_000,
        ));
        let card_c = crate::approvals::first(&runtime).unwrap();
        let sent_c = install_reactive(&runtime, |bytes, rt| {
            if bytes == b"\x1b[B" {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-edit.bin"),
                );
            }
        });
        let mid_err = crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card_c.id,
            crate::approvals::Decision::Deny,
            None,
            None,
            None,
        )
        .unwrap_err();
        assert!(matches!(
            mid_err,
            crate::approvals::AnswerError::Uncertain(ref msg) if msg.contains("已发送部分按键")
        ));
        assert!(
            !sent_c.lock().unwrap().iter().any(|b| b == b"\r"),
            "中途畫面改變時絕不可按下 Enter"
        );
    }

    #[test]
    fn agy_multiquestion_answers_in_sequence_resumes_and_stops_on_mismatch() {
        fn draw(
            rt: &Runtime,
            index: usize,
            checked: bool,
            other: bool,
            writing: bool,
            wrong: bool,
        ) {
            let title = ["Runtime?", "Checks?", "Details?"][index - 1];
            let body = if wrong {
                "> 1. unexpected\r\n  2. Write-in...\r\n  ↑/↓ Navigate · enter Select · esc Skip"
                    .into()
            } else if writing {
                "  Your answer:\r\n  enter Submit All · esc Back".into()
            } else if index == 2 {
                format!("> 1. [{}] Tests\r\n  2. [ ] Lint\r\n  3. Write-in...\r\n  ↑/↓ Navigate · space Toggle · enter Submit All · esc Skip",if checked{"x"}else{" "})
            } else {
                format!(
                    "{}1. First\r\n{}2. Write-in...\r\n  ↑/↓ Navigate · enter Select · esc Skip",
                    if other { "  " } else { "> " },
                    if other { "> " } else { "  " }
                )
            };
            append_screen_bytes(rt,format!("\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────\r\nQuestion {index}/3: {title}\r\n{body}\r\n").as_bytes());
        }
        for (start, mismatch, timeout) in [
            (1, false, false),
            (2, false, false),
            (1, true, false),
            (2, false, true),
        ] {
            let fixture = fixture();
            let captured = Captured::default();
            let runtime = agy_live(&fixture, &captured, 424_310);
            runtime.set_screen_drive_timings_for_test(300, 0);
            draw(&runtime, start, false, false, false, false);
            let pre_record = runtime
                .screen_prompt()
                .expect("完整未收合畫面在紀錄寫入前應立即依畫面建卡");
            assert_eq!(pre_record.questions.len(), 1);
            assert!(!pre_record.record_backed);
            crate::approvals::sync_screen_approval(&fixture.store, &runtime, Some(pre_record), 1);
            let pre_card = crate::approvals::first(&runtime).unwrap();
            let pre_id = pre_card.id.clone();
            let pre_fp = pre_card.screen_fingerprint.clone();

            let folder = fixture
                .manager
                .native
                .agy_dir
                .join("brain")
                .join(BOUND)
                .join(".system_generated/logs");
            fs::create_dir_all(&folder).unwrap();
            let qs = json!([{"question":"Runtime?","options":["First"]},{"question":"Checks?","options":["Tests","Lint"],"is_multi_select":true},{"question":"Details?","options":["First"]}]);
            let path = folder.join("transcript.jsonl");
            let row = json!({"type":"PLANNER_RESPONSE","source":"MODEL","step_index":7,"tool_calls":[{"name":"ask_question","args":{"questions":qs.to_string()}}]});
            fs::write(&path, format!("{row}\n")).unwrap();
            let upgraded = runtime.screen_prompt().unwrap();
            assert!(upgraded.record_backed);
            assert_eq!(upgraded.questions.len(), 4 - start);
            crate::approvals::sync_screen_approval(&fixture.store, &runtime, Some(upgraded), 1);
            let upgraded_card = crate::approvals::first(&runtime).unwrap();
            assert_eq!(upgraded_card.id, pre_id, "紀錄補齊後必須保留同一張卡片編號");
            assert_eq!(
                upgraded_card.screen_fingerprint, pre_fp,
                "紀錄補齊後必須保留前端表單指紋以免清掉使用者已選內容"
            );

            draw(&runtime, start, false, false, true, false);
            let writing = runtime.screen_prompt().unwrap();
            assert!(
                writing.write_in_mode
                    && writing.questions.len() == 1
                    && writing.questions[0].options.is_empty()
            );
            draw(&runtime, start, false, false, false, false);
            let prompt = runtime.screen_prompt().unwrap();
            assert!(!prompt.to_approval("test", 1).skippable);
            let reads = runtime.question_cache.lock().unwrap().reads;
            assert_eq!(runtime.screen_prompt().unwrap(), prompt);
            assert_eq!(runtime.question_cache.lock().unwrap().reads, reads);
            assert_eq!(prompt.questions.len(), 4 - start);
            assert_eq!(prompt.questions[0].header, format!("{start}/3"));
            crate::approvals::sync_screen_approval(&fixture.store, &runtime, Some(prompt), 1);
            let card = crate::approvals::first(&runtime).unwrap();
            assert_eq!(card.id, pre_id);
            let card_id = card.id.clone();
            let state = Mutex::new((start, false, false));
            let store = fixture.store.clone();
            let sent = install_reactive(&runtime, move |key, rt| {
                let mut state = state.lock().unwrap();
                match (state.0, key) {
                    (1, b"\r") => {
                        state.0 = 2;
                        draw(rt, 2, false, false, false, mismatch);
                    }
                    (2, b" ") => {
                        state.1 = true;
                        draw(rt, 2, true, false, false, false);
                    }
                    (2, b"\r") if state.1 => {
                        state.0 = 3;
                        draw(rt, 3, false, false, false, false);
                    }
                    (3, b"\x1b[B") => draw(rt, 3, false, true, false, false),
                    (3, b"\r") if !state.2 => {
                        state.2 = true;
                        draw(rt, 3, false, false, true, false);
                    }
                    (3, b"custom") if state.2 => append_screen_bytes(rt, b" "),
                    (3, b"\r") if state.2 => {
                        if !timeout {
                            append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                        }
                        return;
                    }
                    _ => panic!("unexpected terminal input {key:?}"),
                }
                crate::approvals::sync_screen_approval(&store, rt, rt.screen_prompt(), 2);
                assert_eq!(crate::approvals::first(rt).unwrap().id, card_id);
            });
            let mut answers = json!({"Checks?":["Tests"],"Details?":"custom"});
            if start == 1 {
                answers["Runtime?"] = json!("First");
            }
            let res = crate::approvals::answer_with_options(
                &fixture.store,
                &runtime,
                &card.id,
                crate::approvals::Decision::Answer,
                None,
                answers.as_object(),
                None,
            );
            if mismatch {
                assert!(
                    matches!(res, Err(crate::approvals::AnswerError::Stale(_))),
                    "{res:?}"
                );
                assert_eq!(*sent.lock().unwrap(), vec![b"\r".to_vec()]);
                assert!(
                    runtime.screen_prompt().is_none(),
                    "畫面選項與紀錄不符時不得建立新的可作答卡片"
                );
            } else if timeout {
                assert!(matches!(
                    res,
                    Err(crate::approvals::AnswerError::Uncertain(_))
                ));
                assert!(crate::approvals::first(&runtime).is_none());
                crate::approvals::sync_screen_approval(
                    &fixture.store,
                    &runtime,
                    runtime.screen_prompt(),
                    10,
                );
                assert!(crate::approvals::first(&runtime).is_none());
            } else {
                res.unwrap();
                assert!(crate::approvals::first(&runtime).is_none());
            }
            fs::write(
                path,
                format!("{row}\n{{\"type\":\"GENERIC\",\"content\":\"done\"}}\n"),
            )
            .unwrap();
            draw(&runtime, 1, false, false, false, false);
            assert_eq!(
                runtime.screen_prompt().unwrap().questions.len(),
                1,
                "紀錄檔尾已有作答結果時不得沿用舊紀錄，完整畫面退回單題卡片"
            );
        }
    }

    #[test]
    fn agy_screen_approval_reactive_chinese_multi_select_and_write_in_topic_verification() {
        // 中文多選逐項勾選 + Write-in 題目核對。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_252);
        runtime.set_screen_drive_timings_for_test(400, 0);

        let multi_raw = include_bytes!("harness/agy/testdata/1.5.26-question-zh-multi.bin");
        let checked_raw =
            include_bytes!("harness/agy/testdata/1.5.26-question-zh-multi-checked.bin");
        append_screen_bytes(&runtime, multi_raw);
        let prompt = runtime.screen_prompt().expect("應解析中文多選題");
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt.clone()),
            30_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        let step = Arc::new(AtomicUsize::new(0));
        let step_cb = Arc::clone(&step);
        let sent = install_reactive(&runtime, move |bytes, rt| {
            let n = step_cb.fetch_add(1, Ordering::Relaxed);
            match (n, bytes) {
                // 第 1 步按空白鍵勾選第 1 項（保持游標在 0）
                (0, b" ") => {
                    append_screen_bytes(
                        rt,
                        "\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────\r\n\
                         Question 2/2: 需要一并补齐哪些验收项？\r\n\
                         > 1. [x] 单元测试\r\n  2. [ ] 接口文档\r\n  3. [ ] 性能压测\r\n  4. Write-in...\r\n\
                         ↑/↓ Navigate · ← Back · space Toggle · enter Submit All · esc Skip\r\n"
                            .as_bytes(),
                    );
                }
                // 第 2 步下移到第 2 項
                (1, b"\x1b[B") => {
                    append_screen_bytes(
                        rt,
                        "\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────\r\n\
                         Question 2/2: 需要一并补齐哪些验收项？\r\n\
                           1. [x] 单元测试\r\n> 2. [ ] 接口文档\r\n  3. [ ] 性能压测\r\n  4. Write-in...\r\n\
                         ↑/↓ Navigate · ← Back · space Toggle · enter Submit All · esc Skip\r\n"
                            .as_bytes(),
                    );
                }
                // 第 3 步按空白鍵勾選第 2 項（重放真實寬字元局部重畫樣本！）
                (2, b" ") => {
                    append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                    append_screen_bytes(rt, checked_raw);
                }
                // 第 4 步按回車提交並離開畫面
                (3, b"\r") => {
                    append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                    append_screen_bytes(
                        rt,
                        include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                    );
                }
                _ => {}
            }
        });

        let mut answers = serde_json::Map::new();
        answers.insert(
            "需要一并补齐哪些验收项？".into(),
            json!(["单元测试", "接口文档"]),
        );
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Answer,
            None,
            Some(&answers),
            None,
        )
        .expect("中文多選逐項勾選應完整成功");
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[
                b" ".to_vec(),
                b"\x1b[B".to_vec(),
                b" ".to_vec(),
                b"\r".to_vec(),
            ]
        );

        // 進入 Write-in 時若假終端跳到錯誤題目，絕不打字、回 Uncertain！
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-question-zh-single.bin"),
        );
        let sp = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(sp),
            35_000,
        ));
        let card2 = crate::approvals::first(&runtime).unwrap();
        let cur = Arc::new(AtomicUsize::new(0));
        let sent_wi = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\x1b[B" {
                let next = cur.fetch_add(1, Ordering::Relaxed) + 1;
                let opts = ["登录页面", "搜索功能", "深色主题", "Write-in..."];
                let mut f = String::from(
                    "\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────\r\n\
                     Question 1/2: 请选择本次优先实现的功能？\r\n",
                );
                for (i, label) in opts.iter().enumerate() {
                    let prefix = if i == next { "> " } else { "  " };
                    f.push_str(&format!("{prefix}{}. {label}\r\n", i + 1));
                }
                f.push_str("  ↑/↓ Navigate · → Next · enter Select · esc Skip\r\n");
                append_screen_bytes(rt, f.as_bytes());
            } else if bytes == b"\r" {
                // 刻意回傳「2/2 另一題」的 Write-in 畫面！
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-question-zh-writein.bin"),
                );
            }
        });
        let mut wi_answers = serde_json::Map::new();
        wi_answers.insert("请选择本次优先实现的功能？".into(), json!("自定义主题配色"));
        let wi_err = crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card2.id,
            crate::approvals::Decision::Answer,
            None,
            Some(&wi_answers),
            None,
        )
        .unwrap_err();
        assert!(matches!(
            wi_err,
            crate::approvals::AnswerError::Uncertain(_)
        ));
        assert!(
            !sent_wi
                .lock()
                .unwrap()
                .iter()
                .any(|b| b == "自定义主题配色".as_bytes()),
            "Write-in 題目不符時絕不可送出文字"
        );
    }

    #[test]
    fn agy_screen_approval_enforces_input_control_terminal_cooldown_and_wait_grace_blocks_steer() {
        // 另一裝置持輸入權時拒絕代按；剛有終端直接輸入時回 TerminalBusy；
        // 寬限期內（tool_confirmation_pending 且尚無卡片）input_state 必為 Waiting 且 steer 擋住插入。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_253);
        runtime.set_screen_drive_timings_for_test(400, 0);
        // 讓另一台裝置 "other-cred" 握著輸入權。
        runtime.attend(Attendee {
            id: "att-other".into(),
            device: "other-cred".into(),
            name: "另一台设备".into(),
            agent: None,
            client: None,
            active: true,
            since: 1,
            page: Some("page-other".into()),
            owner_key: None,
        });
        runtime.claim_control("att-other", true);

        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let prompt = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt),
            40_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        // 1. 非持權裝置作答 → InputControl（409）且零按鍵；未帶 page/ownerKey 亦給清楚升級／刷新提示。
        let legacy_err = crate::approvals::answer_with_auth(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "other-cred",
                page: None,
                owner_key: None,
            }),
        )
        .unwrap_err();
        match legacy_err {
            crate::approvals::AnswerError::InputControl(msg) => {
                assert!(
                    msg.contains("刷新") || msg.contains("更新客户端"),
                    "未帶 page/ownerKey 時應提示刷新或更新用戶端：{msg}"
                );
            }
            other => panic!("預期 InputControl，實際為 {other:?}"),
        }
        let err = crate::approvals::answer_with_auth(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "my-cred",
                page: Some("page-me"),
                owner_key: None,
            }),
        )
        .unwrap_err();
        assert!(matches!(
            err,
            crate::approvals::AnswerError::InputControl(_)
        ));
        assert!(captured.0.lock().unwrap().is_empty());

        // 2. 持權裝置剛在終端直接送鍵 → 1.5 秒冷卻內回 TerminalBusy（409）且零按鍵。
        runtime.input("att-other", b"\x1b[B").unwrap();
        let before_len = captured.0.lock().unwrap().len();
        let busy_err = crate::approvals::answer_with_auth(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "other-cred",
                page: Some("page-other"),
                owner_key: None,
            }),
        )
        .unwrap_err();
        assert!(matches!(
            busy_err,
            crate::approvals::AnswerError::TerminalBusy(_)
        ));
        assert_eq!(captured.0.lock().unwrap().len(), before_len);

        // 3. 清空卡片與畫面，送入剛到達的 tool_confirmation_pending statusLine（寬限期 1200ms 內）
        //    驗證 queue::input_state 必為 Waiting，且模擬 steer / team assign --now 走 submit_if 必須被擋住零按鍵！
        let mut fixture = fixture;
        fixture.manager.native = Arc::new(
            Native::new(
                fixture._directory.path().join("claude"),
                fixture._directory.path().join("codex"),
            )
            .with_agy_dir(fixture._directory.path().join("agy")),
        );
        runtime.approvals.lock().unwrap().clear();
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        let runtime_id = runtime.info.lock().unwrap().id.clone();
        let sl_dir = fixture.manager.statusline_dir().unwrap();
        fs::create_dir_all(&sl_dir).unwrap();
        let ts = now();
        fs::write(
            sl_dir.join(format!("{runtime_id}.json")),
            json!({
                "product": "antigravity",
                "at": ts,
                "agent_state": "tool_use",
                "tool_confirmation_pending": true,
                "conversation_id": BOUND,
            })
            .to_string(),
        )
        .unwrap();
        let (cli_st, detail) = fixture.manager.cli_view(&runtime);
        assert_eq!(cli_st, CliState::Waiting);
        assert!(detail.wait_grace_since.is_some());
        assert_eq!(
            crate::queue::input_state(&fixture.manager, &runtime),
            CliState::Waiting,
            "確認寬限期內 input_state 必須是 Waiting 以擋住插入與轉向"
        );
        let len_before_steer = captured.0.lock().unwrap().len();
        let steered = runtime
            .submit_if("改做另一件事", || {
                crate::queue::input_state(&fixture.manager, &runtime) != CliState::Waiting
            })
            .unwrap();
        assert!(!steered, "寬限期內插入當前回合與轉向必須被擋住");
        assert_eq!(captured.0.lock().unwrap().len(), len_before_steer);
    }

    #[test]
    fn acting_leader_can_answer_member_agy_screen_approval_and_off_duty_is_rejected() {
        let fixture = fixture();
        let member_captured = Captured::default();
        let member_rt = live(&fixture, &member_captured, Some(424_260), 1);
        member_rt.info.lock().unwrap().agent = "agy".into();
        *member_rt.size.lock().unwrap() = (120, 36);
        let member_id = member_rt.info.lock().unwrap().id.clone();

        let primary_captured = Captured::default();
        let primary_rt = live(&fixture, &primary_captured, Some(424_261), 1);
        let primary_id = primary_rt.info.lock().unwrap().id.clone();

        let deputy_captured = Captured::default();
        let deputy_rt = live(&fixture, &deputy_captured, Some(424_262), 1);
        let deputy_id = deputy_rt.info.lock().unwrap().id.clone();

        {
            let mut live_map = fixture.manager.live.lock().unwrap();
            live_map.insert(member_id.clone(), Arc::clone(&member_rt));
            live_map.insert(primary_id.clone(), Arc::clone(&primary_rt));
            live_map.insert(deputy_id.clone(), Arc::clone(&deputy_rt));
        }

        // 建立活躍團隊並設代理統籌當值（phase = 'active', effective_holder_id = deputy_id）。
        {
            let db = fixture.store.0.lock().unwrap();
            let ts = now() as i64;
            db.execute(
                "INSERT INTO teams (id, project_id, name, created_at, updated_at, auto_worktree, notify_leader, idle_sleep_minutes)
                 VALUES ('team-acting-agy', ?1, '代理审批团队', ?2, ?2, 0, 0, 0)",
                rusqlite::params![fixture.project_id, ts],
            )
            .unwrap();
            for (sid, name, role, sort_order) in [
                (&primary_id, "原统筹", "leader", 0_i64),
                (&member_id, "后端", "member", 1_i64),
                (&deputy_id, "临时统筹", "acting_leader", 2_i64),
            ] {
                db.execute(
                    "INSERT INTO team_members (team_id, session_id, display_name, role, use_worktree, sort_order, agent, args_json)
                     VALUES ('team-acting-agy', ?1, ?2, ?3, 0, ?4, 'agy', '[]')",
                    rusqlite::params![sid, name, role, sort_order],
                )
                .unwrap();
            }
            db.execute(
                "INSERT INTO team_leader_terms (term_id, team_id, primary_session_id, deputy_session_id, phase, effective_holder_id, epoch, start_request_id, created_at, started_at)
                 VALUES ('term-acting-agy', 'team-acting-agy', ?1, ?2, 'active', ?2, 1, 'req-1', ?3, ?3)",
                rusqlite::params![primary_id, deputy_id, ts],
            )
            .unwrap();
        }

        // 成員會話被 Mac 握著；原統籌由原統籌頁握著；代理統籌由代理統籌頁握著。
        member_rt.attend(Attendee {
            id: "att-mac-member".into(),
            device: "mac-cred".into(),
            name: "Mac".into(),
            agent: None,
            client: None,
            active: true,
            since: 1,
            page: Some("mac-member-page".into()),
            owner_key: Some("mac-owner".into()),
        });
        member_rt.claim_control("att-mac-member", true);

        primary_rt.attend(Attendee {
            id: "att-primary".into(),
            device: "primary-cred".into(),
            name: "原统筹设备".into(),
            agent: None,
            client: None,
            active: true,
            since: 1,
            page: Some("primary-page".into()),
            owner_key: Some("primary-owner".into()),
        });
        primary_rt.claim_control("att-primary", true);

        deputy_rt.attend(Attendee {
            id: "att-deputy".into(),
            device: "deputy-cred".into(),
            name: "代理统筹设备".into(),
            agent: None,
            client: None,
            active: true,
            since: 1,
            page: Some("deputy-page".into()),
            owner_key: Some("deputy-owner".into()),
        });
        deputy_rt.claim_control("att-deputy", true);

        append_screen_bytes(
            &member_rt,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let prompt = member_rt.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &member_rt,
            Some(prompt),
            40_000,
        ));
        let card = crate::approvals::first(&member_rt).unwrap();

        // 1. 原統籌已不當值：握著原統籌輸入權仍被拒，零按鍵。
        let off_duty_err = crate::approvals::answer_with_auth(
            &fixture.store,
            &member_rt,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "primary-cred",
                page: Some("primary-page"),
                owner_key: Some("primary-owner"),
            }),
        )
        .unwrap_err();
        assert!(matches!(
            off_duty_err,
            crate::approvals::AnswerError::InputControl(_)
        ));
        assert!(member_captured.0.lock().unwrap().is_empty());

        // 2. 非當值的第三台裝置被拒，零按鍵。
        let stranger_err = crate::approvals::answer_with_auth(
            &fixture.store,
            &member_rt,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "stranger-cred",
                page: Some("stranger-page"),
                owner_key: Some("stranger-owner"),
            }),
        )
        .unwrap_err();
        assert!(matches!(
            stranger_err,
            crate::approvals::AnswerError::InputControl(_)
        ));
        assert!(member_captured.0.lock().unwrap().is_empty());

        // 3. 模擬休假生效後原統籌會話被收掉（不再執行）：先切到交接凍結中（returning）應被拒，切回 active 後代理統籌頁作答應成功！
        primary_rt.info.lock().unwrap().status = "ended".into();
        fixture.manager.live.lock().unwrap().remove(&primary_id);

        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_terms SET phase = 'returning', effective_holder_id = NULL WHERE term_id = 'term-acting-agy'",
                [],
            )
            .unwrap();
        let frozen_err = crate::approvals::answer_with_auth(
            &fixture.store,
            &member_rt,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "deputy-cred",
                page: Some("deputy-page"),
                owner_key: Some("deputy-owner"),
            }),
        )
        .unwrap_err();
        assert!(matches!(
            frozen_err,
            crate::approvals::AnswerError::InputControl(_)
        ));
        assert!(member_captured.0.lock().unwrap().is_empty());

        fixture
            .store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE team_leader_terms SET phase = 'active', effective_holder_id = ?1 WHERE term_id = 'term-acting-agy'",
                rusqlite::params![deputy_id],
            )
            .unwrap();
        // 模擬 agy 收到確認鍵（\r）後清掉審批面板，使終端畫面審批完整收尾並回 Ok(())。
        let screen_rt = Arc::clone(&member_rt);
        let screen_cap = member_captured.clone();
        let watcher = std::thread::spawn(move || {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while std::time::Instant::now() < deadline {
                if screen_cap.0.lock().unwrap().contains(&b'\r') {
                    append_screen_bytes(&screen_rt, b"\x1b[2J\x1b[H> ");
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        });
        crate::approvals::answer_with_auth(
            &fixture.store,
            &member_rt,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
            false,
            Some(crate::approvals::ApprovalAuth {
                sessions: &fixture.manager,
                credential_id: "deputy-cred",
                page: Some("deputy-page"),
                owner_key: Some("deputy-owner"),
            }),
        )
        .expect("原統籌結束、代理統籌當值時，握著代理統籌輸入權應可作答成員 agy 審批卡");
        watcher.join().unwrap();
        assert!(
            member_captured.0.lock().unwrap().contains(&b'\r'),
            "代理統籌作答後應已向成員 PTY 送出確認鍵"
        );
    }

    #[test]
    fn agy_screen_approval_rejects_stale_fingerprint_without_sending_keys() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = live(&fixture, &captured, Some(424_248), 1);
        runtime.info.lock().unwrap().agent = "agy".into();
        *runtime.size.lock().unwrap() = (120, 36);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );

        let cmd_prompt = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(cmd_prompt),
            20_000,
        ));
        let first = crate::approvals::first(&runtime).unwrap();

        // 終端畫面已切換成另一個確認（.env 修改）—— 舊請求的指紋不再符合！
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-edit.bin"),
        );

        let err = crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &first.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            None,
        )
        .unwrap_err();
        assert!(matches!(err, crate::approvals::AnswerError::Stale(_)));
        assert!(
            captured.0.lock().unwrap().is_empty(),
            "畫面指紋不符時絕不可送出任何按鍵"
        );
        // 拒按同時已自動同步為新的 .env 編輯審批卡。
        let refreshed = crate::approvals::first(&runtime).expect("應自動同步為新提示");
        assert_ne!(refreshed.id, first.id);
        assert_eq!(refreshed.tool, "Edit");
    }

    #[test]
    fn agy_screen_approval_terminal_dismissal_suppresses_until_prompt_changes() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = live(&fixture, &captured, Some(424_249), 1);
        runtime.info.lock().unwrap().agent = "agy".into();
        *runtime.size.lock().unwrap() = (120, 36);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );

        let cmd_prompt = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(cmd_prompt.clone()),
            30_000,
        ));
        let first = crate::approvals::first(&runtime).unwrap();

        // 點「在终端里选」：不送鍵、收起卡片，且同一指紋再次同步時不得重新彈出。
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &first.id,
            crate::approvals::Decision::Terminal,
            None,
            None,
            None,
        )
        .unwrap();
        assert!(captured.0.lock().unwrap().is_empty());
        assert!(crate::approvals::first(&runtime).is_none());
        assert!(!crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(cmd_prompt),
            30_500,
        ));
        assert!(crate::approvals::first(&runtime).is_none());

        // 換成不同指紋的新提問（透過通用 Cli trait 解析）：立刻恢復建卡。
        let ask_prompt = crate::harness::cli::of("agy")
            .unwrap()
            .screen_prompt(
                include_bytes!("harness/agy/testdata/1.5.26-question-single.bin"),
                36,
                120,
            )
            .unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(ask_prompt),
            31_000,
        ));
        let next = crate::approvals::first(&runtime).expect("新提示應立即建卡");
        assert_eq!(next.tool, "ask_question");
        assert_eq!(next.questions.len(), 1);
    }

    #[test]
    fn agy_screen_approval_write_in_transition_preserves_card_and_uncertain_never_records_decided()
    {
        // EnterWriteIn 進入 Write-in 中間畫面（新指紋）期間，背景呼叫 sync_screen_approval
        // 不得把原卡記成 Outcome::Terminal 收場，也不得為 Write-in 畫面另建第二張暫時卡。
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_254);
        runtime.set_screen_drive_timings_for_test(400, 0);

        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-question-zh-single.bin"),
        );
        let q1 = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(q1),
            50_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        let store_for_cb = Arc::clone(&fixture.store);
        let sync_changed_during_wi = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let sync_changed_cb = Arc::clone(&sync_changed_during_wi);
        let card_id_for_cb = card.id.clone();
        let cur = Arc::new(AtomicUsize::new(0));
        let in_write_in = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let sent = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\x1b[B" {
                let next = cur.fetch_add(1, Ordering::Relaxed) + 1;
                let opts = ["登录页面", "搜索功能", "深色主题", "Write-in..."];
                let mut f = String::from(
                    "\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────\r\n\
                     Question 1/2: 请选择本次优先实现的功能？\r\n",
                );
                for (i, label) in opts.iter().enumerate() {
                    let prefix = if i == next { "> " } else { "  " };
                    f.push_str(&format!("{prefix}{}. {label}\r\n", i + 1));
                }
                f.push_str("  ↑/↓ Navigate · → Next · enter Select · esc Skip\r\n");
                append_screen_bytes(rt, f.as_bytes());
            } else if bytes == b"\r" && !in_write_in.load(Ordering::Relaxed) {
                in_write_in.store(true, Ordering::Relaxed);
                // 進入同題（1/2）的 Write-in 自由輸入畫面（指紋不同於原選項畫面）。
                append_screen_bytes(
                    rt,
                    concat!(
                        "\x1b[2J\x1b[HQuestion\r\n",
                        "────────────────────────────────────────\r\n",
                        "Question 1/2: 请选择本次优先实现的功能？\r\n",
                        "  Your answer:\r\n",
                        "  enter Submit · esc Back\r\n",
                    )
                    .as_bytes(),
                );
                let wi_prompt = rt.screen_prompt().expect("應解析為 1/2 Write-in 過渡畫面");
                assert!(wi_prompt.write_in_mode);
                // 模擬背景 tap-screen-sync 在 Write-in 過渡畫面觸發同步：絕不可收場原卡或建暫時卡！
                let changed = crate::approvals::sync_screen_approval(
                    &store_for_cb,
                    rt,
                    Some(wi_prompt),
                    50_100,
                );
                sync_changed_cb.store(changed, Ordering::Relaxed);
                let still_same = crate::approvals::first(rt).expect("過渡期間原卡不得被移除");
                assert_eq!(still_same.id, card_id_for_cb);
            } else if bytes == b"\r" {
                // 最終提交後離開提問面板。
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                );
            } else {
                // 文字回顯：仍停在同一題 Write-in 畫面。
                append_screen_bytes(rt, b" ");
            }
        });

        let mut answers = serde_json::Map::new();
        answers.insert("请选择本次优先实现的功能？".into(), json!("自定义方案"));
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Answer,
            None,
            Some(&answers),
            None,
        )
        .expect("EnterWriteIn 全程應順利完成");
        assert!(
            !sync_changed_during_wi.load(Ordering::Relaxed),
            "Write-in 過渡期間 sync_screen_approval 不得改動或新建暫時卡"
        );
        assert!(crate::approvals::first(&runtime).is_none());
        assert!(sent
            .lock()
            .unwrap()
            .iter()
            .any(|b| b == "自定义方案".as_bytes()));

        // commit_final_key 逾時未見畫面離開時，待收場卡片的 outcome 必須是 Uncertain，
        // 絕不保留預寫的 Decided（以免團隊時間線誤記「已允许」或「已拒绝权限请求，任务已暂停」）。
        let runtime2 = agy_live(&fixture, &Captured::default(), 424_255);
        runtime2.set_screen_drive_timings_for_test(150, 0);
        append_screen_bytes(
            &runtime2,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let cmd = runtime2.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime2,
            Some(cmd),
            60_000,
        ));
        let cmd_card = crate::approvals::first(&runtime2).unwrap();
        // 模擬送出拒絕最終鍵後畫面不動逾時：直接呼叫 drive_screen_approval 檢查 outcome 已被改寫成 Uncertain。
        let err = runtime2
            .drive_screen_approval(
                &cmd_card.id,
                cmd_card.screen_fingerprint.as_deref().unwrap(),
                crate::approvals::ScreenActionRequest {
                    decision: crate::approvals::Decision::Allow,
                    reason: None,
                    answers: None,
                    option_index: Some(0),
                    allow_persist: false,
                },
                || Ok(()),
            )
            .unwrap_err();
        assert!(matches!(err, crate::approvals::AnswerError::Uncertain(_)));
        let recorded = runtime2
            .approvals
            .lock()
            .unwrap()
            .iter()
            .find(|p| p.id == cmd_card.id)
            .and_then(|p| p.outcome().cloned());
        assert_eq!(
            recorded,
            Some(crate::approvals::Outcome::Uncertain),
            "送鍵逾時未離開時必須覆寫為 Outcome::Uncertain，不得殘留 Outcome::Decided"
        );
    }

    #[test]
    fn agy_screen_approval_waits_for_real_quiet_window_before_final_key() {
        // 啟用真實 100ms 安靜期，期間背景持續輸出重畫；確認必須等最後一次輸出後安靜滿 100ms 才送最終 Enter。
        let fixture = fixture();
        let runtime = agy_live(&fixture, &Captured::default(), 424_256);
        runtime.set_screen_drive_timings_for_test(600, 100);
        append_screen_bytes(
            &runtime,
            include_bytes!("harness/agy/testdata/1.5.26-confirm-command.bin"),
        );
        let cmd = runtime.screen_prompt().unwrap();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(cmd),
            70_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        let final_sent_at = Arc::new(Mutex::new(None::<std::time::Instant>));
        let final_sent_cb = Arc::clone(&final_sent_at);
        let _sent = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\r" {
                *final_sent_cb.lock().unwrap() = Some(std::time::Instant::now());
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                );
            }
        });

        let last_redraw_at = Arc::new(Mutex::new(std::time::Instant::now()));
        let last_redraw_bg = Arc::clone(&last_redraw_at);
        let rt_bg = Arc::clone(&runtime);
        let redrawer = std::thread::spawn(move || {
            for _ in 0..4 {
                std::thread::sleep(std::time::Duration::from_millis(35));
                let mut frame = b"\x1b[2J\x1b[H".to_vec();
                frame.extend_from_slice(include_bytes!(
                    "harness/agy/testdata/1.5.26-confirm-command.bin"
                ));
                append_screen_bytes(&rt_bg, &frame);
                *last_redraw_bg.lock().unwrap() = std::time::Instant::now();
            }
        });

        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Allow,
            None,
            None,
            Some(0),
        )
        .expect("畫面安靜後應成功送鍵收場");
        redrawer.join().unwrap();

        let sent_ts = final_sent_at.lock().unwrap().expect("應已送出最終 Enter");
        let redraw_ts = *last_redraw_at.lock().unwrap();
        assert!(
            sent_ts >= redraw_ts + std::time::Duration::from_millis(85),
            "最終確認鍵必須在最後一次重畫安靜窗口後才送出（差值：{:?}）",
            sent_ts.saturating_duration_since(redraw_ts)
        );

        // 會話快照照通用 Cli::uses_screen_approvals() 回報 cli.screenApprovals，不分支 CLI ID。
        runtime.observe_cli(CliState::Waiting, Default::default(), now());
        let agy_snap = runtime.snapshot();
        assert_eq!(agy_snap["cli"]["screenApprovals"], json!(true));

        let claude_rt = live(&fixture, &Captured::default(), Some(424_257), 1);
        claude_rt.info.lock().unwrap().agent = "claude".into();
        claude_rt.observe_cli(CliState::Waiting, Default::default(), now());
        let claude_snap = claude_rt.snapshot();
        assert!(claude_snap["cli"]["screenApprovals"].is_null());
    }

    #[test]
    fn devices_list_who_is_watching_and_who_types() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        let mut events = runtime.events.subscribe();
        let page = |id: &str, device: &str| Attendee {
            id: id.into(),
            device: device.into(),
            name: format!("{device} 的名字"),
            agent: None,
            client: (device == "phone").then(|| "主屏幕 App".to_string()),
            active: false,
            since: 1,
            page: None,
            owner_key: None,
        };
        runtime.attend(page("me", "phone"));
        assert!(matches!(events.try_recv(), Ok(Event::Devices)));
        runtime.attend(page("desk", "mac"));
        assert!(matches!(events.try_recv(), Ok(Event::Devices)));
        // 正在輸入的是 writable 裡的 "me"
        let message = runtime.devices_message();
        let items = message["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0]["controlling"], true);
        assert_eq!(items[1]["controlling"], false);
        assert_eq!(items[1]["name"], "mac 的名字");
        // 頁面自己說的種類照樣交給頁面（沒說的是 null）。
        assert_eq!(items[0]["client"], "主屏幕 App");
        assert!(items[1]["client"].is_null());
        // 回報正在看：變了才通知
        while events.try_recv().is_ok() {}
        runtime.presence("desk", true);
        assert!(matches!(events.try_recv(), Ok(Event::Devices)));
        runtime.presence("desk", true);
        assert!(events.try_recv().is_err());
        assert_eq!(runtime.devices_message()["items"][1]["active"], true);
        // 走了就不在清單裡
        runtime.leave("desk");
        assert_eq!(
            runtime.devices_message()["items"].as_array().unwrap().len(),
            1
        );
    }

    #[test]
    fn a_page_back_from_a_dropped_network_replaces_its_old_connection() {
        let fixture = fixture();
        let mut runtime = writable(&fixture, &Captured::default());
        // 一次交接送兩則（請舊的斷開、輸入權換連線）：測試用的那一份只留一則，換成夠大的。
        Arc::get_mut(&mut runtime).unwrap().events = broadcast::channel(16).0;
        let mut events = runtime.events.subscribe();
        let page = |id: &str, device: &str, page: Option<&str>| Attendee {
            id: id.into(),
            device: device.into(),
            name: format!("{device} 的名字"),
            agent: None,
            client: None,
            active: false,
            since: 1,
            page: page.map(str::to_string),
            owner_key: None,
        };
        let drain = |events: &mut broadcast::Receiver<Event>| {
            let mut got = Vec::new();
            while let Ok(event) = events.try_recv() {
                got.push(match event {
                    Event::Replaced(id) => format!("replaced {id}"),
                    Event::Control => "control".into(),
                    Event::Devices => "devices".into(),
                    _ => "other".into(),
                });
            }
            got
        };
        let ids = |runtime: &Runtime| -> Vec<String> {
            runtime.devices_message()["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| item["id"].as_str().unwrap().to_string())
                .collect()
        };
        let holder = |runtime: &Runtime| runtime.controller.lock().unwrap().clone();
        // 手機上那一頁的連線 "me" 握著輸入權（writable 裡的），電腦上另一頁在看。
        assert!(!runtime.attend(page("me", "phone", Some("tab-1"))));
        assert!(!runtime.attend(page("desk", "mac", Some("tab-2"))));
        assert_eq!(drain(&mut events), ["devices", "devices"]);

        // 手機的網路斷掉、那一頁重新連上（後端還以為 "me" 連著）：輸入權交給新的連線，舊的請它斷開、不在清單裡。
        assert!(runtime.attend(page("me-again", "phone", Some("tab-1"))));
        assert_eq!(holder(&runtime).as_deref(), Some("me-again"));
        assert_eq!(drain(&mut events), ["replaced me", "control"]);
        assert_eq!(ids(&runtime), ["desk", "me-again"]);
        assert_eq!(runtime.devices_message()["items"][1]["controlling"], true);
        // 識別碼不交給頁面。
        assert!(runtime.devices_message()["items"][1].get("page").is_none());
        // 舊的那條之後真的中斷（stream.rs 的 Attachment 收掉時）：輸入權不放掉，清單也不變、不再通知。
        runtime.leave("me");
        assert_eq!(ids(&runtime), ["desk", "me-again"]);
        assert!(drain(&mut events).is_empty());

        // 別的憑據帶著同樣的識別碼：不算同一頁，拿不到輸入權，也不會斷開別人的連線。
        assert!(!runtime.attend(page("stranger", "mac", Some("tab-1"))));
        assert_eq!(holder(&runtime).as_deref(), Some("me-again"));
        assert_eq!(drain(&mut events), ["devices"]);
        assert_eq!(ids(&runtime), ["desk", "me-again", "stranger"]);

        // 同一頁的舊連線沒握著輸入權：只拿掉清單裡的那一筆，輸入權不動。
        assert!(!runtime.attend(page("desk-again", "mac", Some("tab-2"))));
        assert_eq!(holder(&runtime).as_deref(), Some("me-again"));
        assert_eq!(drain(&mut events), ["replaced desk", "devices"]);
        assert_eq!(ids(&runtime), ["me-again", "stranger", "desk-again"]);

        // 沒帶識別碼的舊頁面照以前：不換掉誰，也不會被換掉。
        *runtime.controller.lock().unwrap() = Some("old".into());
        assert!(!runtime.attend(page("old", "phone", None)));
        assert!(!runtime.attend(page("old-again", "phone", None)));
        assert_eq!(holder(&runtime).as_deref(), Some("old"));
        assert_eq!(
            ids(&runtime),
            ["me-again", "stranger", "desk-again", "old", "old-again"]
        );
    }

    #[test]
    fn relayed_pages_are_listed_as_their_own_devices_and_say_which_server_relays_them() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        *runtime.controller.lock().unwrap() = None;
        let page = |id: &str, device: &str| Attendee {
            id: id.into(),
            device: device.into(),
            name: "构建机上的 Tap-Code".into(),
            agent: None,
            client: Some("Tap-Code 应用".into()),
            active: true,
            since: 0,
            page: Some(format!("{id}-page")),
            owner_key: None,
        };
        let relayed = |device: &str, name: &str| Relayed {
            device: device.into(),
            name: Some(name.into()),
            via: "构建机上的 Tap-Code".into(),
        };
        // 直連的 Mac，與經同一台中轉的兩台手機（中轉那台在這裡是同一把憑據）。
        runtime.attend(Attendee {
            name: "Mac".into(),
            ..page("mac", "mac-cred")
        });
        runtime.attend_from(
            page("phone", "relay-cred"),
            Some(relayed("phone-dev", "iPhone")),
        );
        runtime.attend_from(page("pad", "relay-cred"), Some(relayed("pad-dev", "iPad")));
        let devices = runtime.devices_message();
        let items = devices["items"].as_array().unwrap();
        let find = |id: &str| items.iter().find(|item| item["id"] == id).unwrap().clone();
        assert_eq!(find("mac")["device"], "mac-cred");
        assert_eq!(find("mac")["name"], "Mac");
        assert!(find("mac").get("via").is_none());
        // 經中轉的各自算一台、寫自己的名稱與經哪台中轉。
        assert_eq!(find("phone")["device"], "relay-cred:phone-dev");
        assert_eq!(find("phone")["name"], "iPhone");
        assert_eq!(find("phone")["via"], "构建机上的 Tap-Code");
        assert_eq!(find("pad")["device"], "relay-cred:pad-dev");
        assert_ne!(find("phone")["device"], find("pad")["device"]);
        // 離開的頁面不留下中轉的記錄。
        runtime.leave("phone");
        assert!(runtime
            .attendees
            .lock()
            .unwrap()
            .relayed
            .get("phone")
            .is_none());
        // 同一頁經中轉重新連上（網路斷掉）：換掉的舊連線一起拿掉。
        runtime.attend_from(
            Attendee {
                id: "pad-again".into(),
                page: Some("pad-page".into()),
                ..page("pad-again", "relay-cred")
            },
            Some(relayed("pad-dev", "iPad")),
        );
        let attendees = runtime.attendees.lock().unwrap();
        assert!(attendees.relayed.get("pad").is_none());
        assert!(attendees.relayed.get("pad-again").is_some());
    }

    #[test]
    fn http_input_goes_only_to_the_page_or_device_that_holds_control() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        *runtime.controller.lock().unwrap() = None;
        let page = |id: &str, device: &str| Attendee {
            id: id.into(),
            device: device.into(),
            name: id.into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: Some(format!("{id}-page")),
            owner_key: Some(format!("{id}-owner")),
        };
        let relayed = |device: &str| Relayed {
            device: device.into(),
            name: None,
            via: "构建机".into(),
        };
        let check =
            |credential: &str, relay: Option<&str>, page: Option<&str>, owner: Option<&str>| {
                runtime.verify_http_input(HttpInputAuth {
                    credential_id: credential,
                    relay_device: relay,
                    page,
                    owner_key: owner,
                })
            };
        // 沒有人握著、也沒保留：誰都可以排（新開的會話、派給另一個會話的任務）。
        assert_eq!(check("mac-cred", None, None, None), Ok(()));
        runtime.attend(page("mac", "mac-cred"));
        runtime.attend_from(page("phone", "relay-cred"), Some(relayed("phone-dev")));
        runtime.attend_from(page("pad", "relay-cred"), Some(relayed("pad-dev")));
        runtime.claim_control("mac", false);

        // 直連的 Mac 握著：帶識別碼的照頁面核對，沒帶的照裝置核對。
        assert_eq!(
            check("mac-cred", None, Some("mac-page"), Some("mac-owner")),
            Ok(())
        );
        assert_eq!(check("mac-cred", None, None, None), Ok(()));
        assert_eq!(
            check(
                "relay-cred",
                Some("phone-dev"),
                Some("phone-page"),
                Some("phone-owner")
            ),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            check("relay-cred", Some("phone-dev"), None, None),
            Err(LeaderControlDenial::Occupied)
        );

        // 經中轉的手機接管：直連的 Mac（帶不帶識別碼）與經同一台中轉的另一台都不能送。
        runtime.claim_control("phone", true);
        assert_eq!(
            check("mac-cred", None, Some("mac-page"), Some("mac-owner")),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            check("mac-cred", None, None, None),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            check("relay-cred", Some("pad-dev"), None, None),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            check("relay-cred", None, None, None),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(check("relay-cred", Some("phone-dev"), None, None), Ok(()));
        assert_eq!(
            check(
                "relay-cred",
                Some("phone-dev"),
                Some("phone-page"),
                Some("phone-owner")
            ),
            Ok(())
        );
        // 同一把憑據、別頁的識別碼：不是握著的那一頁。
        assert_eq!(
            check(
                "relay-cred",
                Some("phone-dev"),
                Some("pad-page"),
                Some("pad-owner")
            ),
            Err(LeaderControlDenial::Occupied)
        );

        // 握著的手機斷線：保留給它，別台都不能送；它自己（串流還沒接回來）照樣可以送。
        runtime.leave("phone");
        assert_eq!(
            check("mac-cred", None, None, None),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            check("mac-cred", None, Some("mac-page"), Some("mac-owner")),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            check("relay-cred", Some("pad-dev"), None, None),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            check(
                "relay-cred",
                Some("pad-dev"),
                Some("pad-page"),
                Some("pad-owner")
            ),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(check("relay-cred", Some("phone-dev"), None, None), Ok(()));
        assert_eq!(
            check(
                "relay-cred",
                Some("phone-dev"),
                Some("phone-page"),
                Some("phone-owner")
            ),
            Ok(())
        );
        // 直連的握著輸入權的頁面斷線：同一個憑據（更新前的用戶端、腳本）照樣可以送。
        runtime.claim_control("mac", true);
        runtime.leave("mac");
        assert_eq!(check("mac-cred", None, None, None), Ok(()));
        assert_eq!(
            check("relay-cred", Some("phone-dev"), None, None),
            Err(LeaderControlDenial::Reserved)
        );
    }

    #[test]
    fn a_socket_waiting_for_its_kick_notification_cannot_claim_control_again() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        let attendee = |id: &str, owner: &str| Attendee {
            id: id.into(),
            device: "shared-token".into(),
            name: id.into(),
            agent: None,
            client: None,
            active: false,
            since: 0,
            page: Some(id.into()),
            owner_key: Some(owner.into()),
        };
        runtime.attend(attendee("me", "phone"));
        runtime.attend(attendee("other", "desk"));
        runtime.claim_control("me", true);
        runtime.kick("other", "me");
        // 這一刻接收 Kick 的 socket 可能尚未退出，但所有寫入資格必須立即失效。
        runtime.claim_control("me", true);
        assert_eq!(runtime.control_state("me"), (false, false, false));
        runtime.attend(attendee("new", "phone"));
        runtime.claim_control("new", false);
        assert_eq!(runtime.control_state("new"), (false, false, false));
        runtime.claim_control("other", false);
        assert_eq!(runtime.control_state("other"), (true, true, false));
    }

    #[test]
    fn team_leader_input_checks_holder_reserved_unclaimed_and_legacy_requests() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        // `writable()` 預設將 `controller` 設為 `Some("me")`，明確清空以建立無持有者的初始狀態。
        *runtime.controller.lock().unwrap() = None;

        let mk = |id: &str, device: &str, page: Option<&str>, owner: Option<&str>| Attendee {
            id: id.into(),
            device: device.into(),
            name: id.into(),
            agent: None,
            client: None,
            active: false,
            since: 0,
            page: page.map(str::to_owned),
            owner_key: owner.map(str::to_owned),
        };
        let auth = |cred: &'static str,
                    page: Option<&'static str>,
                    owner: Option<&'static str>,
                    freshly_woken: bool| LeaderInputAuth {
            credential_id: cred,
            page,
            owner_key: owner,
            freshly_woken,
        };

        // 1. 尚無任何裝置持有或保留輸入權：不帶識別的舊請求放行，帶識別的新請求照一般會話規則回 Unclaimed；剛喚醒首則放行。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", None, None, false)),
            Ok(())
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a"), false)),
            Err(LeaderControlDenial::Unclaimed)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a"), true)),
            Ok(())
        );

        // 2. 裝置 A 的 tab-1 取得輸入權後：必須 `device`、`page`、`owner_key` 三者皆與持有者一致才放行。
        runtime.attend(mk("att-a1", "cred-a", Some("tab-1"), Some("own-a")));
        runtime.attend(mk("att-a2", "cred-a", Some("tab-2"), Some("own-a")));
        runtime.attend(mk(
            "att-a-other-dev",
            "cred-a",
            Some("tab-1"),
            Some("own-a2"),
        ));
        runtime.attend(mk("att-b1", "cred-b", Some("tab-1"), Some("own-b")));
        runtime.claim_control("att-a1", false);

        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a"), false)),
            Ok(())
        );
        // 同一裝置同一頁斷網重連換號後，三者不變，繼續放行。
        assert!(runtime.attend(mk(
            "att-a1-reconnected",
            "cred-a",
            Some("tab-1"),
            Some("own-a")
        )));
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a"), false)),
            Ok(())
        );
        // 同憑據同 owner_key 但不同分頁（tab-2）：拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-2"), Some("own-a"), false)),
            Err(LeaderControlDenial::Occupied)
        );
        // 同憑據同 page 但不同安裝（own-a2）或缺少 owner_key：與 `attend` 一致，拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a2"), false)),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), None, false)),
            Err(LeaderControlDenial::Occupied)
        );
        // 不同憑據或舊請求不帶識別：一律拒絕；即使標記 freshly_woken 但已被接管也拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", Some("tab-1"), Some("own-a"), false)),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", None, None, false)),
            Err(LeaderControlDenial::Occupied)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", Some("tab-1"), Some("own-b"), true)),
            Err(LeaderControlDenial::Occupied)
        );

        // 3. 控制裝置暫時離線（leave 保留 last_owner）：未接管前，觀看裝置與舊請求一律回 Reserved。
        runtime.leave("att-a1-reconnected");
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", Some("tab-1"), Some("own-b"), false)),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", None, None, false)),
            Err(LeaderControlDenial::Reserved)
        );

        // 4. 裝置 B 接管後再被斷開（kick 清除 last_owner）：回到完全無人持有，新請求回 Unclaimed、舊請求放行。
        runtime.claim_control("att-b1", true);
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", Some("tab-1"), Some("own-b"), false)),
            Ok(())
        );
        runtime.kick("att-a2", "att-b1");
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-2"), Some("own-a"), false)),
            Err(LeaderControlDenial::Unclaimed)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", None, None, false)),
            Ok(())
        );
    }

    #[test]
    fn team_leader_input_allows_offline_reserved_same_installation_and_rejects_others() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        *runtime.controller.lock().unwrap() = None;

        let mk = |id: &str, device: &str, page: Option<&str>, owner: Option<&str>| Attendee {
            id: id.into(),
            device: device.into(),
            name: id.into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: page.map(str::to_owned),
            owner_key: owner.map(str::to_owned),
        };
        let auth = |cred: &'static str,
                    page: Option<&'static str>,
                    owner: Option<&'static str>,
                    freshly_woken: bool| LeaderInputAuth {
            credential_id: cred,
            page,
            owner_key: owner,
            freshly_woken,
        };

        // 1. 直連裝置 A（cred-a + own-a）取得輸入權後串流離線，輸入權保留給該安裝。
        assert!(runtime.attend_from_with_acquire(
            mk("att-a1", "cred-a", Some("tab-1"), Some("own-a")),
            None,
            true,
        ));
        runtime.leave("att-a1");

        // 同一台裝置、同一個安裝（含用戶端更新或重開新分頁換了 page）：放行。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-a"), false)),
            Ok(())
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-new"), Some("own-a"), false)),
            Ok(())
        );
        // 同一把憑據但不同安裝或未帶 owner_key：拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), Some("own-b"), false)),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", Some("tab-1"), None, false)),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-a", None, None, false)),
            Err(LeaderControlDenial::Reserved)
        );
        // 不同憑據（即使偽造相同 owner_key）：拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-b", Some("tab-1"), Some("own-a"), false)),
            Err(LeaderControlDenial::Reserved)
        );

        // 2. 經同一台中轉（relay-cred）的兩台裝置：中轉已將各自本機憑據雜湊進 page 與 ownerKey。
        runtime.attend_from(
            mk(
                "att-relay-1",
                "relay-cred",
                Some("scoped-page-dev1"),
                Some("scoped-owner-dev1"),
            ),
            Some(Relayed {
                device: "relay-dev-1".into(),
                name: Some("手机".into()),
                via: "中转".into(),
            }),
        );
        runtime.claim_control("att-relay-1", true);
        runtime.leave("att-relay-1");

        // 經中轉的原控制裝置（同一安裝）放行；經同一中轉的另一台裝置或未帶識別的請求皆拒絕。
        assert_eq!(
            runtime.verify_team_leader_input(auth(
                "relay-cred",
                Some("scoped-page-dev1"),
                Some("scoped-owner-dev1"),
                false,
            )),
            Ok(())
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth(
                "relay-cred",
                Some("scoped-page-dev2"),
                Some("scoped-owner-dev2"),
                false,
            )),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("relay-cred", None, None, false)),
            Err(LeaderControlDenial::Reserved)
        );

        // 3. 僅帶 page（無 owner_key）的舊用戶端保留時：僅同憑據且同 page（且無 owner_key）放行。
        runtime.attend(mk("att-legacy", "cred-legacy", Some("page-only-1"), None));
        runtime.claim_control("att-legacy", true);
        runtime.leave("att-legacy");
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-legacy", Some("page-only-1"), None, false)),
            Ok(())
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth("cred-legacy", Some("page-only-2"), None, false)),
            Err(LeaderControlDenial::Reserved)
        );
        assert_eq!(
            runtime.verify_team_leader_input(auth(
                "cred-legacy",
                Some("page-only-1"),
                Some("own-new"),
                false,
            )),
            Err(LeaderControlDenial::Reserved)
        );
    }

    #[test]
    fn enqueue_team_parts_rejects_sender_if_another_device_takes_over_after_precheck() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        *runtime.controller.lock().unwrap() = None;

        runtime.attend(Attendee {
            id: "att-a".into(),
            device: "cred-a".into(),
            name: "手机".into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: Some("page-a".into()),
            owner_key: Some("owner-a".into()),
        });
        runtime.attend(Attendee {
            id: "att-b".into(),
            device: "cred-b".into(),
            name: "电脑".into(),
            agent: None,
            client: None,
            active: true,
            since: 0,
            page: Some("page-b".into()),
            owner_key: Some("owner-b".into()),
        });
        runtime.claim_control("att-a", false);

        let auth_a = LeaderInputAuth {
            credential_id: "cred-a",
            page: Some("page-a"),
            owner_key: Some("owner-a"),
            freshly_woken: false,
        };
        let auth_b = LeaderInputAuth {
            credential_id: "cred-b",
            page: Some("page-b"),
            owner_key: Some("owner-b"),
            freshly_woken: false,
        };

        // 裝置 A 通過初查，但在實際入列前裝置 B 接管了輸入權：A 入列必須被拒且佇列保持為空。
        assert_eq!(runtime.verify_team_leader_input(auth_a), Ok(()));
        runtime.claim_control("att-b", true);
        let denied = runtime
            .enqueue_team_parts(
                &["已被接管的旧请求".into()],
                10,
                crate::queue::QueueOrigin::User,
                None,
                Some(auth_a),
            )
            .unwrap_err();
        assert_eq!(
            denied.downcast_ref::<LeaderControlDenial>(),
            Some(&LeaderControlDenial::Occupied)
        );
        assert!(runtime.queue.lock().unwrap().items().is_empty());

        // 新持有者 B 入列成功。
        runtime
            .enqueue_team_parts(
                &["新持有者的消息".into()],
                11,
                crate::queue::QueueOrigin::User,
                None,
                Some(auth_b),
            )
            .unwrap();
        assert_eq!(runtime.queue.lock().unwrap().items().len(), 1);
    }

    #[test]
    fn the_parser_page_knows_versions_marks_and_resets() {
        let fixture = fixture();
        let manager = &fixture.manager;
        let base = transcript::PARSER * 1_000_000;
        // 外掛版本另計（改外掛時會加一），這裡只核對尚未清除快取。
        let claude = manager.parser_mark("claude");
        assert_eq!(claude % 1_000, 0);
        assert!(claude > base);
        let codex = manager.parser_mark("codex");
        // 清快取重读：次數加一（存在設定表），逐字稿的解析版本號跟著變，頁面手上的事件會重讀。
        manager.parser_reset("claude").unwrap();
        assert_eq!(manager.parser_mark("claude"), claude + 1);
        assert_eq!(
            fixture
                .store
                .setting("parser.claude.epoch")
                .unwrap()
                .as_deref(),
            Some("1")
        );
        // 另一種 CLI 不受影響（它的外掛版本另計，這裡不寫死）。
        assert_eq!(manager.parser_mark("codex"), codex);
        let info = manager.parser_info("claude").unwrap();
        assert_eq!(
            (info["version"].clone(), info["checked"].clone()),
            (json!((claude - base) / 1_000), json!("2.1.354"))
        );
        assert_eq!(
            info["abilities"].as_array().unwrap().len(),
            crate::harness::ABILITIES.len()
        );
        assert!(info["census"].is_null());
        assert_eq!(info["source"], "server/src/harness/claude");
        // 在設定頁核對過新的一版就照它；比內建的舊時照內建的。
        let verify = |version: &str| {
            let text = json!({ "version": version, "at": 1 }).to_string();
            fixture
                .store
                .set_setting("parser.claude.verified", Some(&text))
                .unwrap();
            manager.parser_info("claude").unwrap()["checked"].clone()
        };
        assert_eq!(verify("2.1.400"), "2.1.400");
        assert_eq!(verify("2.1.300"), "2.1.354");
        // 體檢記下來，那一頁看得到。
        assert_eq!(manager.parser_check("claude").unwrap().files, 0);
        assert!(manager.parser_info("claude").unwrap()["census"].is_object());
        // 沒有紀錄外掛的 CLI 照實說。
        let error = manager.parser_info("shell").unwrap_err().to_string();
        assert!(error.contains("不支持对话解析"), "{error}");
    }

    #[test]
    fn the_parser_summaries_list_every_cli_and_what_the_census_could_not_read() {
        let fixture = fixture();
        let manager = &fixture.manager;
        // 尚未體檢：每個 CLI 一項，沒有時間、沒有未識別的種類。
        let before = manager.parser_summaries();
        let agents: Vec<&str> = before
            .iter()
            .map(|item| item["agent"].as_str().unwrap())
            .collect();
        assert_eq!(agents, ["claude", "codex", "agy"]);
        assert!(before.iter().all(|item| item["at"].is_null()));
        assert!(before.iter().all(|item| item["unknown"] == json!([])));
        // Claude Code 寫了一種外掛未識別的紀錄：自動體檢後列出它與寫入的版本。
        let folder = manager
            .native
            .harness("claude")
            .unwrap()
            .roots()
            .into_iter()
            .next()
            .unwrap()
            .join("-work-app");
        fs::create_dir_all(&folder).unwrap();
        let lines = [
            json!({"type":"user","version":"2.1.320","message":{"content":"再看看"}}),
            json!({"type":"system","subtype":"future_notice","version":"2.1.320","content":"…"}),
        ];
        let text: String = lines.iter().map(|line| format!("{line}\n")).collect();
        fs::write(folder.join(format!("{BOUND}.jsonl")), text).unwrap();
        manager.parser_census_all();
        let after = manager.parser_summaries();
        let claude = after.iter().find(|item| item["agent"] == "claude").unwrap();
        assert!(claude["at"].as_u64().unwrap() > 0);
        assert_eq!(
            claude["unknown"],
            json!([{"name":"system / future_notice","lines":1,"versions":["2.1.320"]}])
        );
        let codex = after.iter().find(|item| item["agent"] == "codex").unwrap();
        assert!(codex["at"].as_u64().is_some());
        assert_eq!(codex["unknown"], json!([]));
    }

    #[test]
    fn the_paste_mode_is_kept_for_a_backend_that_reattaches() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        let root = runtime.journal.lock().unwrap().root().to_path_buf();
        // CLI 開了括號粘貼：記在會話的資料夾裡，下一個後端接回來時照它。
        runtime.bracketed.store(false, Ordering::Relaxed);
        let mut signals = vec![Signal::Paste(true)];
        runtime.observe(1_000, &mut signals);
        assert!(runtime.bracketed.load(Ordering::Relaxed));
        assert_eq!(std::fs::read(root.join(PASTE_FILE)).unwrap(), b"1");
        assert!(restored_paste(&root, "shell"));
        // 關了也記下來。
        let mut signals = vec![Signal::Paste(false)];
        runtime.observe(2_000, &mut signals);
        assert_eq!(std::fs::read(root.join(PASTE_FILE)).unwrap(), b"0");
        assert!(!restored_paste(&root, "claude"));
        // 沒記到的（記這個之前就在跑的會話）：全螢幕的 TUI 照開著算，終端照沒開。
        let elsewhere = tempfile::tempdir().unwrap();
        assert!(restored_paste(elsewhere.path(), "claude"));
        assert!(restored_paste(elsewhere.path(), "codex"));
        assert!(!restored_paste(elsewhere.path(), "shell"));
        assert!(!restored_paste(elsewhere.path(), "gemini"));
    }

    #[test]
    fn bells_of_a_cli_that_reports_its_state_are_not_attention() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        // 沒回報過狀態的 CLI：響鈴照舊算提醒。
        runtime.observe(1_000, &mut vec![Signal::Bell]);
        assert_eq!(
            runtime
                .activity
                .lock()
                .unwrap()
                .attention
                .as_ref()
                .map(|it| it.at),
            Some(1_000)
        );
        runtime.clear_attention();
        // Codex 回報了狀態：一輪做完的響鈴、通知都不算（等你照 blocked，見紀錄外掛）。
        runtime.observe(
            5_000,
            &mut vec![
                Signal::Program {
                    state: "working".into(),
                    kind: None,
                },
                Signal::Bell,
                Signal::Program {
                    state: "done".into(),
                    kind: None,
                },
            ],
        );
        runtime.observe(
            9_000,
            &mut vec![Signal::Notify {
                title: None,
                body: "Agent turn complete".into(),
            }],
        );
        assert!(runtime.activity.lock().unwrap().attention.is_none());
        runtime.observe(
            12_000,
            &mut vec![
                Signal::Bell,
                Signal::Program {
                    state: "blocked".into(),
                    kind: Some("permission".into()),
                },
            ],
        );
        assert!(runtime.activity.lock().unwrap().attention.is_none());
        assert_eq!(
            *runtime.program.lock().unwrap(),
            Some(("blocked".to_string(), Some("permission".to_string())))
        );
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn codex_hook_decision_releases_only_the_permission_wait_during_a_long_turn() {
        use crate::approvals::{answer, pending_for_test, Decision};
        use std::io::Write;
        let fixture = fixture();
        let runtime = running_as(&fixture, &Killer::default(), Some(std::process::id()));
        runtime.info.lock().unwrap().agent = "codex".into();
        let dir = fixture._directory.path().join("codex/sessions");
        fs::create_dir_all(&dir).unwrap();
        let mut file = fs::File::create(dir.join(format!("rollout-test-{BOUND}.jsonl"))).unwrap();
        writeln!(
            file,
            "{}",
            json!({"type":"event_msg","payload":{"type":"task_started"}})
        )
        .unwrap();
        writeln!(
            file,
            "{}",
            json!({"type":"response_item","payload":{"type":"message","text":"x".repeat(550_000)}})
        )
        .unwrap();
        writeln!(file,"{}",json!({"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"call1"}})).unwrap();
        let blocked = |kind: &str| {
            runtime.observe(
                now(),
                &mut vec![Signal::Program {
                    state: "blocked".into(),
                    kind: Some(kind.into()),
                }],
            )
        };
        let state = || fixture.manager.cli_view(&runtime).0;
        let request = |id: &str| {
            let (pending, rx) =
                pending_for_test(id, json!({"agent":"codex","tool_name":"exec_command"}));
            runtime.approvals.lock().unwrap().push(pending);
            rx
        };
        blocked("permission");
        let mut handoff = request("terminal");
        answer(&runtime, "terminal", Decision::Terminal, None, None).unwrap();
        assert!(handoff.try_recv().unwrap().is_none());
        assert_eq!(state(), CliState::Waiting);
        let mut first = request("first");
        let mut second = request("second");
        answer(&runtime, "first", Decision::Allow, None, None).unwrap();
        assert!(first.try_recv().unwrap().is_some());
        assert_eq!(state(), CliState::Waiting);
        answer(&runtime, "second", Decision::Allow, None, None).unwrap();
        assert!(second.try_recv().unwrap().is_some());
        assert_eq!(state(), CliState::Busy);
        blocked("question");
        let mut next = request("next");
        answer(&runtime, "next", Decision::Allow, None, None).unwrap();
        assert!(next.try_recv().unwrap().is_some());
        assert_eq!(state(), CliState::Waiting);
        runtime.observe(
            now(),
            &mut vec![Signal::Program {
                state: "done".into(),
                kind: None,
            }],
        );
        writeln!(
            file,
            "{}",
            json!({"type":"event_msg","payload":{"type":"task_complete"}})
        )
        .unwrap();
        assert_eq!(state(), CliState::Idle);
    }

    #[test]
    fn the_first_completion_report_does_not_turn_its_preceding_bell_into_attention() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        // 後端接回正在執行的 CLI 時還沒看過狀態；實際回放是一框內先響鈴，再回報 done。
        let mut scanner = crate::signals::Scanner::new();
        let mut signals = Vec::new();
        scanner.feed(b"\x07\x1b]7501;state=done:app=codex\x07", &mut signals);
        let observed = runtime.observe(1_000, &mut signals);
        assert!(!observed.attention);
        assert!(runtime.activity.lock().unwrap().attention.is_none());
        assert_eq!(
            *runtime.program.lock().unwrap(),
            Some(("done".to_string(), None))
        );
    }

    #[test]
    fn a_later_program_report_clears_a_bell_received_before_its_split_sequence() {
        for state in ["working", "done", "idle", "blocked"] {
            let fixture = fixture();
            let runtime = writable(&fixture, &Captured::default());
            let mut scanner = crate::signals::Scanner::new();
            let mut signals = Vec::new();
            scanner.feed(b"\x07\x1b]7501;sta", &mut signals);
            assert!(runtime.observe(1_000, &mut signals).attention);
            assert!(runtime.activity.lock().unwrap().attention.is_some());
            let revision = runtime.revision.load(Ordering::Relaxed);
            scanner.feed(format!("te={state}:app=codex\x07").as_bytes(), &mut signals);
            assert!(runtime.observe(1_001, &mut signals).attention);
            assert!(runtime.activity.lock().unwrap().attention.is_none());
            assert!(runtime.revision.load(Ordering::Relaxed) > revision);
            assert_eq!(
                *runtime.program.lock().unwrap(),
                Some((state.to_string(), None))
            );
        }
    }

    #[test]
    fn typed_keys_tell_whether_text_waits_in_the_cli_input() {
        assert_eq!(leaves_text(b"fix the bug"), Some(true));
        // 粘貼的頭尾是跳脫序列，中間的字算。
        assert_eq!(leaves_text(b"\x1b[200~two\nlines\x1b[201~"), Some(true));
        // 回車送出、Ctrl+C 清掉。
        assert_eq!(leaves_text(b"ok\r"), Some(false));
        assert_eq!(leaves_text(b"\x03"), Some(false));
        // 方向鍵（一般與應用模式）、滑鼠、退格不知道有沒有字。
        for keys in [&b"\x1b[A"[..], b"\x1bOB", b"\x1b[<0;10;5M", b"\x7f", b"\t"] {
            assert_eq!(leaves_text(keys), None, "{keys:?}");
        }
    }

    #[test]
    fn resizes_are_recorded_where_pages_receive_them() {
        // 輸出一直寫進回放（照讀取的執行緒那樣在回放的鎖裡送事件），同時一直改大小：每一次改大小記在第幾框之後，
        // 跟連著的頁面收到的順序（在哪一框之後收到 size）一模一樣，事件帶的是改的那一刻的大小。
        let fixture = fixture();
        let mut runtime = writable(&fixture, &Captured::default());
        let root = tempfile::tempdir().unwrap();
        {
            let inner = Arc::get_mut(&mut runtime).unwrap();
            // 平常的大小（測試用的那一份只留 4 KB，前面的會被修剪掉）。
            *inner.journal.get_mut().unwrap() =
                Journal::open(root.path(), 1024 * 1024, 8 * 1024 * 1024).unwrap();
            inner.events = broadcast::channel(1024).0;
            let pair = portable_pty::native_pty_system()
                .openpty(PtySize {
                    rows: 28,
                    cols: 80,
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .unwrap();
            *inner.master.get_mut().unwrap() = Some(pair.master);
        }
        runtime.journal.lock().unwrap().resized(80, 28).unwrap();
        let mut events = runtime.events.subscribe();
        let writer = {
            let runtime = Arc::clone(&runtime);
            std::thread::spawn(move || {
                for _ in 0..300 {
                    {
                        let mut journal = runtime.journal.lock().unwrap();
                        let frame = journal.append(b"redraw").unwrap();
                        let _ = runtime.events.send(Event::Output(frame));
                    }
                    std::thread::yield_now();
                }
            })
        };
        for index in 0..40u16 {
            runtime
                .resize("me", 80 + index % 3 * 10, 28 + index % 2)
                .unwrap();
            std::thread::sleep(std::time::Duration::from_micros(300));
        }
        writer.join().unwrap();
        // 照頁面收到的順序重建一份紀錄（同一框之後連著改的只留最後一次，跟回放的規則一樣）。
        let mut seen = vec![crate::replay::Resize {
            after: 0,
            cols: 80,
            rows: 28,
        }];
        let mut last = 0;
        let mut resizes = 0;
        while let Ok(event) = events.try_recv() {
            match event {
                Event::Output(frame) => last = frame.sequence,
                Event::Resize { cols, rows } => {
                    resizes += 1;
                    while seen.last().is_some_and(|size| size.after >= last) {
                        seen.pop();
                    }
                    if seen
                        .last()
                        .is_none_or(|size| (size.cols, size.rows) != (cols, rows))
                    {
                        seen.push(crate::replay::Resize {
                            after: last,
                            cols,
                            rows,
                        });
                    }
                }
                _ => {}
            }
        }
        assert!(resizes > 20, "{resizes}");
        assert_eq!(runtime.journal.lock().unwrap().after(0).sizes, seen);
        assert_eq!(*runtime.size.lock().unwrap(), (80 + 39 % 3 * 10, 28 + 1));
    }

    #[test]
    fn redraw_after_resize_is_not_output() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        let mut signals = Vec::new();
        runtime.resized_at.store(10_000, Ordering::Relaxed);
        // 尺寸剛變：CLI 照新尺寸重畫，不算最後輸出、不推送（送訊息時等回顯照樣看得到）。
        runtime.observe(10_400, &mut signals);
        assert_eq!(runtime.activity.lock().unwrap().last_output_at, None);
        assert_eq!(runtime.output_at.load(Ordering::Relaxed), 10_400);
        assert_eq!(runtime.pulse.load(Ordering::Relaxed), 0);
        // 過了重畫的時間：照常算。
        runtime.observe(11_600, &mut signals);
        assert_eq!(
            runtime.activity.lock().unwrap().last_output_at,
            Some(11_600)
        );
        assert_eq!(runtime.pulse.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn messages_and_keys_from_every_path_never_interleave() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        // 模擬 CLI 很快畫出粘貼：輸出時間跟著寫入走，不必每則等滿 1.5 秒。
        let echo = {
            let (runtime, captured) = (Arc::clone(&runtime), captured.clone());
            std::thread::spawn(move || {
                let mut seen = 0;
                for _ in 0..400 {
                    let length = captured.0.lock().unwrap().len();
                    if length != seen {
                        seen = length;
                        runtime.journal.lock().unwrap().append(b".").unwrap();
                        runtime.output_at.store(now(), Ordering::Relaxed);
                    }
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
            })
        };
        let mut writers = Vec::new();
        // 排隊的、插入當前回合的（後端直接送）與頁面送出的訊息
        for name in ["queued", "steered"] {
            let runtime = Arc::clone(&runtime);
            writers.push(std::thread::spawn(move || runtime.submit(name).unwrap()));
        }
        {
            let runtime = Arc::clone(&runtime);
            writers.push(std::thread::spawn(move || {
                runtime.submit_from("me", "typed", true).unwrap()
            }));
        }
        // 頁面直接送來的按鍵
        {
            let runtime = Arc::clone(&runtime);
            writers.push(std::thread::spawn(move || {
                for _ in 0..30 {
                    runtime.input("me", b"k").unwrap();
                    std::thread::sleep(std::time::Duration::from_millis(7));
                }
            }));
        }
        for writer in writers {
            writer.join().unwrap();
        }
        echo.join().unwrap();
        let written = String::from_utf8(captured.0.lock().unwrap().clone()).unwrap();
        // 每則訊息的粘貼後面緊接著它自己的回車，中間沒有別的輸入。
        for name in ["queued", "steered", "typed"] {
            let pasted = format!("\x1b[200~{name}\x1b[201~\r");
            assert!(
                written.contains(&pasted),
                "{name} 被插進別的輸入：{written:?}"
            );
        }
        assert_eq!(written.matches('k').count(), 30);
        assert_eq!(runtime.sending.load(Ordering::Relaxed), 0);
    }

    /// 第一次寫（粘貼）成功，之後的都失敗。
    struct PasteOnly(usize);

    impl Write for PasteOnly {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            self.0 += 1;
            if self.0 > 1 {
                return Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe));
            }
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn send_failures_say_whether_the_message_may_be_partly_written() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        // 進程已經結束：什麼都沒寫。
        let writer = runtime.writer.lock().unwrap().take();
        assert_eq!(
            runtime.submit("hi"),
            Err(SendFailure {
                reason: "会话进程已结束".into(),
                partial: false
            })
        );
        drop(writer);
        // 貼上了、回車沒按成：訊息留在 CLI 的輸入框裡，算寫進了一部分。
        *runtime.writer.lock().unwrap() = Some(Box::new(PasteOnly(0)));
        let failure = runtime.submit("hi").unwrap_err();
        assert!(failure.partial);
        assert!(failure.reason.starts_with("写入终端失败"));
        assert!(failure.message().contains("可能已经写进一部分"));
        assert_eq!(runtime.sending.load(Ordering::Relaxed), 0);
    }

    struct FailingWriteAll;

    impl Write for FailingWriteAll {
        fn write(&mut self, _data: &[u8]) -> std::io::Result<usize> {
            Err(std::io::Error::from_raw_os_error(32))
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    struct FailingFlush;

    impl Write for FailingFlush {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Err(std::io::Error::from_raw_os_error(32))
        }
    }

    #[test]
    fn write_os_error_reports_chinese_context_without_exposing_raw_os_error() {
        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        *runtime.controller.lock().unwrap() = Some("att-1".into());

        *runtime.writer.lock().unwrap() = Some(Box::new(FailingWriteAll));
        let write_err = runtime.input("att-1", b"abc").unwrap_err().to_string();
        assert_eq!(write_err, "无法写入会话终端");
        assert!(!write_err.contains("os error"), "{write_err}");

        *runtime.writer.lock().unwrap() = Some(Box::new(FailingFlush));
        let flush_err = runtime.input("att-1", b"abc").unwrap_err().to_string();
        assert_eq!(flush_err, "无法写入会话终端");
        assert!(!flush_err.contains("os error"), "{flush_err}");
    }

    #[test]
    fn task_attempt_observer_runs_before_the_first_pty_byte() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        assert_eq!(
            runtime.submit_observed("task", || false, || panic!("deferred send must not begin")),
            Ok(false)
        );
        let stopped = SendFailure {
            reason: "test checkpoint failed".into(),
            partial: false,
        };
        assert_eq!(
            runtime.submit_observed(
                "task",
                || true,
                || {
                    assert!(captured.0.lock().unwrap().is_empty());
                    Err(stopped.clone())
                }
            ),
            Err(stopped)
        );
        assert!(captured.0.lock().unwrap().is_empty());

        *runtime.writer.lock().unwrap() = Some(Box::new(PasteOnly(0)));
        let mut prepared = false;
        let result = runtime.submit_observed(
            "task",
            || true,
            || {
                prepared = true;
                Ok(())
            },
        );
        assert!(prepared);
        assert!(result.unwrap_err().partial);
    }

    #[test]
    fn input_waiting_for_the_gate_is_dropped_if_another_device_takes_over() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        // 一則訊息正在送（拿著入口）；這台的按鍵與訊息都在等入口
        let gate = runtime.input_gate.lock().unwrap();
        let keys = {
            let runtime = Arc::clone(&runtime);
            std::thread::spawn(move || runtime.input("me", b"x"))
        };
        let message = {
            let runtime = Arc::clone(&runtime);
            std::thread::spawn(move || runtime.submit_from("me", "late", true))
        };
        std::thread::sleep(std::time::Duration::from_millis(150));
        // 等的時候另一台接管了
        *runtime.controller.lock().unwrap() = Some("other".into());
        drop(gate);
        assert_eq!(
            keys.join().unwrap().unwrap_err().to_string(),
            "not_controller"
        );
        assert_eq!(
            message.join().unwrap().unwrap_err().to_string(),
            "not_controller"
        );
        assert!(captured.0.lock().unwrap().is_empty());
        assert_eq!(runtime.sending.load(Ordering::Relaxed), 0);
        // 接管的那台照常寫得進去
        runtime.input("other", b"y").unwrap();
        assert_eq!(captured.0.lock().unwrap().as_slice(), b"y");
    }

    #[test]
    fn a_fresh_cli_settles_before_messages_go_in() {
        let started = 1_000_000;
        // 剛啟動、還在畫：不送。
        assert!(!settled(started + 1_000, started, started + 900));
        // 滿 2.5 秒但還在輸出（載入、重畫對話）：不送。
        assert!(!settled(started + 3_000, started, started + 2_800));
        // 滿 2.5 秒、安靜 0.5 秒：送。
        assert!(settled(started + 3_000, started, started + 2_400));
        // 啟動以來什麼都沒畫：等到 8 秒為止。
        assert!(!settled(started + 5_000, started, 0));
        assert!(settled(started + 8_000, started, 0));
        // 啟動很久了：一直在輸出（工作中的轉圈）也照送。
        assert!(settled(started + 60_000, started, started + 59_990));
    }

    #[test]
    fn page_messages_need_the_input_and_a_bracketed_paste_for_new_lines() {
        let fixture = fixture();
        let captured = Captured::default();
        let runtime = writable(&fixture, &captured);
        assert_eq!(
            runtime
                .submit_from("someone-else", "hi", true)
                .unwrap_err()
                .to_string(),
            "not_controller"
        );
        assert!(runtime.input("someone-else", b"x").is_err());
        runtime.bracketed.store(false, Ordering::Relaxed);
        assert_eq!(
            runtime
                .submit_from("me", "two\nlines", true)
                .unwrap_err()
                .to_string(),
            "multiline_unsupported"
        );
        // 只貼進輸入框、不按回車
        runtime.bracketed.store(true, Ordering::Relaxed);
        runtime.submit_from("me", "draft", false).unwrap();
        assert_eq!(
            String::from_utf8(captured.0.lock().unwrap().clone()).unwrap(),
            "\x1b[200~draft\x1b[201~"
        );
    }

    #[test]
    fn live_sessions_follow_the_cli_registry() {
        let fixture = fixture();
        let mut info = session(&fixture, "claude", Some(BOUND));
        info.status = "running".into();
        info.exit_code = None;
        info.created_at = now();
        fixture.store.save_session(&info).unwrap();
        let journal = Journal::open(&fixture.manager.root.join(&info.id), 1024, 4096).unwrap();
        let (events, _) = broadcast::channel(1);
        let runtime = Arc::new(Runtime {
            info: Mutex::new(info.clone()),
            journal: Mutex::new(journal),
            controller: Mutex::new(None),
            events,
            disk_error: Mutex::new(None),
            activity: Mutex::new(Activity::default()),
            revision: AtomicU64::new(1),
            pulse: AtomicU64::new(0),
            attendees: Mutex::default(),
            output_at: AtomicU64::new(0),
            resized_at: AtomicU64::new(0),
            size: Mutex::new((80, 28)),
            pid: Some(424_242),
            profile_dir: None,
            guard_root: None,
            guard_version: None,
            name: Mutex::new(None),
            topic: Mutex::new(None),
            review: Mutex::new(None),
            ports: Mutex::new(Vec::new()),
            pinned: Mutex::new(None),
            hidden: Mutex::new(None),
            bracketed: AtomicBool::new(false),
            program: Mutex::new(None),
            registered: AtomicBool::new(false),
            saw_startup_prompt: AtomicBool::new(false),
            resumed: false,
            trust_launch_binding: AtomicBool::new(false),
            worked: AtomicBool::new(false),
            streak: Mutex::new(None),
            entered: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            started: 0,
            sending: AtomicUsize::new(0),
            input_gate: Mutex::new(()),
            queue: Mutex::new(Queue::default()),
            cli: Mutex::new(None),
            cli_extra: Default::default(),
            step: Default::default(),
            ending: AtomicBool::new(false),
            reaped_exit: Default::default(),
            hibernating: AtomicBool::new(false),
            held: Mutex::new(None),
            held_ack: Default::default(),
            merge_after: AtomicU64::new(0),
            seen: Mutex::new(None),
            approvals: Mutex::new(Vec::new()),
            screen_approval: Mutex::new(Default::default()),
            question_cache: Default::default(),
            screen_record_source: None,
            screen_cache: Mutex::new(Default::default()),
            last_screen_wait: Mutex::new(None),
            confirm_wait_since: AtomicU64::new(0),
            terminal_input_at: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            screen_leave_timeout_ms: AtomicU64::new(1_200),
            screen_quiet_ms: AtomicU64::new(100),
            shown: Mutex::new(Default::default()),
            hooks: Vec::new(),
            granted: Mutex::new(Vec::new()),
            reconnect: Mutex::new(Default::default()),
            input_at: AtomicU64::new(0),
            typing: AtomicBool::new(false),
            views: Mutex::new(HashMap::new()),
            owner: Mutex::new(None),
            writer: Mutex::new(None),
            master: Mutex::new(None),
            killer: Mutex::new(None),
        });
        fixture
            .manager
            .live
            .lock()
            .unwrap()
            .insert(info.id.clone(), Arc::clone(&runtime));
        // 使用者在 CLI 內執行 /clear 後，程序登記中的對話 ID 改變。
        let registry = fixture.manager.native.claude_dir.join("sessions");
        fs::create_dir_all(&registry).unwrap();
        let write_registry = |value: Value| {
            fs::write(registry.join("424242.json"), value.to_string()).unwrap();
        };
        write_registry(
            json!({"pid":424242,"sessionId":CLEARED,"cwd":fixture.project_path,"startedAt":info.created_at,"status":"busy","statusUpdatedAt":info.created_at + 5}),
        );
        write_transcript(&fixture, CLEARED, "新的对话");
        // 前端的游標屬於舊對話，因此回傳新對話的最新視窗並要求重置。
        let page = fixture
            .manager
            .transcript(&info.id, Window::After(5))
            .unwrap()
            .unwrap();
        assert!(page.reset);
        assert_eq!((page.start, page.cursor), (0, page.size));
        assert_eq!(page.agent_session_id.as_deref(), Some(CLEARED));
        assert_eq!(page.cli_status.as_deref(), Some("busy"));
        assert_eq!(page.cli_status_at, Some(info.created_at + 5));
        assert_eq!(
            serde_json::to_value(&page).unwrap()["events"][0]["text"],
            "新的对话"
        );
        assert_eq!(
            runtime.info.lock().unwrap().agent_session_id.as_deref(),
            Some(CLEARED)
        );
        assert_eq!(
            fixture
                .store
                .session(&info.id)
                .unwrap()
                .agent_session_id
                .as_deref(),
            Some(CLEARED)
        );
        assert_eq!(runtime.revision.load(Ordering::Relaxed), 2);

        // 新對話還沒有逐字稿：仍回報綁定與 CLI 狀態。
        write_registry(
            json!({"pid":424242,"sessionId":BOUND,"startedAt":info.created_at,"status":"idle","statusUpdatedAt":info.created_at + 9}),
        );
        let page = fixture
            .manager
            .transcript(&info.id, Window::Tail)
            .unwrap()
            .unwrap();
        assert_eq!(
            (page.reason, page.agent_session_id.as_deref()),
            (Some("missing"), Some(BOUND))
        );
        assert_eq!(page.cli_status.as_deref(), Some("idle"));

        // 同一 PID 的舊程序留下的過期登記不採用。
        write_registry(
            json!({"pid":424242,"sessionId":CLEARED,"startedAt":info.created_at - 60_000,"status":"busy"}),
        );
        let page = fixture
            .manager
            .transcript(&info.id, Window::Tail)
            .unwrap()
            .unwrap();
        assert_eq!(page.agent_session_id.as_deref(), Some(BOUND));
        assert_eq!(page.cli_status, None);
        assert_eq!(runtime.revision.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn the_cli_view_tells_subagents_and_background_commands_apart() {
        // 照 Claude Code 2.1.308 實測：子代理在跑時程序登記仍是 busy，只剩背景命令時是 shell。
        let fixture = fixture();
        let killer = Killer::default();
        let runtime = running_as(&fixture, &killer, Some(424_243));
        let info = runtime.info.lock().unwrap().clone();
        let registry = fixture.manager.native.claude_dir.join("sessions");
        fs::create_dir_all(&registry).unwrap();
        let status = |status: &str| {
            let value = json!({"pid":424_243,"sessionId":BOUND,"startedAt":info.created_at,"status":status,"statusUpdatedAt":info.created_at + 1});
            fs::write(registry.join("424243.json"), value.to_string()).unwrap();
        };
        let transcript = fixture
            .manager
            .native
            .projects_dir()
            .join(encode_cwd(&fixture.project_path))
            .join(format!("{BOUND}.jsonl"));
        let append = |line: Value| {
            fs::create_dir_all(transcript.parent().unwrap()).unwrap();
            let mut file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&transcript)
                .unwrap();
            writeln!(file, "{line}").unwrap();
        };
        let view = || fixture.manager.cli_view(&runtime);

        status("busy");
        append(
            json!({"type":"user","timestamp":"2026-10-23T06:55:00Z","message":{"content":"开始"}}),
        );
        assert_eq!(view(), (CliState::Busy, CliDetail::default()));
        // 這一輪停下來，還有 2 個子代理在跑：登記仍是 busy，其實在等子代理。
        append(
            json!({"type":"system","subtype":"turn_duration","durationMs":2000,"pendingBackgroundAgentCount":2,"timestamp":"2026-10-23T06:55:53Z"}),
        );
        assert_eq!(
            view(),
            (
                CliState::Background,
                CliDetail {
                    agents: 2,
                    ..CliDetail::default()
                }
            )
        );
        // 子代理回報、CLI 接著做：又是工作中。
        append(
            json!({"type":"user","timestamp":"2026-10-23T06:56:25Z","message":{"content":"<task-notification>\n<status>completed</status>\n</task-notification>"}}),
        );
        assert_eq!(view().0, CliState::Busy);
        // 模型已完成、只剩背景命令：仍算工作中，但可接收下一則輸入。
        status("shell");
        assert_eq!(
            view(),
            (
                CliState::Background,
                CliDetail {
                    shells: true,
                    ..CliDetail::default()
                }
            )
        );
        status("idle");
        assert_eq!(view(), (CliState::Idle, CliDetail::default()));
        // 其他來源已確認仍在執行的背景工作也適用，不能只相信模型的 idle。
        runtime
            .step
            .lock()
            .unwrap()
            .tasks
            .push(transcript::Background {
                command: "remote-test".into(),
                description: None,
                started_at: info.created_at,
                output: None,
            });
        assert_eq!(view().0, CliState::Background);
        runtime.step.lock().unwrap().tasks.clear();
        assert_eq!(view().0, CliState::Idle);
        status("waiting");
        assert_eq!(view().0, CliState::Waiting);
        // 細節變了也推給頁面，但不算重新開始。
        assert!(runtime.observe_cli(
            CliState::Background,
            CliDetail {
                agents: 2,
                ..CliDetail::default()
            },
            1_000
        ));
        assert!(runtime.observe_cli(
            CliState::Background,
            CliDetail {
                agents: 1,
                ..CliDetail::default()
            },
            2_000
        ));
        assert_eq!(
            *runtime.cli.lock().unwrap(),
            Some((CliState::Background, 1_000))
        );
        assert!(!runtime.observe_cli(
            CliState::Background,
            CliDetail {
                agents: 1,
                ..CliDetail::default()
            },
            3_000
        ));
        assert_eq!(runtime.snapshot()["cli"]["agents"], 1);
        // 重新連線進度變動會觸發推送並序列化到 cli.reconnecting，維持 state=busy 與原 since；恢復正常後省略該鍵。
        let rec1 = crate::harness::CliReconnecting {
            attempt: Some(1),
            max_attempts: Some(5),
        };
        let rec2 = crate::harness::CliReconnecting {
            attempt: Some(2),
            max_attempts: Some(5),
        };
        assert!(runtime.observe_cli(CliState::Busy, CliDetail::default(), 4_000));
        assert!(runtime.snapshot()["cli"].get("reconnecting").is_none());
        assert!(runtime.observe_cli(
            CliState::Busy,
            CliDetail {
                reconnecting: Some(rec1),
                ..CliDetail::default()
            },
            5_000
        ));
        assert_eq!(
            runtime.snapshot()["cli"]["reconnecting"],
            json!({"attempt": 1, "maxAttempts": 5})
        );
        assert_eq!(*runtime.cli.lock().unwrap(), Some((CliState::Busy, 4_000)));
        assert!(runtime.observe_cli(
            CliState::Busy,
            CliDetail {
                reconnecting: Some(rec2),
                ..CliDetail::default()
            },
            6_000
        ));
        assert_eq!(
            runtime.snapshot()["cli"]["reconnecting"],
            json!({"attempt": 2, "maxAttempts": 5})
        );
        // 重複相同重連進度不觸發推送。
        assert!(!runtime.observe_cli(
            CliState::Busy,
            CliDetail {
                reconnecting: Some(rec2),
                ..CliDetail::default()
            },
            7_000
        ));
        // 恢復正常事件後清除重連欄位。
        assert!(runtime.observe_cli(CliState::Busy, CliDetail::default(), 8_000));
        assert!(runtime.snapshot()["cli"].get("reconnecting").is_none());
        // rollout 檔尾沒有回合標記時，重連恢復後外掛回 Unknown：只清掉 reconnecting 並推送，
        // 保留既有狀態、since 與其他細節（如 agents），之後重複 Unknown 不再推送。
        assert!(runtime.observe_cli(
            CliState::Busy,
            CliDetail {
                agents: 2,
                reconnecting: Some(rec2),
                ..CliDetail::default()
            },
            9_000
        ));
        assert_eq!(
            runtime.snapshot()["cli"]["reconnecting"],
            json!({"attempt": 2, "maxAttempts": 5})
        );
        assert!(runtime.observe_cli(CliState::Unknown, CliDetail::default(), 10_000));
        let after_unknown = runtime.snapshot();
        assert!(after_unknown["cli"].get("reconnecting").is_none());
        assert_eq!(after_unknown["cli"]["state"], "busy");
        assert_eq!(after_unknown["cli"]["agents"], 2);
        assert_eq!(*runtime.cli.lock().unwrap(), Some((CliState::Busy, 4_000)));
        assert!(!runtime.observe_cli(CliState::Unknown, CliDetail::default(), 11_000));
        // Waiting（如 Claude Code 登記檔寫到一半讀不完整、或啟動信任畫面後尚未寫出登記檔）
        // 接著收到 Unknown 時，核心維持原本 Waiting 與 since 不閃動、不誤標 worked 或起算工作段。
        let fresh = live(&fixture, &Captured::default(), Some(424_246), 1);
        assert!(fresh.observe_cli(
            CliState::Waiting,
            CliDetail {
                prompt: Some(crate::startup::Prompt::Trust),
                ..CliDetail::default()
            },
            12_000
        ));
        assert!(!fresh.observe_cli(CliState::Unknown, CliDetail::default(), 13_000));
        assert_eq!(
            *fresh.cli.lock().unwrap(),
            Some((CliState::Waiting, 12_000))
        );
        assert!(!fresh.worked.load(Ordering::Relaxed));
        assert!(fresh.streak.lock().unwrap().is_none());
    }

    #[test]
    fn screen_reconnecting_tracks_and_clears_codex_tui_status_row() {
        let fixture = fixture();
        // 未啟用畫面重連判讀的 CLI 一律回 None。
        let claude = live(&fixture, &Captured::default(), Some(424_247), 1);
        claude
            .journal
            .lock()
            .unwrap()
            .append(b"\x1b[1;1H\x1b[J\x1b[24;1H\xe2\x80\xa2 Reconnecting... 1/5 (3s \xe2\x80\xa2 esc to interrupt)\r\n")
            .unwrap();
        assert_eq!(claude.screen_reconnecting(), None);

        // Codex TUI 畫面狀態列顯示 Reconnecting... 2/5 時立即辨識，恢復成 Working 後清除。
        let codex = live(&fixture, &Captured::default(), Some(424_248), 1);
        codex.info.lock().unwrap().agent = "codex".into();
        *codex.size.lock().unwrap() = (100, 28);
        codex
            .journal
            .lock()
            .unwrap()
            .append(b"\x1b[1;1H\x1b[J\x1b[24;1H\xe2\x80\xa2 Reconnecting... 2/5 (12s \xe2\x80\xa2 esc to interrupt)\x1b[26;1H\xe2\x80\xba Ask Codex to do anything")
            .unwrap();
        let expected = Some(crate::harness::CliReconnecting {
            attempt: Some(2),
            max_attempts: Some(5),
        });
        assert_eq!(codex.screen_reconnecting(), expected);
        // 輸出未變時命中快取回傳相同結果。
        assert_eq!(codex.screen_reconnecting(), expected);

        codex
            .journal
            .lock()
            .unwrap()
            .append(b"\x1b[24;1H\x1b[K\xe2\x80\xa2 Working (14s \xe2\x80\xa2 esc to interrupt)")
            .unwrap();
        assert_eq!(codex.screen_reconnecting(), None);
    }

    /// 記下有沒有被要求結束的假進程。
    #[derive(Debug, Clone, Default)]
    struct Killer(Arc<AtomicBool>);
    impl ChildKiller for Killer {
        fn kill(&mut self) -> std::io::Result<()> {
            self.0.store(true, Ordering::SeqCst);
            Ok(())
        }
        fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
            Box::new(self.clone())
        }
    }

    /// 放進記憶體的執行中會話（沒有真的 PTY）；結束訊號交給假進程。
    fn running(fixture: &Fixture, killer: &Killer) -> Arc<Runtime> {
        running_as(fixture, killer, None)
    }

    /// 同上，程序是 `pid`（讀 CLI 程序登記的測試用）。
    fn running_as(fixture: &Fixture, killer: &Killer, pid: Option<u32>) -> Arc<Runtime> {
        let mut info = session(fixture, "claude", Some(BOUND));
        info.status = "running".into();
        info.exit_code = None;
        fixture.store.save_session(&info).unwrap();
        let journal = Journal::open(&fixture.manager.root.join(&info.id), 1024, 4096).unwrap();
        let (events, _) = broadcast::channel(1);
        let runtime = Arc::new(Runtime {
            info: Mutex::new(info.clone()),
            journal: Mutex::new(journal),
            controller: Mutex::new(None),
            events,
            disk_error: Mutex::new(None),
            activity: Mutex::new(Activity::default()),
            revision: AtomicU64::new(1),
            pulse: AtomicU64::new(0),
            attendees: Mutex::default(),
            output_at: AtomicU64::new(0),
            resized_at: AtomicU64::new(0),
            size: Mutex::new((80, 28)),
            pid,
            profile_dir: None,
            guard_root: None,
            guard_version: None,
            name: Mutex::new(None),
            topic: Mutex::new(None),
            review: Mutex::new(None),
            ports: Mutex::new(Vec::new()),
            pinned: Mutex::new(None),
            hidden: Mutex::new(None),
            bracketed: AtomicBool::new(false),
            program: Mutex::new(None),
            registered: AtomicBool::new(false),
            saw_startup_prompt: AtomicBool::new(false),
            resumed: false,
            trust_launch_binding: AtomicBool::new(false),
            worked: AtomicBool::new(false),
            streak: Mutex::new(None),
            entered: AtomicU64::new(0),
            ready: AtomicU64::new(0),
            started: 0,
            sending: AtomicUsize::new(0),
            input_gate: Mutex::new(()),
            queue: Mutex::new(Queue::default()),
            cli: Mutex::new(None),
            cli_extra: Default::default(),
            step: Default::default(),
            ending: AtomicBool::new(false),
            reaped_exit: Default::default(),
            hibernating: AtomicBool::new(false),
            held: Mutex::new(None),
            held_ack: Default::default(),
            merge_after: AtomicU64::new(0),
            seen: Mutex::new(None),
            approvals: Mutex::new(Vec::new()),
            screen_approval: Mutex::new(Default::default()),
            question_cache: Default::default(),
            screen_record_source: None,
            screen_cache: Mutex::new(Default::default()),
            last_screen_wait: Mutex::new(None),
            confirm_wait_since: AtomicU64::new(0),
            terminal_input_at: AtomicU64::new(0),
            inputs: AtomicU64::new(0),
            screen_leave_timeout_ms: AtomicU64::new(1_200),
            screen_quiet_ms: AtomicU64::new(100),
            shown: Mutex::new(Default::default()),
            hooks: Vec::new(),
            granted: Mutex::new(Vec::new()),
            reconnect: Mutex::new(Default::default()),
            input_at: AtomicU64::new(0),
            typing: AtomicBool::new(false),
            views: Mutex::new(HashMap::new()),
            owner: Mutex::new(None),
            writer: Mutex::new(None),
            master: Mutex::new(None),
            killer: Mutex::new(Some(Box::new(killer.clone()))),
        });
        fixture
            .manager
            .live
            .lock()
            .unwrap()
            .insert(info.id, Arc::clone(&runtime));
        runtime
    }

    fn listed(fixture: &Fixture, id: &str) -> Value {
        fixture
            .manager
            .list()
            .unwrap()
            .into_iter()
            .find(|value| value["id"] == id)
            .unwrap()
    }

    #[test]
    fn hidden_sessions_stay_in_the_list_with_their_name_and_pin() {
        let fixture = fixture();
        let info = session(&fixture, "claude", Some(BOUND));
        let other = session(&fixture, "shell", None);
        fixture.manager.rename(&info.id, Some("修复登录")).unwrap();
        fixture.manager.pin(&info.id, true).unwrap();
        let catalog = fixture.manager.catalog.load(Ordering::Relaxed);
        fixture.manager.hide(&info.id, true).unwrap();
        assert_eq!(fixture.manager.catalog.load(Ordering::Relaxed), catalog + 1);
        // 清單照樣列出（頁面依 hiddenAt 收進「已隐藏」），名稱、置頂與對話綁定都還在。
        let value = listed(&fixture, &info.id);
        assert!(value["hiddenAt"].as_u64().is_some());
        assert_eq!(value["name"], "修复登录");
        assert!(value["pinnedAt"].as_u64().is_some());
        assert_eq!(value["agentSessionId"], BOUND);
        assert!(listed(&fixture, &other.id).get("hiddenAt").is_none());
        fixture.manager.hide(&info.id, false).unwrap();
        assert!(listed(&fixture, &info.id).get("hiddenAt").is_none());
        assert_eq!(listed(&fixture, &info.id)["name"], "修复登录");

        let error = |id: &str| fixture.manager.hide(id, true).unwrap_err().to_string();
        assert_eq!(error(&Uuid::new_v4().to_string()), "会话不存在");
        assert_eq!(error("../etc"), "会话不存在");
    }

    #[test]
    fn a_session_without_a_holder_ends_when_the_backend_restarts() {
        let fixture = fixture();
        let killer = Killer::default();
        let runtime = running(&fixture, &killer);
        // 沒有保管程序拿著（TAP_CODE_HOLD=0 時後端自己開的）：重啟時會結束，更新頁照它提醒。
        assert_eq!(runtime.snapshot()["restartEnds"], true);
        runtime.info.lock().unwrap().status = "exited".into();
        assert!(runtime.snapshot().get("restartEnds").is_none());
    }

    #[test]
    fn hiding_a_running_session_ends_its_process_first() {
        let fixture = fixture();
        let killer = Killer::default();
        let runtime = running(&fixture, &killer);
        let id = runtime.info.lock().unwrap().id.clone();
        fixture.manager.hide(&id, true).unwrap();
        assert!(killer.0.load(Ordering::SeqCst));
        // 推給各頁面的快照也帶著隱藏：進程結束時推送的那一份不會讓它重新出現。
        assert!(runtime.snapshot()["hiddenAt"].as_u64().is_some());
        assert!(listed(&fixture, &id)["hiddenAt"].as_u64().is_some());
        assert_eq!(runtime.revision.load(Ordering::Relaxed), 2);
        // 取消隱藏不會再送結束訊號。
        killer.0.store(false, Ordering::SeqCst);
        fixture.manager.hide(&id, false).unwrap();
        assert!(!killer.0.load(Ordering::SeqCst));
        assert!(runtime.snapshot().get("hiddenAt").is_none());
    }

    #[test]
    fn batches_handle_each_session_and_report_the_ones_that_failed() {
        let fixture = fixture();
        let first = session(&fixture, "claude", Some(BOUND));
        let second = session(&fixture, "codex", None);
        let missing = Uuid::new_v4().to_string();
        let killer = Killer::default();
        let live = running(&fixture, &killer);
        let live_id = live.info.lock().unwrap().id.clone();
        let ids = |list: &[&str]| list.iter().map(|id| id.to_string()).collect::<Vec<_>>();

        let catalog = fixture.manager.catalog.load(Ordering::Relaxed);
        let outcome = fixture.manager.batch(
            BatchAction::Hide,
            &ids(&[&first.id, &missing, &first.id, &second.id]),
        );
        // 重複的只處理一次；清單只通知一次。
        assert_eq!(outcome.done, ids(&[&first.id, &second.id]));
        assert_eq!(
            outcome.failed,
            [BatchFailure {
                id: missing.clone(),
                error: "会话不存在".into()
            }]
        );
        assert_eq!(fixture.manager.catalog.load(Ordering::Relaxed), catalog + 1);
        let hidden = fixture.store.session_hidden().unwrap();
        assert!(hidden.contains_key(&first.id) && hidden.contains_key(&second.id));

        let outcome = fixture
            .manager
            .batch(BatchAction::Unhide, &ids(&[&second.id]));
        assert_eq!(outcome.done, ids(&[&second.id]));
        assert!(!fixture
            .store
            .session_hidden()
            .unwrap()
            .contains_key(&second.id));

        let outcome = fixture
            .manager
            .batch(BatchAction::Pin, &ids(&[&first.id, &second.id]));
        assert_eq!(outcome.done.len(), 2);
        assert_eq!(fixture.store.session_pins().unwrap().len(), 2);
        fixture
            .manager
            .batch(BatchAction::Unpin, &ids(&[&first.id, &second.id]));
        assert!(fixture.store.session_pins().unwrap().is_empty());

        // 結束：已經結束的算成功（沒有進程可結束），執行中的送出結束訊號；清單由進程結束時通知。
        let catalog = fixture.manager.catalog.load(Ordering::Relaxed);
        let outcome = fixture.manager.batch(
            BatchAction::Terminate,
            &ids(&[&second.id, &live_id, &missing]),
        );
        assert_eq!(outcome.done, ids(&[&second.id, &live_id]));
        assert_eq!(outcome.failed.len(), 1);
        assert!(killer.0.load(Ordering::SeqCst));
        assert_eq!(fixture.manager.catalog.load(Ordering::Relaxed), catalog);

        // 刪除：紀錄、隱藏與輸出回放一起移除。
        let outcome = fixture
            .manager
            .batch(BatchAction::Delete, &ids(&[&first.id, &live_id]));
        assert_eq!(outcome.done, ids(&[&first.id, &live_id]));
        assert!(fixture.store.session(&first.id).is_err());
        assert!(fixture.store.session_hidden().unwrap().is_empty());
        assert!(!fixture.manager.root.join(&live_id).exists());
        assert!(fixture.manager.live.lock().unwrap().is_empty());
        let remaining = fixture.manager.list().unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0]["id"], second.id.as_str());
    }

    #[test]
    fn resumed_runs_keep_the_name_pin_and_topic_of_the_session_they_replace() {
        let fixture = fixture();
        let hidden = session(&fixture, "claude", Some(BOUND));
        fixture
            .manager
            .rename(&hidden.id, Some("设计首页"))
            .unwrap();
        fixture.manager.pin(&hidden.id, true).unwrap();
        fixture.manager.hide(&hidden.id, true).unwrap();
        fixture
            .manager
            .set_topic(&hidden.id, Some("首页改版：换掉英雄区插画"))
            .unwrap();
        let pinned_at = fixture.store.session_pins().unwrap()[&hidden.id];
        // 目標（結束了的會話也能改，會話清單裡看得到）
        fixture
            .manager
            .update_review(&hidden.id, |review| {
                review.set_goal(
                    crate::review::GoalInput {
                        text: "首页改版".into(),
                        conditions: vec![crate::review::ConditionInput {
                            id: None,
                            text: "手机上不横向滚动".into(),
                        }],
                    },
                    1,
                )
            })
            .unwrap();
        let listed = fixture.manager.list().unwrap();
        let entry = listed
            .iter()
            .find(|item| item["id"] == hidden.id.as_str())
            .unwrap();
        assert_eq!(entry["review"]["goal"]["text"], "首页改版");
        assert!(fixture
            .manager
            .update_review("00000000-0000-0000-0000-000000000000", |_| Ok(()))
            .is_err());
        let resumed = session(&fixture, "claude", Some(BOUND));
        let (name, pinned, topic, review) = fixture.manager.inherit(&resumed.id, Some(&hidden.id));
        // 目標也帶過來。
        let review = review.unwrap();
        assert_eq!(review.goal.unwrap().conditions[0].text, "手机上不横向滚动");
        assert!(fixture.store.session_review(&resumed.id).is_some());
        assert_eq!(name.as_deref(), Some("设计首页"));
        assert_eq!(pinned, Some(pinned_at));
        // 主題也帶過來：標題不會先變成「未命名」再等背景更新。
        assert_eq!(topic.as_deref(), Some("首页改版：换掉英雄区插画"));
        assert_eq!(
            fixture.store.session_topic(&resumed.id).as_deref(),
            Some("首页改版：换掉英雄区插画")
        );
        assert_eq!(
            fixture.store.session_name(&resumed.id).as_deref(),
            Some("设计首页")
        );
        assert_eq!(
            fixture.store.session_pins().unwrap().get(&resumed.id),
            Some(&pinned_at)
        );
        // 隱藏不跟過來：新的執行在會話欄裡。
        assert!(!fixture
            .store
            .session_hidden()
            .unwrap()
            .contains_key(&resumed.id));
        // 新開的會話（沒有取代誰）、原來沒有名稱的：什麼都不帶。
        let fresh = session(&fixture, "claude", None);
        assert_eq!(
            fixture.manager.inherit(&fresh.id, None),
            (None, None, None, None)
        );
        let plain = session(&fixture, "shell", None);
        let next = session(&fixture, "shell", None);
        assert_eq!(
            fixture.manager.inherit(&next.id, Some(&plain.id)),
            (None, None, None, None)
        );
    }

    #[test]
    fn hidden_conversations_stay_resumable_from_history() {
        let fixture = fixture();
        let hidden = session(&fixture, "claude", Some(BOUND));
        write_transcript(&fixture, BOUND, "修复登录");
        fixture.manager.hide(&hidden.id, true).unwrap();
        let history = || {
            crate::history::list(
                &fixture.manager.native,
                &fixture.store,
                "claude",
                Some(&fixture.project_id),
            )
            .unwrap()
            .unwrap()
            .items
        };
        // 隱藏的會話仍是這段對話在 Tap-Code 裡的紀錄：從歷史恢復時由新的執行取代它。
        let items = history();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].agent_session_id, BOUND);
        assert_eq!(items[0].tap_session_id.as_deref(), Some(hidden.id.as_str()));
        // 恢復之後的新執行（取代隱藏的那筆）成為這段對話的會話。
        let mut resumed = session(&fixture, "claude", Some(BOUND));
        resumed.created_at = hidden.created_at + 1;
        resumed.replaces = Some(hidden.id.clone());
        fixture.store.save_session(&resumed).unwrap();
        assert_eq!(
            history()[0].tap_session_id.as_deref(),
            Some(resumed.id.as_str())
        );
    }
    /// 專案目錄變成有一個提交的 git 倉庫。
    fn git_project(fixture: &Fixture) -> PathBuf {
        let root = PathBuf::from(&fixture.project_path);
        for args in [
            &["init", "-q", "-b", "main"][..],
            &["config", "user.name", "t"],
            &["config", "user.email", "t@example.com"],
            &["commit", "-q", "--allow-empty", "-m", "init"],
        ] {
            assert!(std::process::Command::new("git")
                .arg("-C")
                .arg(&root)
                .args(args)
                .stdout(std::process::Stdio::null())
                .status()
                .unwrap()
                .success());
        }
        root
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn removing_a_project_ends_and_deletes_its_sessions_but_leaves_the_files() {
        let fixture = fixture();
        let file = Path::new(&fixture.project_path).join("keep.txt");
        fs::write(&file, "x").unwrap();
        // 一個還在跑的終端、一個已結束的、一個已隱藏的；另一個項目的不動。
        let running = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let pid = {
            let runtime = fixture.manager.live.lock().unwrap()[&running.id].clone();
            // 殼層剛啟動時收到結束的訊號偶爾不結束（見 `Runtime::wait_shell_ready`）。
            runtime.wait_shell_ready();
            runtime.pid.unwrap()
        };
        let ended = session(&fixture, "claude", None);
        let hidden = session(&fixture, "claude", None);
        fixture
            .store
            .set_session_hidden(&hidden.id, Some(1))
            .unwrap();
        let other_path = fixture._directory.path().join("other");
        fs::create_dir_all(&other_path).unwrap();
        let other = fixture
            .store
            .add_project("别的", other_path.to_str().unwrap())
            .unwrap();
        let mut elsewhere = session(&fixture, "claude", None);
        elsewhere.project_id = other.id.clone();
        fixture.store.save_session(&elsewhere).unwrap();
        let revision = fixture.store.projects_revision();

        assert_eq!(
            fixture.manager.remove_project(&fixture.project_id).unwrap(),
            3
        );
        for id in [&running.id, &ended.id, &hidden.id] {
            assert!(fixture.store.session(id).is_err(), "{id} 还在");
        }
        assert!(fixture.manager.find(&running.id).is_err());
        let projects = fixture.store.projects().unwrap();
        assert_eq!(
            projects
                .iter()
                .map(|project| project.id.as_str())
                .collect::<Vec<_>>(),
            [other.id.as_str()]
        );
        assert!(fixture.store.projects_revision() > revision);
        // 還在跑的程序結束了（整套平行跑時收尾較慢，最多等 30 秒）。
        let started = std::time::Instant::now();
        while Path::new(&format!("/proc/{pid}")).exists()
            && started.elapsed() < std::time::Duration::from_secs(30)
        {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(
            !Path::new(&format!("/proc/{pid}")).exists(),
            "终端程序 {pid} 在项目移除后 30 秒仍未结束"
        );
        // 硬碟上的檔案、另一個項目的會話都不動；再移除一次說不存在。
        assert!(file.exists());
        assert!(fixture.store.session(&elsewhere.id).is_ok());
        assert!(fixture.manager.remove_project(&fixture.project_id).is_err());
    }

    #[test]
    fn create_from_http_rejects_replaces_whose_project_is_removing_and_drops_once_project_removed()
    {
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let other_path = fixture._directory.path().join("other");
        fs::create_dir_all(&other_path).unwrap();
        let other = fixture
            .store
            .add_project("别的", other_path.to_str().unwrap())
            .unwrap();
        let mut prev = session(&fixture, "claude", None);
        prev.project_id = other.id.clone();
        fixture.store.save_session(&prev).unwrap();

        // 1) 目標項目有效（fixture.project_id），但被接替會話 prev 所屬的項目（other.id）正在移除中：
        //    create_from_http 在 launch 鎖內拒絕，不會當成過期 replaces 清空放行。
        fixture
            .manager
            .removing_projects
            .lock()
            .unwrap()
            .insert(other.id.clone());
        let err = fixture
            .manager
            .create_from_http(launch(&fixture, None, Some(&prev.id)))
            .err()
            .expect("replaces in removing project must be rejected")
            .to_string();
        assert!(err.contains("所属项目正在移除"), "{err}");

        // 2) 移除完成且所屬項目已不存在後，同一請求在鎖內將過期 replaces 清為 None 作為新會話放行。
        fixture
            .manager
            .removing_projects
            .lock()
            .unwrap()
            .remove(&other.id);
        prev.project_id = "missing-project-id".into();
        fixture.store.save_session(&prev).unwrap();
        let created = fixture
            .manager
            .create_from_http(launch(&fixture, None, Some(&prev.id)))
            .unwrap();
        assert!(created.replaces.is_none());
        let runtime = fixture.manager.live.lock().unwrap()[&created.id].clone();
        runtime.wait_shell_ready();
    }

    /// 測試結束時（含斷言失敗）收掉這個後端開的終端：`shutdown` 送 SIGHUP，漏接的由 `holder::Hangup` 補送。
    struct Shutdown<'a>(&'a Manager);

    impl Drop for Shutdown<'_> {
        fn drop(&mut self) {
            self.0.shutdown();
        }
    }

    /// 會話結束了：記憶體裡與資料庫裡都是已結束。補送在 `holder::END_RESEND` 之後，最多等 30 秒。
    // 送 SIGHUP 的測試（Unix）與 Windows 冒煙測試用。
    #[cfg(any(unix, windows))]
    fn ended_within(fixture: &Fixture, runtime: &Runtime, id: &str) -> bool {
        let start = std::time::Instant::now();
        while runtime.info.lock().unwrap().status == "running" {
            if start.elapsed() >= std::time::Duration::from_secs(30) {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        runtime.info.lock().unwrap().status == "exited"
            && fixture
                .store
                .session(id)
                .is_ok_and(|info| info.status == "exited")
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：終端的會話經 ConPTY
    /// 開殼層（沒有保管程序，照 `TAP_CODE_HOLD=0`），打字進去、自己結束時會話跟著結束。
    #[cfg(windows)]
    #[test]
    fn windows_smoke_a_terminal_session_takes_input_and_ends_with_its_shell() {
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let info = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let runtime = fixture.manager.find(&info.id).unwrap();
        runtime.wait_shell_ready();
        runtime.write(b"exit\r").unwrap();
        // ConPTY 在殼層結束後讀不到 EOF：要關掉終端才會，會話才記成結束。
        assert!(
            ended_within(&fixture, &runtime, &info.id),
            "殼層結束後 30 秒會話仍在運行"
        );
        assert_eq!(runtime.info.lock().unwrap().exit_code, Some(0));
    }

    /// Windows 冒煙測試：按「结束」真的結束會話自己開的殼層（照程序代碼，不照 PID）。
    #[cfg(windows)]
    #[test]
    fn windows_smoke_ending_a_terminal_session_ends_its_shell() {
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let info = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let runtime = fixture.manager.find(&info.id).unwrap();
        let pid = runtime.pid.unwrap();
        runtime.wait_shell_ready();
        assert!(crate::system::alive(pid));
        fixture.manager.terminate(&info.id).unwrap();
        assert!(
            ended_within(&fixture, &runtime, &info.id),
            "按结束后 30 秒会话仍在运行"
        );
        assert!(!crate::system::alive(pid));
    }

    #[test]
    fn windows_terminals_prefer_pwsh_then_comspec() {
        let pwsh = PathBuf::from(r"C:\Program Files\PowerShell\7\pwsh.exe");
        assert_eq!(
            pick_windows_shell(
                Some(pwsh.clone()),
                Some(r"C:\Windows\system32\cmd.exe".into())
            ),
            pwsh.to_string_lossy()
        );
        assert_eq!(
            pick_windows_shell(None, Some(r" C:\Windows\system32\cmd.exe ".into())),
            r"C:\Windows\system32\cmd.exe"
        );
        assert_eq!(pick_windows_shell(None, Some("  ".into())), "cmd.exe");
        assert_eq!(pick_windows_shell(None, None), "cmd.exe");
    }

    #[cfg(unix)]
    #[test]
    fn a_shell_ended_right_after_it_starts_still_ends() {
        // 不等提示字元就結束：剛啟動的 bash 偶爾漏接第一次 SIGHUP，`holder::Hangup` 在 `holder::END_RESEND`
        // 後補送一次，一樣結束，不會一直停在執行中。
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let mut shells = Vec::new();
        for _ in 0..10 {
            let info = fixture
                .manager
                .create(launch(&fixture, None, None))
                .unwrap();
            let runtime = fixture.manager.find(&info.id).unwrap();
            fixture.manager.terminate(&info.id).unwrap();
            shells.push((info.id, runtime));
        }
        for (id, runtime) in &shells {
            assert!(
                ended_within(&fixture, runtime, id),
                "终端 {id} 结束后 30 秒仍在运行"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_shell_ended_right_after_ctrl_c_still_ends() {
        // 按完 Ctrl+C 立刻結束：bash 正在處理 Ctrl+C 時偶爾漏接 SIGHUP（本機量過 400 次有 23 次）。
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let mut shells = Vec::new();
        for _ in 0..10 {
            let info = fixture
                .manager
                .create(launch(&fixture, None, None))
                .unwrap();
            let runtime = fixture.manager.find(&info.id).unwrap();
            runtime.wait_shell_ready();
            runtime.write(b"\x03").unwrap();
            std::thread::sleep(std::time::Duration::from_millis(3));
            runtime.write(b"\x03").unwrap();
            fixture.manager.terminate(&info.id).unwrap();
            shells.push((info.id, runtime));
        }
        for (id, runtime) in &shells {
            assert!(
                ended_within(&fixture, runtime, id),
                "终端 {id} 按 Ctrl+C 后结束，30 秒仍在运行"
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_cli_that_ignores_the_first_hangup_is_sent_another() {
        // 必定漏接第一次的程式：收到第一次 SIGHUP 只是拿掉自己的處理，第二次才結束。
        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let info = fixture
            .manager
            .create(Launch {
                args: vec![
                    "-c".into(),
                    "trap 'trap - HUP' HUP; echo tap-ready; while :; do sleep 0.1; done".into(),
                ],
                ..launch(&fixture, None, None)
            })
            .unwrap();
        let runtime = fixture.manager.find(&info.id).unwrap();
        let start = std::time::Instant::now();
        while !String::from_utf8_lossy(&runtime.recent_output()).contains("tap-ready") {
            assert!(
                start.elapsed() < std::time::Duration::from_secs(30),
                "终端 30 秒内未启动"
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        fixture.manager.terminate(&info.id).unwrap();
        // 第一次沒有結束它（這個程式確實漏接）；補送之後結束，狀態記成已結束。
        std::thread::sleep(std::time::Duration::from_secs(1));
        assert_eq!(runtime.info.lock().unwrap().status, "running");
        assert!(
            ended_within(&fixture, &runtime, &info.id),
            "补送结束信号后 30 秒仍在运行"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn background_commands_count_while_a_child_holds_their_output() {
        // CLI 開的背景命令一直開著它的輸出檔：子程序還開著的才算還在跑。
        let directory = tempfile::tempdir().unwrap();
        let live = directory.path().join("b1.output");
        let gone = directory.path().join("b2.output");
        fs::write(&gone, "").unwrap();
        let mut cli = std::process::Command::new("sh")
            .arg("-c")
            .arg(format!("sleep 30 > '{}'", live.display()))
            .spawn()
            .unwrap();
        let task = |output: &Path, command: &str| transcript::Background {
            command: command.into(),
            description: None,
            started_at: 1,
            output: Some(output.to_path_buf()),
        };
        let list = vec![
            task(&live, "npm run dev"),
            task(&gone, "npm test"),
            transcript::Background {
                output: None,
                ..task(&live, "看不出输出档")
            },
        ];
        let mut found = Vec::new();
        for _ in 0..100 {
            found = running_backgrounds(list.clone(), Some(cli.id()));
            if found.len() == 2 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let _ = cli.kill();
        let _ = cli.wait();
        assert_eq!(
            found
                .iter()
                .map(|task| task.command.as_str())
                .collect::<Vec<_>>(),
            ["npm run dev", "看不出输出档"]
        );
        // 不知道 CLI 的程序：照紀錄留著。
        assert_eq!(running_backgrounds(list.clone(), None).len(), 3);
    }

    #[test]
    fn idle_with_a_native_background_task_is_working_in_the_session_snapshot() {
        let mut fixture = fixture();
        fixture.manager.native = Arc::new(
            Native::new(
                fixture._directory.path().join("claude"),
                fixture._directory.path().join("codex"),
            )
            .with_agy_dir(fixture._directory.path().join("agy")),
        );
        let runtime = running_as(&fixture, &Killer::default(), Some(424_243));
        runtime.registered.store(true, Ordering::Relaxed);
        runtime.info.lock().unwrap().agent = "agy".into();
        let info = runtime.info.lock().unwrap().clone();
        let directory = fixture.manager.statusline_dir().unwrap();
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!("{}.json", info.id));
        let mut line = json!({"product":"antigravity","at":info.created_at,"conversation_id":BOUND,"agent_state":"idle","task_count":1});
        fs::write(&path, line.to_string()).unwrap();
        let (state, detail) = fixture.manager.cli_view(&runtime);
        assert_eq!(state, CliState::Background);
        assert!(detail.shells && state.takes_input());
        runtime.observe_cli(state, detail, now());
        assert_eq!(runtime.snapshot()["cli"]["state"], "background");
        line["task_count"] = json!(0);
        fs::write(&path, line.to_string()).unwrap();
        assert_eq!(fixture.manager.cli_view(&runtime).0, CliState::Idle);
        line["task_count"] = json!(1);
        line["tool_confirmation_pending"] = json!(true);
        fs::write(&path, line.to_string()).unwrap();
        assert_eq!(fixture.manager.cli_view(&runtime).0, CliState::Waiting);
    }

    #[test]
    fn antigravity_idle_statusline_without_tasks_clears_stale_backgrounds() {
        let directory = tempfile::tempdir().unwrap();
        let native = Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        )
        .with_agy_dir(directory.path().join("agy"));
        let harness = native.harness("agy").unwrap();
        let task = |started_at: u64, command: &str| transcript::Background {
            command: command.into(),
            description: None,
            started_at,
            output: None,
        };
        let list = vec![task(10_000, "old-task"), task(29_000, "just-started")];
        // Antigravity 回報 idle 且沒有 task_count：早於 30_000 - 3_000 的殘留任務應被清掉，剛啟動的保留。
        let idle =
            serde_json::json!({"product": "antigravity", "at": 30_000, "agent_state": "idle"});
        let left = reconcile_statusline_backgrounds(harness, list.clone(), Some(&idle), 5_000);
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].command, "just-started");
        // 若 statusline 明確回報仍有 task_count > 0，則兩筆都保留。
        let running = serde_json::json!({"product": "antigravity", "at": 30_000, "agent_state": "idle", "task_count": 2});
        assert_eq!(
            reconcile_statusline_backgrounds(harness, list.clone(), Some(&running), 5_000).len(),
            2
        );
        // 還在 working 時不清除。
        let working =
            serde_json::json!({"product": "antigravity", "at": 30_000, "agent_state": "working"});
        assert_eq!(
            reconcile_statusline_backgrounds(harness, list, Some(&working), 5_000).len(),
            2
        );
    }

    #[test]
    fn manager_statusline_normalizes_legacy_saved_antigravity_files_on_read() {
        let fixture = fixture();
        let sl_dir = fixture.manager.statusline_dir().unwrap();
        fs::create_dir_all(&sl_dir).unwrap();
        let sid = Uuid::new_v4().to_string();
        // 模擬升級前已寫入磁碟、尚未帶 raw_context_window_size 的狀態列檔案。
        let legacy = serde_json::json!({
            "product": "antigravity",
            "at": 1_700_000_000_000_u64,
            "model": {
                "id": "Gemini 4 Neon (High)",
                "display_name": "Gemini 4 Neon (High)"
            },
            "context_window": {
                "total_input_tokens": 411_925,
                "used_percentage": 80.4541015625,
                "context_window_size": 1_048_576
            }
        });
        fs::write(sl_dir.join(format!("{sid}.json")), legacy.to_string()).unwrap();

        let loaded = fixture.manager.statusline(&sid).unwrap();
        assert_eq!(loaded["context_window"]["context_window_size"], 512_000);
        assert_eq!(
            loaded["context_window"]["raw_context_window_size"],
            1_048_576
        );
    }

    fn launch(fixture: &Fixture, worktree: Option<&str>, replaces: Option<&str>) -> Launch {
        Launch {
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            project_id: fixture.project_id.clone(),
            agent: "shell".into(),
            args: vec![],
            title: None,
            cols: None,
            rows: None,
            initial_prompt: None,
            replaces: replaces.map(String::from),
            worktree: worktree.map(|name| crate::worktree::Request {
                name: name.into(),
                base: None,
            }),
            parent: None,
            fork_of: None,
            compare: None,
            profile: None,
            ..Default::default()
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn sessions_in_a_worktree_start_there_and_resume_there() {
        let fixture = fixture();
        let root = git_project(&fixture);
        let info = fixture
            .manager
            .create(launch(&fixture, Some("wt-1"), None))
            .unwrap();
        let worktree = info.worktree.clone().unwrap();
        assert_eq!(worktree.branch, "tap/wt-1");
        assert_eq!(
            PathBuf::from(&worktree.path),
            root.join(".tap-code/worktrees/wt-1")
        );
        // 程序在 worktree 裡啟動。
        let pid = fixture.manager.live.lock().unwrap()[&info.id].pid.unwrap();
        assert_eq!(
            fs::read_link(format!("/proc/{pid}/cwd")).unwrap(),
            worktree.dir()
        );
        assert_eq!(
            fixture.manager.work_dir(&info.id).unwrap(),
            Some(worktree.dir())
        );
        assert_eq!(
            fixture.store.session(&info.id).unwrap().worktree,
            Some(worktree.clone())
        );
        fixture.manager.shutdown();
        // 恢復：新的執行沿用同一個 worktree。
        let resumed = fixture
            .manager
            .create(launch(&fixture, None, Some(&info.id)))
            .unwrap();
        assert_eq!(resumed.worktree, Some(worktree));
        // 一般會話照舊在專案目錄。
        let plain = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        assert_eq!(plain.worktree, None);
        assert_eq!(fixture.manager.work_dir(&plain.id).unwrap(), Some(root));
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn dispatched_sessions_remember_where_they_came_from() {
        // 派工：從主會話派出去的會話記得是哪一個會話派的，恢復時沿用；不存在的會話不收。
        let fixture = fixture();
        let main = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let mut request = launch(&fixture, None, None);
        request.origin = Some(main.id.clone());
        let task = fixture.manager.create(request).unwrap();
        assert_eq!(task.origin.as_deref(), Some(main.id.as_str()));
        assert_eq!(
            fixture.store.session(&task.id).unwrap().origin.as_deref(),
            Some(main.id.as_str())
        );
        let listed = fixture.manager.list().unwrap();
        let entry = listed
            .iter()
            .find(|item| item["id"] == task.id.as_str())
            .unwrap();
        assert_eq!(entry["origin"], main.id.as_str());
        // 主會話自己沒有派工來源（欄位不送）。
        let first = listed
            .iter()
            .find(|item| item["id"] == main.id.as_str())
            .unwrap();
        assert!(first.get("origin").is_none());
        fixture.manager.shutdown();
        let resumed = fixture
            .manager
            .create(launch(&fixture, None, Some(&task.id)))
            .unwrap();
        assert_eq!(resumed.origin.as_deref(), Some(main.id.as_str()));
        for wrong in ["../x", "5f3c2a10-0d2e-4c55-9a6b-3d1f0c7e8a91"] {
            let mut request = launch(&fixture, None, None);
            request.origin = Some(wrong.into());
            assert_eq!(fixture.manager.create(request).unwrap().origin, None);
        }
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn side_questions_count_only_with_the_session_they_came_from() {
        // 順便問：跟派它的會話一起給才算，存下來、送給頁面，恢復時沿用；沒有派它的會話（或那個會話
        // 不存在）不算。
        let fixture = fixture();
        let main = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let mut request = launch(&fixture, None, None);
        request.origin = Some(main.id.clone());
        request.fork_of = Some(main.id.clone());
        request.aside = true;
        let aside = fixture.manager.create(request).unwrap();
        assert!(aside.aside);
        assert!(fixture.store.session(&aside.id).unwrap().aside);
        let listed = fixture.manager.list().unwrap();
        let entry = listed
            .iter()
            .find(|item| item["id"] == aside.id.as_str())
            .unwrap();
        assert_eq!(entry["aside"], true);
        // 一般會話不送這個欄位。
        let first = listed
            .iter()
            .find(|item| item["id"] == main.id.as_str())
            .unwrap();
        assert!(first.get("aside").is_none());
        fixture.manager.shutdown();
        let resumed = fixture
            .manager
            .create(launch(&fixture, None, Some(&aside.id)))
            .unwrap();
        assert!(resumed.aside);
        assert_eq!(resumed.origin.as_deref(), Some(main.id.as_str()));
        for origin in [
            None,
            Some("5f3c2a10-0d2e-4c55-9a6b-3d1f0c7e8a91".to_string()),
        ] {
            let mut request = launch(&fixture, None, None);
            request.origin = origin;
            request.aside = true;
            assert!(!fixture.manager.create(request).unwrap().aside);
        }
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn reviews_run_where_the_reviewed_session_works() {
        // 交叉審查：在被審查的會話的 worktree 裡開，掛在它底下；恢復時沿用；不存在的會話不收。
        let fixture = fixture();
        git_project(&fixture);
        let task = fixture
            .manager
            .create(launch(&fixture, Some("task-1"), None))
            .unwrap();
        let mut request = launch(&fixture, None, None);
        request.review_of = Some(task.id.clone());
        let review = fixture.manager.create(request).unwrap();
        assert_eq!(review.review_of.as_deref(), Some(task.id.as_str()));
        assert_eq!(review.origin.as_deref(), Some(task.id.as_str()));
        assert_eq!(review.worktree, task.worktree);
        let pid = fixture.manager.live.lock().unwrap()[&review.id]
            .pid
            .unwrap();
        assert_eq!(
            fs::read_link(format!("/proc/{pid}/cwd")).unwrap(),
            task.worktree.clone().unwrap().dir()
        );
        let listed = fixture.manager.list().unwrap();
        let entry = listed
            .iter()
            .find(|item| item["id"] == review.id.as_str())
            .unwrap();
        assert_eq!(entry["reviewOf"], task.id.as_str());
        // 指定了來源就照來源（從主會話審查派出去的任務時，掛在主會話底下也可以）。
        let mut request = launch(&fixture, None, None);
        request.review_of = Some(task.id.clone());
        request.origin = Some(review.id.clone());
        let nested = fixture.manager.create(request).unwrap();
        assert_eq!(nested.origin.as_deref(), Some(review.id.as_str()));
        fixture.manager.shutdown();
        let resumed = fixture
            .manager
            .create(launch(&fixture, None, Some(&review.id)))
            .unwrap();
        assert_eq!(resumed.review_of.as_deref(), Some(task.id.as_str()));
        assert_eq!(resumed.origin.as_deref(), Some(task.id.as_str()));
        assert_eq!(resumed.worktree, task.worktree);
        let mut request = launch(&fixture, None, None);
        request.review_of = Some("5f3c2a10-0d2e-4c55-9a6b-3d1f0c7e8a91".into());
        let stray = fixture.manager.create(request).unwrap();
        assert_eq!(
            (stray.review_of, stray.origin, stray.worktree),
            (None, None, None)
        );
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn plans_of_a_comparison_keep_their_group_when_resumed() {
        let fixture = fixture();
        let group = |plan: &str, plans: u8| crate::storage::Compare {
            id: "5f3c2a10-0d2e-4c55-9a6b-3d1f0c7e8a91".into(),
            plan: plan.into(),
            plans,
            lead: false,
            brief: None,
        };
        let mut request = launch(&fixture, None, None);
        request.compare = Some(group("B", 2));
        let info = fixture.manager.create(request).unwrap();
        assert_eq!(info.compare, Some(group("B", 2)));
        assert_eq!(
            fixture.store.session(&info.id).unwrap().compare,
            Some(group("B", 2))
        );
        assert_eq!(fixture.manager.list().unwrap()[0]["compare"]["plan"], "B");
        fixture.manager.shutdown();
        // 恢復：沿用原會話的組。
        let resumed = fixture
            .manager
            .create(launch(&fixture, None, Some(&info.id)))
            .unwrap();
        assert_eq!(resumed.compare, Some(group("B", 2)));
        // 不合規矩的不收：三個方案以外、方案不在其中、ID 有怪字元；統籌的寫了方案、方案帶著等著送出的話、
        // 等著送出的話是空的。
        for wrong in [
            group("A", 4),
            group("C", 2),
            crate::storage::Compare {
                id: "../x".into(),
                ..group("A", 2)
            },
            crate::storage::Compare {
                lead: true,
                ..group("A", 2)
            },
            crate::storage::Compare {
                brief: Some("统筹".into()),
                ..group("A", 2)
            },
            crate::storage::Compare {
                lead: true,
                brief: Some("  ".into()),
                ..group("", 2)
            },
        ] {
            let mut request = launch(&fixture, None, None);
            request.compare = Some(wrong);
            assert_eq!(fixture.manager.create(request).unwrap().compare, None);
        }
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn the_lead_of_a_comparison_starts_when_every_plan_is_done() {
        let fixture = fixture();
        let tag = |plan: &str, lead: bool, brief: Option<&str>| crate::storage::Compare {
            id: "7a1c2b3d-0d2e-4c55-9a6b-3d1f0c7e8a91".into(),
            plan: plan.into(),
            plans: 2,
            lead,
            brief: brief.map(String::from),
        };
        let create = |compare| {
            let mut request = launch(&fixture, None, None);
            request.compare = Some(compare);
            fixture.manager.create(request).unwrap()
        };
        let lead = create(tag("", true, Some("统筹一下")));
        assert_eq!(lead.compare, Some(tag("", true, Some("统筹一下"))));
        let plans = [create(tag("A", false, None)), create(tag("B", false, None))];
        let runtimes = fixture.manager.live_runtimes();
        let runtime = |id: &str| {
            runtimes
                .iter()
                .find(|runtime| runtime.info.lock().unwrap().id == id)
                .unwrap()
                .clone()
        };
        let waiting = runtime(&lead.id);
        let queued = || {
            waiting
                .queue
                .lock()
                .unwrap()
                .items()
                .iter()
                .map(|item| item.text.clone())
                .collect::<Vec<_>>()
        };
        let work = |id: &str| {
            let plan = runtime(id);
            plan.observe_cli(crate::queue::CliState::Busy, CliDetail::default(), 1);
            plan.observe_cli(crate::queue::CliState::Idle, CliDetail::default(), 2);
        };
        // 方案還沒做過一輪、只有一個做完：都不送。
        crate::queue::release_briefs(&fixture.manager, &runtimes);
        assert!(queued().is_empty());
        work(&plans[0].id);
        crate::queue::release_briefs(&fixture.manager, &runtimes);
        assert!(queued().is_empty());
        // 兩個都做完：排進統籌會話的佇列，等著的那段話清掉（存檔裡也是），不會再排一次。
        work(&plans[1].id);
        crate::queue::release_briefs(&fixture.manager, &runtimes);
        assert_eq!(queued(), ["统筹一下"]);
        assert_eq!(
            fixture.store.session(&lead.id).unwrap().compare,
            Some(tag("", true, None))
        );
        crate::queue::release_briefs(&fixture.manager, &runtimes);
        assert_eq!(queued(), ["统筹一下"]);
        assert!(fixture.manager.start_brief(&lead.id).is_err());
        // 「现在开始统筹」：不等方案。
        let early = create(tag("", true, Some("先统筹")));
        fixture.manager.start_brief(&early.id).unwrap();
        assert_eq!(
            fixture
                .manager
                .live_runtimes()
                .iter()
                .find(|runtime| runtime.info.lock().unwrap().id == early.id)
                .unwrap()
                .queue
                .lock()
                .unwrap()
                .items()[0]
                .text,
            "先统筹"
        );
        fixture.manager.shutdown();
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn working_time_counts_from_the_start_of_the_whole_stretch() {
        use crate::queue::CliState::{Background, Busy, Idle, Waiting};
        let fixture = fixture();
        let info = fixture
            .manager
            .create(launch(&fixture, None, None))
            .unwrap();
        let runtime = fixture
            .manager
            .live_runtimes()
            .into_iter()
            .find(|runtime| runtime.info.lock().unwrap().id == info.id)
            .unwrap();
        let since = || runtime.snapshot()["cli"]["workingSince"].as_u64();
        let worked = || runtime.snapshot()["cli"]["workedMs"].as_u64();
        let tick = |state, at| {
            runtime.observe_cli(state, CliDetail::default(), at);
        };
        // 啟動時停在信任這個資料夾的畫面：還沒開始做事，不算。
        let trust = CliDetail {
            prompt: Some(crate::startup::Prompt::Trust),
            ..CliDetail::default()
        };
        runtime.observe_cli(Waiting, trust, 500);
        assert_eq!(since(), None);
        tick(Idle, 900);
        assert_eq!(worked(), None);
        // 忙了一分鐘，中間等子代理、等你確認：都從一開始算。
        for at in (1_000..=60_000).step_by(1_000) {
            tick(Busy, at);
        }
        tick(Background, 61_000);
        tick(Waiting, 62_000);
        tick(Busy, 63_000);
        assert_eq!(since(), Some(1_000));
        // 空下來幾秒又接著做（排著的下一則開了新的一輪）：還是同一截。空著的時候是這一段做了多久。
        tick(Idle, 64_000);
        assert_eq!((since(), worked()), (None, Some(62_000)));
        tick(Busy, 70_000);
        assert_eq!(since(), Some(1_000));
        // 空了很久、這中間沒人送東西，是它自己接著做（背景命令跑完了）：還是同一段，空著的時間不算。
        tick(Idle, 71_000);
        tick(Busy, 200_000);
        tick(Busy, 201_000);
        assert_eq!(since(), Some(200_000 - 69_000));
        tick(Idle, 202_000);
        assert_eq!(worked(), Some(70_000));
        // 你送了新的話：新的一段。
        runtime.write(b"next\r").unwrap();
        tick(Busy, 300_000);
        assert_eq!(since(), Some(300_000));
        tick(Idle, 330_000);
        assert_eq!(worked(), Some(0));
        fixture.manager.shutdown();
    }

    // 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
    #[cfg(unix)]
    #[test]
    fn an_added_cli_starts_like_a_terminal_with_its_own_settings() {
        use std::os::unix::fs::PermissionsExt;
        let fixture = fixture();
        let manager = &fixture.manager;
        // 一個假的 CLI：把參數與環境變數寫下來，接著等輸入。
        let out = fixture._directory.path().join("out.txt");
        let tool = fixture._directory.path().join("bin/tool");
        fs::create_dir_all(tool.parent().unwrap()).unwrap();
        fs::write(
            &tool,
            format!(
                "#!/bin/sh\necho \"$*|$TOOL_MODE\" > '{}'\nexec /bin/cat\n",
                out.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&tool, fs::Permissions::from_mode(0o755)).unwrap();
        let added = manager
            .add_agent(&defs::AddRequest {
                name: Some("工具".into()),
                command: Some(tool.to_string_lossy().into()),
                ..Default::default()
            })
            .unwrap();
        assert_eq!((added.kind, added.name.as_str()), (Kind::Terminal, "工具"));
        assert!(added.available);
        // 列在 Claude Code、Codex 後面、終端前面。
        let ids: Vec<String> = manager
            .agents()
            .unwrap()
            .into_iter()
            .map(|agent| agent.id)
            .collect();
        assert_eq!(ids, ["claude", "codex", "agy", added.id.as_str(), "shell"]);
        // 自己的環境變數與啟動參數（可以從位置參數開始）。
        manager
            .set_launch(
                &added.id,
                agents::LaunchConfig {
                    env: vec![agents::EnvVar {
                        name: "TOOL_MODE".into(),
                        value: "fast".into(),
                    }],
                    args: vec!["serve".into(), "--port".into(), "8".into()],
                },
            )
            .unwrap();
        let info = manager
            .create(Launch {
                agent: added.id.clone(),
                ..launch(&fixture, None, None)
            })
            .unwrap();
        assert_eq!(info.title, "应用 · 工具");
        let mut written = String::new();
        for _ in 0..200 {
            written = fs::read_to_string(&out).unwrap_or_default();
            if !written.is_empty() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert_eq!(written.trim(), "serve --port 8|fast");
        // 看不出忙閒、沒有對話紀錄：跟終端一樣。
        let runtime = manager
            .live_runtimes()
            .into_iter()
            .find(|runtime| runtime.info.lock().unwrap().id == info.id)
            .unwrap();
        assert_eq!(manager.cli_state(&runtime), CliState::Unknown);
        // 移除：不能再開新的會話，正在跑的照樣跑；只能移除加進來的。
        manager.remove_agent(&added.id).unwrap();
        assert!(manager
            .create(Launch {
                agent: added.id.clone(),
                ..launch(&fixture, None, None)
            })
            .is_err());
        assert_eq!(runtime.info.lock().unwrap().status, "running");
        assert!(manager.remove_agent("claude").is_err());
        manager.shutdown();
    }

    #[test]
    fn a_launch_that_fails_takes_back_its_new_worktree() {
        let fixture = fixture();
        let root = git_project(&fixture);
        let killer = Killer::default();
        for _ in 0..16 {
            running(&fixture, &killer);
        }
        let error = fixture
            .manager
            .create(launch(&fixture, Some("wt-1"), None))
            .map(|_| ())
            .unwrap_err();
        assert!(error.to_string().contains("上限"), "{error}");
        assert!(!root.join(".tap-code/worktrees/wt-1").exists());
        let branches = std::process::Command::new("git")
            .arg("-C")
            .arg(&root)
            .args(["branch", "--list", "tap/*"])
            .output()
            .unwrap();
        assert!(branches.stdout.is_empty());
        let error = fixture
            .manager
            .create(launch(&fixture, Some("../x"), None))
            .map(|_| ())
            .unwrap_err();
        assert!(error.to_string().contains("名称只能用"), "{error}");
    }

    #[cfg(unix)]
    #[test]
    fn slow_worktree_setup_does_not_block_other_launches_and_discards_on_failure() {
        let fixture = fixture();
        let root = git_project(&fixture);
        let scratch = fixture._directory.path();

        let wait_until = |path: &Path| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
            while !path.exists() {
                assert!(
                    std::time::Instant::now() < deadline,
                    "timed out waiting for {}",
                    path.display()
                );
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        };
        let approve_setup = |project_dir: &Path, cmd: &str| {
            let cfg = serde_json::json!({
                "worktree": {
                    "setup": [cmd]
                }
            });
            fs::write(project_dir.join("tap-code.json"), cfg.to_string()).unwrap();
            let parsed = crate::worktree::read_project_config(project_dir).unwrap();
            let key = crate::worktree::canonical_project_key(project_dir);
            let hash = crate::worktree::commands_hash(project_dir, &parsed.setup);
            fixture.store.approve_worktree_setup(&key, &hash).unwrap();
        };

        // 0. 明顯無效的請求（專案不存在、正在移除、CLI 不支援或不存在）在執行 setup 命令前即拒絕。
        let forbidden_marker = scratch.join("invalid-must-not-run");
        approve_setup(
            &root,
            &format!("touch '{}'", forbidden_marker.to_str().unwrap()),
        );
        let mut missing_proj = launch(&fixture, Some("wt-bad-proj"), None);
        missing_proj.project_id = "nonexistent-project".into();
        assert!(fixture
            .manager
            .create(missing_proj)
            .map(|_| ())
            .unwrap_err()
            .to_string()
            .contains("项目不存在"));
        let mut bad_cli = launch(&fixture, Some("wt-bad-cli"), None);
        bad_cli.agent = "nonexistent-cli".into();
        assert!(fixture
            .manager
            .create(bad_cli)
            .map(|_| ())
            .unwrap_err()
            .to_string()
            .contains("不支持此 CLI"));
        let added_json = serde_json::json!([{
            "id": "custom-missing",
            "name": "Missing CLI",
            "command": "/nonexistent/tap-missing-binary",
            "interrupt": "control"
        }])
        .to_string();
        fixture
            .store
            .set_setting(defs::ADDED_KEY, Some(&added_json))
            .unwrap();
        let mut unavail_cli = launch(&fixture, Some("wt-unavail-cli"), None);
        unavail_cli.agent = "custom-missing".into();
        assert!(fixture
            .manager
            .create(unavail_cli)
            .map(|_| ())
            .unwrap_err()
            .to_string()
            .contains("未找到此 CLI"));
        fixture
            .manager
            .removing_projects
            .lock()
            .unwrap()
            .insert(fixture.project_id.clone());
        assert!(fixture
            .manager
            .create(launch(&fixture, Some("wt-removing-pre"), None))
            .map(|_| ())
            .unwrap_err()
            .to_string()
            .contains("正在移除"));
        fixture
            .manager
            .removing_projects
            .lock()
            .unwrap()
            .remove(&fixture.project_id);
        assert!(
            !forbidden_marker.exists(),
            "預檢失敗時不得執行 worktree setup 命令"
        );

        struct ReleaseFileOnDrop(PathBuf);
        impl Drop for ReleaseFileOnDrop {
            fn drop(&mut self) {
                let _ = fs::write(&self.0, "abort");
            }
        }

        // 1. 會話 A 正在執行初始化命令時，會話 B 的新建與既有會話的恢復都可立即完成，不被全域 launch 鎖擋住。
        let started_a = scratch.join("setup-a-started");
        let release_a = scratch.join("setup-a-release");
        approve_setup(
            &root,
            &format!(
                "touch '{}' && while [ ! -f '{}' ]; do sleep 0.01; done",
                started_a.to_str().unwrap(),
                release_a.to_str().unwrap()
            ),
        );
        let req_a = launch(&fixture, Some("wt-concurrent"), None);
        let created_a = std::thread::scope(|scope| {
            let _guard_a = ReleaseFileOnDrop(release_a.clone());
            let handle_a = scope.spawn(|| fixture.manager.create(req_a));
            wait_until(&started_a);

            // 此時 A 卡在 setup 命令內（尚未寫入 release_a）；若 A 持有 launch 鎖，下面這兩次呼叫將永遠卡死。
            let sibling = fixture
                .manager
                .create(launch(&fixture, None, None))
                .expect("另一個新建會話不應被 setup 阻塞");
            assert_eq!(sibling.status, "running");
            fixture.manager.terminate(&sibling.id).unwrap();
            let resumed = fixture
                .manager
                .create(launch(&fixture, None, Some(&sibling.id)))
                .expect("恢復會話不應被 setup 阻塞");
            assert_eq!(resumed.status, "running");
            fixture.manager.terminate(&resumed.id).unwrap();

            fs::write(&release_a, "go").unwrap();
            handle_a.join().unwrap().unwrap()
        });
        assert_eq!(
            created_a
                .worktree
                .as_ref()
                .and_then(|w| w.setup_state.as_deref()),
            Some("ok")
        );
        fixture.manager.terminate(&created_a.id).unwrap();

        // 2. 準備完成後啟動階段失敗（例如準備期間連線數已達上限）：剛建立的 worktree 與分支必須收回；
        //    但沿用原會話 worktree 的恢復失敗不得收回原 worktree。
        let started_b = scratch.join("setup-b-started");
        let release_b = scratch.join("setup-b-release");
        approve_setup(
            &root,
            &format!(
                "touch '{}' && while [ ! -f '{}' ]; do sleep 0.01; done",
                started_b.to_str().unwrap(),
                release_b.to_str().unwrap()
            ),
        );
        let req_b = launch(&fixture, Some("wt-post-fail"), None);
        std::thread::scope(|scope| {
            let _guard_b = ReleaseFileOnDrop(release_b.clone());
            let handle_b = scope.spawn(|| fixture.manager.create(req_b));
            wait_until(&started_b);
            assert!(root.join(".tap-code/worktrees/wt-post-fail").exists());

            let killer = Killer::default();
            for _ in 0..SESSION_LIMIT {
                running(&fixture, &killer);
            }
            // 沿用 created_a 的 worktree 嘗試恢復也會因上限失敗，但 created_a 的 worktree 必須保留。
            let resume_err = fixture
                .manager
                .create(launch(&fixture, None, Some(&created_a.id)))
                .map(|_| ())
                .unwrap_err();
            assert!(resume_err.to_string().contains("上限"), "{resume_err}");
            assert!(
                root.join(".tap-code/worktrees/wt-concurrent").exists(),
                "沿用原會話的 worktree 不得在恢復失敗時被收回"
            );

            fs::write(&release_b, "go").unwrap();
            let err_b = handle_b.join().unwrap().map(|_| ()).unwrap_err();
            assert!(err_b.to_string().contains("上限"), "{err_b}");
            assert!(!root.join(".tap-code/worktrees/wt-post-fail").exists());
            let branch_b = std::process::Command::new("git")
                .arg("-C")
                .arg(&root)
                .args(["branch", "--list", "tap/wt-post-fail"])
                .output()
                .unwrap();
            assert!(branch_b.stdout.is_empty());
            fixture.manager.live.lock().unwrap().clear();
            drop(killer);
        });

        // 3. 準備期間專案正在移除或已被刪除：取得 launch 鎖重檢時拒絕，且剛建立的 worktree 與分支已被收回。
        let started_c1 = scratch.join("setup-c1-started");
        let release_c1 = scratch.join("setup-c1-release");
        approve_setup(
            &root,
            &format!(
                "touch '{}' && while [ ! -f '{}' ]; do sleep 0.01; done",
                started_c1.to_str().unwrap(),
                release_c1.to_str().unwrap()
            ),
        );
        let req_c1 = launch(&fixture, Some("wt-proj-removing"), None);
        std::thread::scope(|scope| {
            let _guard_c1 = ReleaseFileOnDrop(release_c1.clone());
            let handle_c1 = scope.spawn(|| fixture.manager.create(req_c1));
            wait_until(&started_c1);
            assert!(root.join(".tap-code/worktrees/wt-proj-removing").exists());

            fixture
                .manager
                .removing_projects
                .lock()
                .unwrap()
                .insert(fixture.project_id.clone());
            fs::write(&release_c1, "go").unwrap();
            let err_c1 = handle_c1.join().unwrap().map(|_| ()).unwrap_err();
            assert!(err_c1.to_string().contains("正在移除"), "{err_c1}");
            assert!(!root.join(".tap-code/worktrees/wt-proj-removing").exists());
            let branch_c1 = std::process::Command::new("git")
                .arg("-C")
                .arg(&root)
                .args(["branch", "--list", "tap/wt-proj-removing"])
                .output()
                .unwrap();
            assert!(branch_c1.stdout.is_empty());
            fixture
                .manager
                .removing_projects
                .lock()
                .unwrap()
                .remove(&fixture.project_id);
        });

        for existing in fixture.store.sessions().unwrap() {
            let _ = fixture.manager.terminate(&existing.id);
            fixture.store.delete_session(&existing.id).unwrap();
        }
        fixture.manager.live.lock().unwrap().clear();

        let started_c2 = scratch.join("setup-c2-started");
        let release_c2 = scratch.join("setup-c2-release");
        approve_setup(
            &root,
            &format!(
                "touch '{}' && while [ ! -f '{}' ]; do sleep 0.01; done",
                started_c2.to_str().unwrap(),
                release_c2.to_str().unwrap()
            ),
        );
        let req_c2 = launch(&fixture, Some("wt-proj-removed"), None);
        std::thread::scope(|scope| {
            let _guard_c2 = ReleaseFileOnDrop(release_c2.clone());
            let handle_c2 = scope.spawn(|| fixture.manager.create(req_c2));
            wait_until(&started_c2);
            assert!(root.join(".tap-code/worktrees/wt-proj-removed").exists());

            fixture.store.delete_project(&fixture.project_id).unwrap();
            fs::write(&release_c2, "go").unwrap();
            let err_c2 = handle_c2.join().unwrap().map(|_| ()).unwrap_err();
            assert!(err_c2.to_string().contains("项目不存在"), "{err_c2}");
            assert!(!root.join(".tap-code/worktrees/wt-proj-removed").exists());
            let branch_c2 = std::process::Command::new("git")
                .arg("-C")
                .arg(&root)
                .args(["branch", "--list", "tap/wt-proj-removed"])
                .output()
                .unwrap();
            assert!(branch_c2.stdout.is_empty());
        });

        fixture.manager.shutdown();
    }

    #[test]
    fn the_work_dir_follows_the_worktree_until_it_is_removed() {
        let fixture = fixture();
        let root = git_project(&fixture);
        let worktree = crate::worktree::create(&root, "wt-1", None).unwrap();
        let mut info = session(&fixture, "claude", Some(BOUND));
        info.worktree = Some(worktree.clone());
        fixture.store.save_session(&info).unwrap();
        let topic_dir = |id: &str| {
            fixture
                .manager
                .topic_targets()
                .unwrap()
                .into_iter()
                .find(|target| target.id == id)
                .and_then(|target| target.project)
        };
        assert_eq!(
            fixture.manager.work_dir(&info.id).unwrap(),
            Some(worktree.dir())
        );
        // 上傳的檔案放進 worktree：CLI 用相對路徑就讀得到。
        assert_eq!(fixture.manager.project_path(&info.id), Some(worktree.dir()));
        // 讀紀錄、找主題用 CLI 啟動時的目錄。
        assert_eq!(topic_dir(&info.id).as_deref(), Some(worktree.path.as_str()));
        // 恢復時沿用（同一個專案、worktree 還在），不是新建的。
        let request = launch(&fixture, None, Some(&info.id));
        assert_eq!(
            fixture.manager.launch_worktree(&request).unwrap(),
            (Some(worktree.clone()), None)
        );
        // 目錄被別人刪掉：工作目錄回報錯誤，不悄悄改用主工作目錄；恢復時在專案目錄裡啟動。
        fs::remove_dir_all(&worktree.path).unwrap();
        assert!(fixture.manager.work_dir(&info.id).is_err());
        assert_eq!(
            fixture.manager.launch_worktree(&request).unwrap(),
            (None, None)
        );
        // 從 Tap-Code 刪掉之後像一般會話；紀錄仍依當時的目錄找。
        info.worktree.as_mut().unwrap().removed_at = Some(1);
        fixture.store.save_session(&info).unwrap();
        assert_eq!(fixture.manager.work_dir(&info.id).unwrap(), Some(root));
        assert_eq!(topic_dir(&info.id).as_deref(), Some(worktree.path.as_str()));
        assert_eq!(
            fixture
                .manager
                .work_dir(&Uuid::new_v4().to_string())
                .unwrap(),
            None
        );
        assert_eq!(fixture.manager.work_dir("../etc").unwrap(), None);
    }

    #[cfg(unix)]
    #[test]
    fn agy_sessions_and_shells_carry_disable_auto_update_and_respect_profile_override() {
        if std::env::var_os(agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some() {
            agents::rerun_exact_test_with_env(
                "sessions::tests::agy_sessions_and_shells_carry_disable_auto_update_and_respect_profile_override",
                &[],
                &[agents::AGY_DISABLE_AUTO_UPDATE_ENV],
            );
            return;
        }
        use std::os::unix::fs::PermissionsExt;

        struct TerminateOnDrop<'a> {
            manager: &'a Manager,
            ids: Vec<String>,
        }
        impl Drop for TerminateOnDrop<'_> {
            fn drop(&mut self) {
                for id in self.ids.drain(..).rev() {
                    let _ = self.manager.terminate(&id);
                }
            }
        }

        let fixture = fixture();
        let mut started = TerminateOnDrop {
            manager: &fixture.manager,
            ids: Vec::new(),
        };
        let scratch = tempfile::tempdir().unwrap();
        let fake_agy = scratch.path().join("fake-agy");
        fs::write(
            &fake_agy,
            "#!/bin/sh\n\
             if [ \"$1\" = \"--version\" ]; then\n\
               echo '1.5.26'\n\
               exit 0\n\
             fi\n\
             if [ -n \"$FAKE_AGY_OUT\" ]; then\n\
               printf '%s\\n' \"$AGY_CLI_DISABLE_AUTO_UPDATE\" > \"$FAKE_AGY_OUT\"\n\
             fi\n\
             read _ || exit 0\n",
        )
        .unwrap();
        fs::set_permissions(&fake_agy, fs::Permissions::from_mode(0o755)).unwrap();
        let ready_deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while let Err(err) = std::process::Command::new(&fake_agy)
            .arg("--version")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
        {
            if err.kind() != std::io::ErrorKind::ExecutableFileBusy
                || std::time::Instant::now() >= ready_deadline
            {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }

        fixture
            .manager
            .set_executable("agy", Some(fake_agy.to_str().unwrap()))
            .unwrap();

        let wait_file = |path: &Path| -> String {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            loop {
                if let Ok(content) = fs::read_to_string(path) {
                    if let Some(line) = content.strip_suffix('\n') {
                        return line.trim_end_matches('\r').to_string();
                    }
                }
                if std::time::Instant::now() >= deadline {
                    panic!("未讀到完整輸出 {}", path.display());
                }
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
        };

        // 1. agy 會話（預設）：子程序收到 AGY_CLI_DISABLE_AUTO_UPDATE=true。
        let out_default = scratch.path().join("agy-default.txt");
        let (default_profile_id, _) = fixture
            .manager
            .add_profile(
                "agy",
                agents::Profile {
                    name: "记录输出".into(),
                    env: vec![agents::EnvVar {
                        name: "FAKE_AGY_OUT".into(),
                        value: out_default.to_string_lossy().into_owned(),
                    }],
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let mut req_default = launch(&fixture, None, None);
        req_default.agent = "agy".into();
        req_default.profile = Some(default_profile_id);
        let agy_default = fixture.manager.create(req_default).unwrap();
        started.ids.push(agy_default.id.clone());
        assert_eq!(wait_file(&out_default), "true");
        fixture.manager.terminate(&agy_default.id).unwrap();

        // 2. agy 會話（配置明確設為 false）：尊重使用者原值，不覆蓋。
        let out_override = scratch.path().join("agy-override.txt");
        let (override_profile_id, _) = fixture
            .manager
            .add_profile(
                "agy",
                agents::Profile {
                    name: "允许自动更新".into(),
                    env: vec![
                        agents::EnvVar {
                            name: "FAKE_AGY_OUT".into(),
                            value: out_override.to_string_lossy().into_owned(),
                        },
                        agents::EnvVar {
                            name: agents::AGY_DISABLE_AUTO_UPDATE_ENV.into(),
                            value: "false".into(),
                        },
                    ],
                    ..agents::Profile::default()
                },
            )
            .unwrap();
        let mut req_override = launch(&fixture, None, None);
        req_override.agent = "agy".into();
        req_override.profile = Some(override_profile_id);
        let agy_override = fixture.manager.create(req_override).unwrap();
        started.ids.push(agy_override.id.clone());
        assert_eq!(wait_file(&out_override), "false");

        // 3. 附屬終端（open_shell）：使用者在裡面手動執行 agy 時同樣繼承 AGY_CLI_DISABLE_AUTO_UPDATE=true。
        let out_companion = scratch.path().join("companion-shell.txt");
        let companion_cmd = format!(
            "printf '%s\\n' \"$AGY_CLI_DISABLE_AUTO_UPDATE\" > '{}'",
            out_companion.display()
        );
        let companion = fixture
            .manager
            .open_shell(
                &agy_override.id,
                None,
                None,
                None,
                Some("附属终端"),
                Some(&companion_cmd),
            )
            .unwrap();
        started.ids.push(companion.id.clone());
        assert_eq!(wait_file(&out_companion), "true");
        let _ = fixture.manager.terminate(&companion.id);
        fixture.manager.terminate(&agy_override.id).unwrap();

        // 4. 一般終端（獨立 shell 會話）：子程序收到 AGY_CLI_DISABLE_AUTO_UPDATE=true。
        let out_shell = scratch.path().join("plain-shell.txt");
        let shell_cmd = format!(
            "printf '%s\\n' \"$AGY_CLI_DISABLE_AUTO_UPDATE\" > '{}'",
            out_shell.display()
        );
        let mut req_shell = launch(&fixture, None, None);
        req_shell.agent = "shell".into();
        req_shell.args = vec!["-c".into(), shell_cmd];
        let plain_shell = fixture.manager.create(req_shell).unwrap();
        started.ids.push(plain_shell.id.clone());
        assert_eq!(wait_file(&out_shell), "true");
        let _ = fixture.manager.terminate(&plain_shell.id);
    }

    #[test]
    fn session_snapshot_tracks_pending_approval_count_and_omits_when_empty() {
        use crate::approvals::{answer, drive_for_test, pending_for_test, Decision};

        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());

        // 0 條待審批：省略 approval 與 pendingApprovalCount，不增加舊快照體積。
        let empty = runtime.snapshot();
        assert!(empty.get("approval").is_none());
        assert!(empty.get("pendingApprovalCount").is_none());

        // 1 條待審批：帶出該條且 pendingApprovalCount 為 1。
        let (p1, mut rx1) = pending_for_test(
            "a1",
            json!({ "tool_name": "Bash", "tool_input": { "command": "echo 1" } }),
        );
        runtime.approvals.lock().unwrap().push(p1);
        let one = runtime.snapshot();
        assert_eq!(one["approval"]["id"], "a1");
        assert_eq!(one["pendingApprovalCount"], 1);

        // 多條併發待審批（含 hook 審批與 Codex drive 提問）：approval 維持最早一條，計數等於實際佇列長度。
        let (p2, mut rx2) = pending_for_test(
            "a2",
            json!({ "tool_name": "Bash", "tool_input": { "command": "echo 2" } }),
        );
        let p3 = drive_for_test(
            "q3",
            json!({
                "tool_name": "request_user_input",
                "tool_input": {
                    "questions": [{
                        "id": "env",
                        "header": "环境",
                        "question": "选择哪个环境？",
                        "options": [{ "label": "测试", "description": "" }]
                    }]
                }
            }),
        );
        {
            let mut approvals = runtime.approvals.lock().unwrap();
            approvals.push(p2);
            approvals.push(p3);
        }
        let three = runtime.snapshot();
        assert_eq!(three["approval"]["id"], "a1");
        assert_eq!(three["pendingApprovalCount"], 3);

        // 關閉第 1 條後，approval 推進至第 2 條且 pendingApprovalCount 正確遞減為 2。
        answer(&runtime, "a1", Decision::Allow, None, None).unwrap();
        assert!(rx1.try_recv().unwrap().is_some());
        let two = runtime.snapshot();
        assert_eq!(two["approval"]["id"], "a2");
        assert_eq!(two["pendingApprovalCount"], 2);

        // 關閉第 2 條後，只剩第 3 條且 pendingApprovalCount 為 1。
        answer(&runtime, "a2", Decision::Deny, None, None).unwrap();
        assert!(rx2.try_recv().unwrap().is_some());
        let last = runtime.snapshot();
        assert_eq!(last["approval"]["id"], "q3");
        assert_eq!(last["pendingApprovalCount"], 1);

        // 全部關閉後，approval 與 pendingApprovalCount 均省略。
        answer(&runtime, "q3", Decision::Terminal, None, None).unwrap();
        let cleared = runtime.snapshot();
        assert!(cleared.get("approval").is_none());
        assert!(cleared.get("pendingApprovalCount").is_none());
    }

    #[test]
    fn first_with_count_attaches_question_lead_and_ignores_closed_entries() {
        use crate::approvals::{answer, display, first_with_count, pending_for_test, Decision};

        let fixture = fixture();
        let runtime = writable(&fixture, &Captured::default());
        runtime.shown.lock().unwrap().hooked = true;
        let _ = display(
            &runtime,
            &json!({
                "hook_event_name": "MessageDisplay",
                "prompt_id": "p1",
                "message_id": "m1",
                "index": 0,
                "final": true,
                "delta": "请先确认部署目标。"
            }),
        );

        let (p1, _rx1) = pending_for_test(
            "a1",
            json!({ "tool_name": "Bash", "tool_input": { "command": "ls" } }),
        );
        let (p2, _rx2) = pending_for_test(
            "q2",
            json!({
                "tool_name": "AskUserQuestion",
                "prompt_id": "p1",
                "tool_input": {
                    "questions": [{
                        "question": "继续吗？",
                        "header": "确认",
                        "multiSelect": false,
                        "options": [{ "label": "继续" }]
                    }]
                }
            }),
        );
        {
            let mut approvals = runtime.approvals.lock().unwrap();
            approvals.push(p1);
            approvals.push(p2);
        }
        assert_eq!(
            first_with_count(&runtime).map(|(a, n)| (a.id, n)),
            Some(("a1".into(), 2))
        );

        // 關閉第 1 條（尚未從 Vec 移除）後，只計未關閉項目並帶上提問上文 lead。
        answer(&runtime, "a1", Decision::Allow, None, None).unwrap();
        let (next, count) = first_with_count(&runtime).expect("应返回下一条待回答提问");
        assert_eq!(next.id, "q2");
        assert_eq!(count, 1);
        assert_eq!(next.lead.as_deref(), Some("请先确认部署目标。"));
    }

    #[test]
    fn registered_without_startup_prompt_does_not_advance_ready_or_stall_wait_started() {
        let fixture = fixture();
        let captured = Captured::default();
        let boot = now().saturating_sub(450);
        let runtime = live(&fixture, &captured, Some(424_901), boot);
        runtime
            .output_at
            .store(boot.saturating_add(120), Ordering::Relaxed);
        runtime.queue.lock().unwrap().mark_fresh();

        let info = runtime.info.lock().unwrap().clone();
        let registry = fixture.manager.native.claude_dir.join("sessions");
        fs::create_dir_all(&registry).unwrap();
        let value = json!({
            "pid": 424_901,
            "sessionId": BOUND,
            "startedAt": info.created_at,
            "status": "idle",
            "statusUpdatedAt": info.created_at + 1
        });
        fs::write(registry.join("424901.json"), value.to_string()).unwrap();

        assert_eq!(
            fixture.manager.cli_view(&runtime),
            (CliState::Idle, CliDetail::default())
        );
        assert!(runtime.registered.load(Ordering::Relaxed));
        assert_eq!(runtime.ready.load(Ordering::Relaxed), 0);

        let before = std::time::Instant::now();
        runtime.wait_started();
        assert!(
            before.elapsed() < std::time::Duration::from_millis(200),
            "wait_started took {:?}",
            before.elapsed()
        );
    }

    #[test]
    fn launch_initial_prompt_queues_first_message_and_hibernate_persists_on_terminate() {
        let decoded: Launch = serde_json::from_value(json!({
            "projectId": "p1",
            "agent": "claude",
            "firstMessage": "第一句提示"
        }))
        .unwrap();
        assert_eq!(decoded.initial_prompt.as_deref(), Some("第一句提示"));

        let fixture = fixture();
        let _shutdown = Shutdown(&fixture.manager);
        let blank = fixture
            .manager
            .create(Launch {
                initial_prompt: Some("   \n\t ".into()),
                ..launch(&fixture, None, None)
            })
            .unwrap();
        assert!(fixture.manager.queued_items(&blank.id).is_empty());
        let blank_rt = fixture.manager.find(&blank.id).unwrap();
        blank_rt.wait_shell_ready();
        fixture.manager.terminate(&blank.id).unwrap();

        let created = fixture
            .manager
            .create(Launch {
                initial_prompt: Some("帮我检查测试".into()),
                ..launch(&fixture, None, None)
            })
            .unwrap();
        let queued = fixture.manager.queued_items(&created.id);
        assert_eq!(queued.len(), 1);
        assert_eq!(queued[0].text, "帮我检查测试");
        assert_eq!(fixture.store.session_queue(&created.id).unwrap().len(), 1);

        let runtime = fixture.manager.find(&created.id).unwrap();
        runtime.wait_shell_ready();
        fixture.manager.terminate_with(&created.id, true).unwrap();

        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        loop {
            let stored = fixture.store.session(&created.id).unwrap();
            if stored.status == "exited" {
                assert!(stored.hibernated);
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "会话 30 秒内未保存退出状态"
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert_eq!(runtime.snapshot()["hibernated"], json!(true));
    }

    #[test]
    fn list_caches_stored_entries_overlays_live_runtimes_and_invalidates_on_mutations() {
        let fixture = fixture();
        let first = session(&fixture, "claude", Some(BOUND));
        let killer = Killer::default();
        let live = running(&fixture, &killer);
        let live_id = live.info.lock().unwrap().id.clone();

        // 首次 list() 建立已結束會話快取，同時即時疊加記憶體中運行會話快照。
        let initial = fixture.manager.list().unwrap();
        assert_eq!(initial.len(), 2);
        let ptr_before = Arc::as_ptr(
            &fixture
                .manager
                .stored_catalog_cache
                .read()
                .unwrap()
                .as_ref()
                .unwrap()
                .1,
        );
        let second_call = fixture.manager.list().unwrap();
        let ptr_after = Arc::as_ptr(
            &fixture
                .manager
                .stored_catalog_cache
                .read()
                .unwrap()
                .as_ref()
                .unwrap()
                .1,
        );
        assert_eq!(
            ptr_before, ptr_after,
            "目錄表未變動時應直接命中同一份快取切片"
        );
        assert_eq!(initial, second_call);

        // 執行中會話的即時狀態更新無需重建儲存目錄快取即可反映在 list() 結果中。
        *live.name.lock().unwrap() = Some("实时运行标题".into());
        assert_eq!(listed(&fixture, &live_id)["name"], "实时运行标题");
        assert_eq!(
            Arc::as_ptr(
                &fixture
                    .manager
                    .stored_catalog_cache
                    .read()
                    .unwrap()
                    .as_ref()
                    .unwrap()
                    .1
            ),
            ptr_before
        );

        // 修改自訂名稱、主題、置頂或隱藏皆立即使目錄快取失效並回傳最新值。
        fixture
            .store
            .set_session_name(&first.id, Some("已重命名"))
            .unwrap();
        assert_eq!(listed(&fixture, &first.id)["name"], "已重命名");
        fixture
            .store
            .set_session_topic(&first.id, Some("性能优化讨论"))
            .unwrap();
        assert_eq!(listed(&fixture, &first.id)["topic"], "性能优化讨论");
        fixture.store.set_session_pin(&first.id, Some(777)).unwrap();
        assert_eq!(listed(&fixture, &first.id)["pinnedAt"], 777);
    }

    #[test]
    fn question_record_rechecks_slow_down_and_stop() {
        let waits: Vec<_> = (0..100).map_while(record_recheck_wait).collect();
        // 前 5 秒查得密，紀錄一寫好就補齊卡片。
        let quick: std::time::Duration = waits.iter().take(25).sum();
        assert_eq!(quick, std::time::Duration::from_secs(5));
        // 一直對不上時約一分鐘後停止，不會整段等待期間都在讀檔。
        let total: std::time::Duration = waits.iter().sum();
        assert_eq!(total, std::time::Duration::from_secs(60));
        assert!(waits.windows(2).all(|pair| pair[0] <= pair[1]));
        assert_eq!(record_recheck_wait(u32::MAX), None);
    }

    #[test]
    fn agy_collapsed_long_question_blocks_steer_and_queue_when_unmatched_and_drives_offscreen_options(
    ) {
        let mut fixture = fixture();
        fixture.manager.native = Arc::new(
            Native::new(
                fixture._directory.path().join("claude"),
                fixture._directory.path().join("codex"),
            )
            .with_agy_dir(fixture._directory.path().join("agy")),
        );
        let captured = Captured::default();
        let runtime = agy_live(&fixture, &captured, 424_410);
        *runtime.size.lock().unwrap() = (48, 22);
        runtime.set_screen_drive_timings_for_test(400, 0);

        let runtime_id = runtime.info.lock().unwrap().id.clone();
        let sl_dir = fixture.manager.statusline_dir().unwrap();
        fs::create_dir_all(&sl_dir).unwrap();
        let ts = now();
        fs::write(
            sl_dir.join(format!("{runtime_id}.json")),
            json!({
                "product": "antigravity",
                "at": ts,
                "agent_state": "tool_use",
                "conversation_id": BOUND,
            })
            .to_string(),
        )
        .unwrap();

        let long_init = include_bytes!("harness/agy/testdata/1.6.4-question-zh-long.bin");
        let long_scrolled =
            include_bytes!("harness/agy/testdata/1.6.4-question-zh-long-scrolled.bin");
        append_screen_bytes(&runtime, long_init);

        // 1. 紀錄尚未寫好（或核對不符）時：不建可作答卡片、退路選項亦為 None，但狀態必為 Waiting，
        //    插入當前回合（409 閘門）被擋下且佇列中的排隊訊息不會被送出。
        assert!(runtime.screen_prompt().is_none());
        assert!(runtime.screen_wait().unwrap().choices.is_none());
        let (cli_st, _) = fixture.manager.cli_view(&runtime);
        assert_eq!(cli_st, CliState::Waiting);
        runtime.observe_cli(cli_st, Default::default(), ts);
        assert_eq!(
            crate::queue::input_state(&fixture.manager, &runtime),
            CliState::Waiting
        );
        let steered = runtime
            .submit_if("插入当前回合的消息", || {
                crate::queue::input_state(&fixture.manager, &runtime) != CliState::Waiting
            })
            .unwrap();
        assert!(!steered, "讀不出卡片的提問面板下插入當前回合必須被拒絕");
        runtime
            .queue
            .lock()
            .unwrap()
            .push("排队的后续消息", ts)
            .unwrap();
        for step in 1..=5 {
            assert!(
                runtime
                    .queue
                    .lock()
                    .unwrap()
                    .next(cli_st, ts + step * 1_000)
                    .is_none(),
                "Waiting 期間佇列訊息必須留在佇列中不得送出"
            );
        }
        assert!(captured.0.lock().unwrap().is_empty());

        // 2. 寫入相符的 transcript_full.jsonl：立即補齊全部 5 個長選項並保持捲動前後指紋不變，
        //    從卡片選擇畫面外的第 5 項可逐步捲動核對編號並提交。
        let expected_q = "请确认这次改版的整体方案，下面几项都会影响后续排期，请选择其中一项：";
        let suffix = "采用服务端渲染并在首屏内联关键样式，其余资源按需加载，同时保留旧版接口两个版本以便回退（推荐，改动最小，风险可控，预计影响三个页面）";
        let full_opts: Vec<String> = ["一", "二", "三", "四", "五"]
            .iter()
            .map(|c| format!("方案{c}：{suffix}"))
            .collect();
        let folder = fixture
            .manager
            .native
            .agy_dir
            .join("brain")
            .join(BOUND)
            .join(".system_generated/logs");
        fs::create_dir_all(&folder).unwrap();
        let row = json!({
            "type": "PLANNER_RESPONSE",
            "source": "MODEL",
            "step_index": 21,
            "tool_calls": [{
                "name": "ask_question",
                "args": {"questions": [{"question": expected_q, "options": full_opts}]}
            }]
        });
        fs::write(folder.join("transcript_full.jsonl"), format!("{row}\n")).unwrap();

        let prompt = runtime.screen_prompt().expect("紀錄就緒後應建出完整提問卡");
        assert_eq!(prompt.questions[0].options.len(), 5);
        assert_eq!(prompt.options.len(), 6);
        let init_fp = prompt.fingerprint.clone();
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(prompt),
            10_000,
        ));
        let card = crate::approvals::first(&runtime).unwrap();

        let full_opts_cb = full_opts.clone();
        let cur_num = Arc::new(AtomicUsize::new(1));
        let cur_cb = Arc::clone(&cur_num);
        let sent = install_reactive(&runtime, move |bytes, rt| {
            if bytes == b"\x1b[B" {
                let next_num = cur_cb.fetch_add(1, Ordering::Relaxed) + 1;
                if next_num == 4 {
                    // 第 4 項直接使用 1.6.4 實錄的捲動畫面，驗證實錄捲動幀指紋一致！
                    append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                    append_screen_bytes(rt, long_scrolled);
                } else {
                    let above = next_num - 1;
                    let below = 6 - next_num;
                    let label = &full_opts_cb[next_num - 1];
                    let frame = format!(
                        "\x1b[2J\x1b[HQuestion\r\n────────────────────────────────────────────────\r\n\
                         Question 1/1:\r\n{expected_q}\r\n  ↑ {above} more\r\n> {next_num}.\r\n{label}\r\n  ↓ {below} more\r\n  ↑/↓ Navigate · enter Select · esc Skip\r\n"
                    );
                    append_screen_bytes(rt, frame.as_bytes());
                }
            } else if bytes == b"\r" {
                append_screen_bytes(rt, b"\x1b[2J\x1b[H");
                append_screen_bytes(
                    rt,
                    include_bytes!("harness/agy/testdata/1.5.26-confirm-command-done.bin"),
                );
            }
        });

        let mut answers = serde_json::Map::new();
        answers.insert(expected_q.into(), json!(full_opts[4]));
        crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card.id,
            crate::approvals::Decision::Answer,
            None,
            Some(&answers),
            None,
        )
        .expect("選擇收合在畫面外的第 5 個長選項應捲動核對後成功作答");
        assert_eq!(
            sent.lock().unwrap().as_slice(),
            &[
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\x1b[B".to_vec(),
                b"\r".to_vec(),
            ]
        );
        assert!(crate::approvals::first(&runtime).is_none());

        // 3. 若移動途中游標停在錯誤編號（例如畫面卡在第 4 項不動），必須中止回 Uncertain 且絕不送出最後的 Enter。
        append_screen_bytes(&runtime, b"\x1b[2J\x1b[H");
        append_screen_bytes(&runtime, long_scrolled);
        let scrolled_prompt = runtime.screen_prompt().unwrap();
        assert_eq!(scrolled_prompt.fingerprint, init_fp);
        assert_eq!(scrolled_prompt.cursor, 3);
        let _ = crate::approvals::sync_screen_approval(&fixture.store, &runtime, None, 11_000);
        assert!(crate::approvals::sync_screen_approval(
            &fixture.store,
            &runtime,
            Some(scrolled_prompt),
            12_000,
        ));
        let card2 = crate::approvals::first(&runtime).unwrap();
        let sent_stuck = install_reactive(&runtime, |_bytes, _rt| {
            // 故意不移動游標，保持停在第 4 項。
        });
        let stuck_err = crate::approvals::answer_with_options(
            &fixture.store,
            &runtime,
            &card2.id,
            crate::approvals::Decision::Answer,
            None,
            Some(&answers),
            None,
        )
        .unwrap_err();
        assert!(matches!(
            stuck_err,
            crate::approvals::AnswerError::Uncertain(_)
        ));
        assert!(
            !sent_stuck.lock().unwrap().iter().any(|b| b == b"\r"),
            "游標編號核對不上時絕不可送出最後的 Enter"
        );
    }
}

#[cfg(all(test, unix))]
mod agent_tests {
    use super::*;
    use std::{ffi::OsString, fs, os::unix::fs::PermissionsExt};

    fn executable(path: &Path) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "#!/usr/bin/env node\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn custom_executables_are_validated_and_persisted() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let home = directory.path().join("home");
        let nvm = home.join(".nvm/versions/node/v24.16.0/bin/codex");
        executable(&nvm);
        let custom = directory.path().join("tools/codex-dev");
        executable(&custom);
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home.clone()), Some(OsString::new()));
        let manager = Manager::new(
            directory.path().join("replay"),
            Arc::clone(&store),
            Arc::new(native),
        );
        let text = |path: &Path| path.to_string_lossy().into_owned();

        let found = manager.agent("codex").unwrap();
        assert!(found.available);
        assert_eq!(found.executable, text(&nvm));
        assert_eq!(found.custom, None);
        assert_eq!(found.candidates.first(), Some(&text(&nvm)));
        let shape = serde_json::to_value(&found).unwrap();
        assert_eq!(shape["custom"], Value::Null);
        assert!(shape["candidates"].is_array());

        let chosen = manager
            .set_executable("codex", Some(&text(&custom)))
            .unwrap();
        assert_eq!(
            (chosen.executable.as_str(), chosen.custom.as_deref()),
            (text(&custom).as_str(), Some(text(&custom).as_str()))
        );
        assert_eq!(
            store.setting("agent.codex.executable").unwrap(),
            Some(text(&custom))
        );
        // 自訂路徑失效時改用搜尋結果，但仍回報使用者的設定。
        fs::set_permissions(&custom, fs::Permissions::from_mode(0o644)).unwrap();
        let fallback = manager.agent("codex").unwrap();
        assert_eq!(fallback.executable, text(&nvm));
        assert_eq!(fallback.custom, Some(text(&custom)));

        let error = |id: &str, path: Option<&str>| {
            manager.set_executable(id, path).unwrap_err().to_string()
        };
        assert_eq!(error("codex", Some(&text(&custom))), "这个文件不可执行");
        assert_eq!(error("codex", Some("bin/codex")), "路径必须是绝对路径");
        assert_eq!(error("shell", Some(&text(&nvm))), "不支持此 CLI");
        assert_eq!(error("other", None), "不支持此 CLI");
        assert_eq!(
            store.setting("agent.codex.executable").unwrap(),
            Some(text(&custom))
        );

        let cleared = manager.set_executable("codex", None).unwrap();
        assert_eq!(cleared.custom, None);
        assert_eq!(store.setting("agent.codex.executable").unwrap(), None);
        assert_eq!(
            manager
                .agents()
                .unwrap()
                .iter()
                .map(|agent| agent.id.as_str())
                .collect::<Vec<_>>(),
            ["claude", "codex", "agy", "shell"]
        );
    }

    #[test]
    fn codex_hooks_have_no_session_id_and_are_replaced_on_resume() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let native = Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        );
        let manager = Manager::new(directory.path().join("replay"), store, Arc::new(native));
        let codex = crate::harness::cli::of("codex").unwrap();
        let server = manager.hook_server();
        let attach = |hooks: &[&str]| {
            codex
                .attach_hooks(server.as_ref(), "s", Vec::new(), hooks)
                .0
        };
        let hooks = attach(&["approvals", "questions"]);
        assert_eq!((hooks[0].as_str(), hooks[2].as_str()), ("-c", "-c"));
        // 命令每個會話都一樣（會話 ID 照環境變數）：Codex 照命令記著信任，只要信任一次。
        assert!(
            hooks[1].starts_with("hooks.PermissionRequest=[{hooks=[{type=\"command\",command=\"'")
        );
        assert!(hooks[1].contains(" permission\",timeout=86400"));
        assert!(hooks[3].starts_with("hooks.PreToolUse=[{matcher=\"request_user_input\","));
        assert_eq!(
            attach(&["approvals", "questions"]),
            hooks,
            "同一個後端每次都一樣"
        );
        // 關掉提問卡：只掛審批的那一個。
        assert_eq!(attach(&["approvals"]), hooks[..2]);
        assert!(attach(&[]).is_empty());
        // 恢復時沿用的參數：拿掉上次掛的，使用者自己的設定照留。
        let resumed = crate::harness::codex::cli::without_hooks(
            [
                hooks.to_vec(),
                vec![
                    "-c".into(),
                    "model_reasoning_effort=\"high\"".into(),
                    format!("--config={}", hooks[3]),
                    "-c".into(),
                    "hooks.Stop=[{hooks=[{type=\"command\",command=\"notify\"}]}]".into(),
                    "resume".into(),
                    "abc".into(),
                ],
            ]
            .concat(),
        );
        assert_eq!(
            resumed,
            [
                "-c",
                "model_reasoning_effort=\"high\"",
                "-c",
                "hooks.Stop=[{hooks=[{type=\"command\",command=\"notify\"}]}]",
                "resume",
                "abc"
            ]
        );
    }

    #[test]
    fn hooks_can_be_switched_off_and_follow_the_cli_version() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let home = directory.path().join("home");
        let native = Native::new(home.join(".claude"), home.join(".codex"))
            .with_search(Some(home.clone()), Some(OsString::new()));
        let manager = Manager::new(
            directory.path().join("replay"),
            Arc::clone(&store),
            Arc::new(native),
        );
        let cli = |name: &str, version: &str| {
            let path = directory.path().join("bin").join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, format!("#!/bin/sh\necho '{version}'\n")).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
            path.to_string_lossy().into_owned()
        };
        let claude = cli("claude", "2.1.310 (Claude Code)");
        manager.set_executable("claude", Some(&claude)).unwrap();
        assert_eq!(
            manager.wanted_hooks("claude", &claude, directory.path()),
            ["approvals", "display", "statusline"]
        );
        // 關掉提問前的說明：記在設定表，之後啟動的不掛；頁面上照實寫。
        let listed = manager.set_agent_hook("claude", "display", false).unwrap();
        assert_eq!(listed["version"], "2.1.310");
        let flags = |listed: &Value| {
            listed["hooks"]
                .as_array()
                .unwrap()
                .iter()
                .map(|hook| {
                    (
                        hook["id"].as_str().unwrap().to_string(),
                        hook["enabled"].as_bool().unwrap(),
                    )
                })
                .collect::<Vec<_>>()
        };
        assert_eq!(
            flags(&listed),
            [
                ("approvals".to_string(), true),
                ("display".to_string(), false),
                ("statusline".to_string(), true)
            ]
        );
        assert_eq!(listed["hooks"][1]["supported"], true);
        assert_eq!(listed["hooks"][1]["trusted"], Value::Null);
        assert_eq!(
            manager.wanted_hooks("claude", &claude, directory.path()),
            ["approvals", "statusline"]
        );
        // 開回來；不認得的 hook、終端型的 CLI 不收。
        manager.set_agent_hook("claude", "display", true).unwrap();
        assert!(store
            .setting(&agents::hooks::off_key("claude"))
            .unwrap()
            .is_none());
        assert!(manager
            .set_agent_hook("claude", "questions", false)
            .is_err());
        assert!(manager.agent_hooks("shell").is_err());

        // Codex：0.166.0 起才掛；信任照它的 config.toml。
        let old = cli("codex-old", "codex-cli 0.150.0");
        assert!(manager
            .wanted_hooks("codex", &old, directory.path())
            .is_empty());
        let codex = cli("codex", "codex-cli 0.166.0");
        assert_eq!(
            manager.wanted_hooks("codex", &codex, directory.path()),
            ["approvals", "questions"]
        );
        manager.set_executable("codex", Some(&codex)).unwrap();
        fs::create_dir_all(home.join(".codex")).unwrap();
        fs::write(
            home.join(".codex/config.toml"),
            "[hooks.state.\"/<session-flags>/config.toml:permission_request:0:0\"]\ntrusted_hash = \"sha256:aa\"\n",
        )
        .unwrap();
        let listed = manager.agent_hooks("codex").unwrap();
        assert_eq!(listed["hooks"][0]["trusted"], true);
        assert_eq!(listed["hooks"][1]["trusted"], false);
    }

    #[test]
    fn hooks_of_older_holders_follow_the_agent() {
        // 新的保管程序記著掛了哪些；舊的沒記：Claude Code 照 shows 補上，Codex 那時還沒有。
        assert_eq!(
            launched_hooks(
                &serde_json::json!({ "hooks": ["approvals", "questions"] }),
                "codex"
            ),
            ["approvals", "questions"]
        );
        assert_eq!(
            launched_hooks(&serde_json::json!({ "shows": true }), "claude"),
            ["statusline", "approvals", "display"]
        );
        assert_eq!(
            launched_hooks(&serde_json::json!({}), "claude"),
            ["statusline", "approvals"]
        );
        assert!(launched_hooks(&serde_json::json!({}), "codex").is_empty());
    }

    #[test]
    fn the_message_display_hook_is_added_only_for_a_claude_code_that_knows_it() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&directory.path().join("data")).unwrap());
        let native = Native::new(
            directory.path().join("claude"),
            directory.path().join("codex"),
        );
        let manager = Manager::new(directory.path().join("replay"), store, Arc::new(native));
        let id = Uuid::new_v4().to_string();
        // Claude Code 的 hook 經 --settings 掛上（harness/claude/cli.rs）：傳回那一份 JSON，沒掛上是 None。
        let claude = crate::harness::cli::of("claude").unwrap();
        let server = manager.hook_server();
        let statusline_settings = |args: &[String], hooks: &[&str]| -> Option<String> {
            let (args, attached) = claude.attach_hooks(server.as_ref(), &id, args.to_vec(), hooks);
            attached.then(|| args.last().unwrap().clone())
        };
        let settings = |shows: bool| -> Value {
            let hooks: &[&str] = if shows {
                &["approvals", "display", "statusline"]
            } else {
                &["approvals", "statusline"]
            };
            serde_json::from_str(&statusline_settings(&[], hooks).unwrap()).unwrap()
        };
        let plain = settings(false);
        assert!(plain["hooks"]["PermissionRequest"].is_array());
        assert!(plain["hooks"].get("MessageDisplay").is_none());
        // 掛上時是 async（畫面不等它），交給同一個入口的 display 子命令。
        let shown = settings(true);
        let hook = &shown["hooks"]["MessageDisplay"][0]["hooks"][0];
        assert_eq!(hook["async"], true);
        assert!(hook["command"]
            .as_str()
            .unwrap()
            .ends_with(&format!(" display {id}")));
        assert!(shown["hooks"]["PermissionRequest"].is_array());
        // 自己帶了 --settings 的什麼都不加。
        assert!(statusline_settings(&["--settings".into(), "{}".into()], &["approvals"]).is_none());
        // 設定裡關掉的不放：只留額度時沒有 hooks，一個都不掛時不加 --settings。
        let only: Value =
            serde_json::from_str(&statusline_settings(&[], &["statusline"]).unwrap()).unwrap();
        assert!(only["statusLine"].is_object() && only.get("hooks").is_none());
        let approvals: Value =
            serde_json::from_str(&statusline_settings(&[], &["approvals"]).unwrap()).unwrap();
        assert!(approvals.get("statusLine").is_none());
        assert!(approvals["hooks"]["PermissionRequest"].is_array());
        assert!(statusline_settings(&[], &[]).is_none());

        // 照 --version：2.1.152 起才掛；問不出來不掛；執行檔換了（大小、修改時間變了）就再問。
        let display = agents::hooks::of("claude")
            .iter()
            .find(|hook| hook.id == "display")
            .unwrap();
        let shows_messages = |program: &Path, path: Option<&std::ffi::OsString>, cwd: &Path| {
            hook_fits(display, cli_version(program, path, cwd).as_deref())
        };
        let program = directory.path().join("bin/claude");
        let write = |body: &str| {
            fs::create_dir_all(program.parent().unwrap()).unwrap();
            fs::write(&program, format!("#!/bin/sh\n{body}\n")).unwrap();
            fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
        };
        write("echo '2.1.310 (Claude Code)'");
        assert!(shows_messages(&program, None, directory.path()));
        write("echo '2.1.99 (Claude Code)'");
        assert!(!shows_messages(&program, None, directory.path()));
        write("echo '2.1.152 (Claude Code)' ");
        assert!(shows_messages(&program, None, directory.path()));
        write("exit 1");
        assert!(!shows_messages(&program, None, directory.path()));
        assert!(!shows_messages(
            &directory.path().join("bin/missing"),
            None,
            directory.path()
        ));
    }

    #[test]
    fn held_ack_worker_sends_interactive_chunk_immediately_and_coalesces_pty_bursts() {
        let directory = tempfile::tempdir().unwrap();
        let socket = holder::socket_path(directory.path(), "88888888-8888-4888-8888-888888888888");
        std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
        let listener = crate::system::ipc::Listener::bind_private(&socket).unwrap();

        let server = std::thread::spawn(move || -> Vec<u64> {
            let mut stream = listener.incoming().next().unwrap().unwrap();
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(3)))
                .unwrap();
            let mut hdr = [0u8; 5];
            stream.read_exact(&mut hdr).unwrap();
            let len = u32::from_be_bytes(hdr[1..].try_into().unwrap()) as usize;
            let mut hello = vec![0u8; len];
            stream.read_exact(&mut hello).unwrap();

            let welcome = serde_json::to_vec(&serde_json::json!({
                "version": holder::VERSION,
                "pid": std::process::id(),
                "start": 0,
                "end": 0,
                "from": 0,
                "exit": null,
                "cols": 80,
                "rows": 24,
                "meta": {},
            }))
            .unwrap();
            stream.write_all(&[101]).unwrap();
            stream
                .write_all(&(welcome.len() as u32).to_be_bytes())
                .unwrap();
            stream.write_all(&welcome).unwrap();

            let mut acks = Vec::new();
            loop {
                if stream.read_exact(&mut hdr).is_err() {
                    break;
                }
                let plen = u32::from_be_bytes(hdr[1..].try_into().unwrap()) as usize;
                let mut payload = vec![0u8; plen];
                stream.read_exact(&mut payload).unwrap();
                match hdr[0] {
                    5 => acks.push(u64::from_be_bytes(payload.try_into().unwrap())),
                    6 => break,
                    _ => {}
                }
            }
            acks
        });

        let (link, _, _reader) = holder::Link::connect(&socket, Some(0)).unwrap();
        // 閒置後的第一筆小塊互動輸出立即送出 ACK，零計時器延遲。
        let t0 = std::time::Instant::now();
        link.ack(12);
        assert!(link.flush_ack(std::time::Duration::from_millis(200)));
        assert!(t0.elapsed() < std::time::Duration::from_millis(100));

        // 連續 4095 位元組（Linux PTY 單次最大讀取量）應合併成 64 KiB 批次並只送最新位置，不會每塊各送一筆。
        let mut end = 12u64;
        for _ in 0..80 {
            end += 4095;
            link.ack(end);
        }
        link.done();
        let acks = server.join().unwrap();
        assert_eq!(acks.first().copied(), Some(12));
        assert_eq!(acks.last().copied(), Some(end));
        assert!(
            acks.len() <= 10,
            "80 筆 4095 位元組應合併成少量最新 ACK，實際：{acks:?}"
        );
    }
}
