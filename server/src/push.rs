//! 系統推送（Web Push）：所有裝置的頁面都不在眼前時，把「需要你」與「這一輪完成了」推到
//! 訂閱過的裝置，鎖屏也看得到。要不要推全在後端判斷（CLI 狀態、提醒、佇列都在這裡），
//! 隨佇列的迴圈每秒看一次（見 `queue::flush`）；送出另開非同步工作，不卡 PTY 讀取與佇列。
//!
//! - 需要你：CLI 的狀態變成等你（權限確認、提問），或 CLI 自己送出的提醒（OSC 9/777 通知、響鈴）。
//!   Claude Code 閒置時「等你輸入」的通知不算（那是這一輪做完了），CLI 空著時的提醒也不算。
//!   同一件事的幾個訊號（程序登記、通知文字）先等一下，併成一則。
//! - 完成了：CLI 從忙變回空閒、確定空下來了，而且沒有排隊的訊息（佇列會接著送下一則）。
//!   一輪最多一則；跟著這一輪結束送出的通知文字（例如 Codex 的回覆摘要）併進同一則。
//! - 任何一台裝置的頁面在眼前就不推：頁內提醒已經涵蓋。頁面以工作區事件連線回報（見 `events`）。
//! - 本機的 App（macOS 的 Tap-Code.app）連著通知串流（`stream`）：要推的每一則也送一份給它，由它用系統
//!   通知顯示；判斷跟推送一樣，沒有訂閱推送的裝置時也送。
//! - 通知渠道（設定 → 通知，見 channels.rs）：iOS 版收不到系統推送，「需要你」、「一轮完成」與額度提醒另外送到
//!   使用者設的 Bark 或 Webhook。三種送法都經 `Push::dispatch`，內容同一份；關於某個會話的，渠道另帶 App 的網址
//!   （`Message::app_link`），點了在 Tap-Code 客户端裡打開那個會話。
//!
//! 內容在後端加密（RFC 8291），推送服務看不到；日誌不寫收件地址、金鑰或通知內容。

use crate::{
    approvals::Approval,
    auth::TokenId,
    http::ApiError,
    queue::CliState,
    sessions::{Attention, Runtime},
    storage::{now, PushSubscription, SessionInfo, Store},
    webpush::{self, Outcome, Target, Urgency, Vapid},
    AppState,
};
use anyhow::{bail, Context, Result};
use axum::{
    extract::State,
    http::{header, HeaderMap, StatusCode},
    response::{
        sse::{Event as SseEvent, KeepAlive, Sse},
        IntoResponse,
    },
    Extension, Json,
};
use futures_util::Stream;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    convert::Infallible,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::sync::broadcast;

/// 存 VAPID 私鑰的設定鍵。
const VAPID_SETTING: &str = "push.vapidKey";
/// 沒有其他聯絡方式時的 `sub`。Apple 不收 localhost、.local 這類網域（回 403 BadJwtToken）。
const FALLBACK_SUBJECT: &str = "mailto:tap-code@example.com";
/// 裝置不在線時推送服務最多保留多久（秒）。
const TTL: u32 = 3600;
/// CLI 要連續空著這麼多次（每秒看一次）才算這一輪做完，與佇列相同。
const SETTLE: u8 = 2;
/// 「需要你」的訊號先等這麼久，把同一件事的其他訊號併進來（毫秒）。
const GRACE_MS: u64 = 1500;
/// 剛為通知推過「需要你」，這麼久之內 CLI 才變成等你，就當作同一件事（毫秒）。
const RECENT_MS: u64 = 10_000;
/// 只有響鈴（沒有文字、CLI 也不是在等你）的提醒，同一個會話這麼久最多推一次（毫秒）：
/// 終端裡的程式一直響鈴時不會一直推。
const BELL_MS: u64 = 60_000;
/// 頁面這麼久沒有任何動靜（連 ping 都沒回），就不再算它在眼前（毫秒）。
const HEARD_MS: u64 = 10_000;
/// 在眼前的頁面每 15 秒重報一次；這麼久沒報就不再算（手機鎖屏時可能來不及說）。
const REPORTED_MS: u64 = 45_000;
const TITLE_CHARS: usize = 80;
const DETAIL_CHARS: usize = 140;

/// 要推的事（由 `Tracker::observe` 判斷）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Notice {
    /// 卡在你身上。`detail` 是 CLI 通知裡有內容的文字；`waiting` 表示 CLI 的狀態是等你；
    /// `bell` 表示只有響鈴、沒有文字。
    NeedsYou {
        detail: Option<String>,
        waiting: bool,
        bell: bool,
    },
    /// 這一輪做完了；`detail` 是同時送出的通知文字。
    Finished { detail: Option<String> },
}

impl Notice {
    pub fn body(&self) -> String {
        match self {
            Self::NeedsYou {
                detail: Some(detail),
                ..
            } => format!("需要你确认：{detail}"),
            Self::NeedsYou { bell: true, .. } => "终端响铃，可能在等你处理".into(),
            Self::NeedsYou { .. } => "在等你回应".into(),
            Self::Finished {
                detail: Some(detail),
            } => format!("这一轮完成了：{detail}"),
            Self::Finished { detail: None } => "这一轮完成了".into(),
        }
    }

    fn urgency(&self) -> Urgency {
        match self {
            Self::NeedsYou { .. } => Urgency::High,
            Self::Finished { .. } => Urgency::Normal,
        }
    }
}

/// 一個會話這一刻的事實（每秒取一次）。
pub struct Facts<'a> {
    pub running: bool,
    /// 這一刻的 CLI 狀態；判斷不出來時是 `Unknown`（沿用上次知道的）。
    pub cli: CliState,
    /// 還沒看過的提醒（任何一台裝置看了就清掉）。
    pub attention: Option<&'a Attention>,
    /// 還有排隊的訊息。
    pub queued: bool,
}

/// 每個會話的推送判斷。
#[derive(Default)]
pub struct Tracker {
    /// 處理過的最新一則提醒（`Attention::at`）。
    attention: u64,
    /// 上次知道的 CLI 狀態。
    cli: Option<CliState>,
    /// 這一輪還沒做完（看過忙或等你，還沒判斷過做完）。
    working: bool,
    /// 這一輪之後連續看到空閒的次數。
    idle: u8,
    /// 還在等同一件事其他訊號的「需要你」。
    pending: Option<Pending>,
    /// 這次等你已經推過了（CLI 離開等你之前不再推）。
    asked: bool,
    /// 上次推「需要你」的時間。
    needed: Option<u64>,
}

#[derive(Default)]
struct Pending {
    since: u64,
    detail: Option<String>,
    bell: bool,
}

impl Tracker {
    pub fn observe(&mut self, facts: &Facts, at: u64) -> Option<Notice> {
        if !facts.running {
            *self = Self {
                attention: self.attention,
                ..Self::default()
            };
            return None;
        }
        if facts.cli != CliState::Unknown {
            let previous = self.cli.replace(facts.cli);
            match facts.cli {
                // 停下來等子代理也還沒做完：它們回報時 CLI 會接著做，等真正空下來才推「完成了」。
                CliState::Busy | CliState::Background => {
                    self.working = true;
                    self.idle = 0;
                    self.asked = false;
                }
                CliState::Waiting => {
                    self.working = true;
                    self.idle = 0;
                    if previous != Some(CliState::Waiting) {
                        // 通知比程序登記先到、剛為它推過：同一件事，不再推一次。
                        if self
                            .needed
                            .is_some_and(|needed| at.saturating_sub(needed) < RECENT_MS)
                        {
                            self.asked = true;
                        }
                        if !self.asked {
                            self.pending.get_or_insert(Pending {
                                since: at,
                                ..Pending::default()
                            });
                        }
                    }
                }
                CliState::Idle => {
                    self.asked = false;
                    if self.working {
                        self.idle = self.idle.saturating_add(1);
                    }
                }
                CliState::Unknown => {}
            }
        }
        if let Some(attention) = facts
            .attention
            .filter(|attention| attention.at > self.attention)
        {
            self.attention = attention.at;
            // 閒置時的具體通知仍可作為完成摘要；它不算待回應，下面的完成分支會消化這份內容。
            let finished_detail = self.cli == Some(CliState::Idle) && !idle_notice(attention);
            if !self.asked && (finished_detail || attention_needs_you(self.cli, attention)) {
                let pending = self.pending.get_or_insert(Pending {
                    since: at,
                    ..Pending::default()
                });
                match detail(attention) {
                    Some(text) => pending.detail = Some(text),
                    None => pending.bell |= attention.kind == "bell",
                }
            }
        }
        // 這一輪做完了：確定空下來才算（同時送出的通知併進來）；還有排隊的訊息就不推。
        if self.cli == Some(CliState::Idle) && self.working {
            if self.idle < SETTLE {
                return None;
            }
            self.working = false;
            self.idle = 0;
            let detail = self.pending.take().and_then(|pending| pending.detail);
            return (!facts.queued).then_some(Notice::Finished { detail });
        }
        let since = self.pending.as_ref()?.since;
        // CLI 空著就不是卡在你身上：閒置時的響鈴、這一輪推過之後才到的通知都不推。
        if self.cli == Some(CliState::Idle) {
            self.pending = None;
            return None;
        }
        // 狀態不明時先收下的鈴聲，後來確認仍在工作便不再算待回應；具體的權限通知仍保留。
        if matches!(self.cli, Some(CliState::Busy | CliState::Background))
            && self
                .pending
                .as_ref()
                .is_some_and(|pending| pending.bell && pending.detail.is_none())
        {
            self.pending = None;
            return None;
        }
        if at.saturating_sub(since) < GRACE_MS {
            return None;
        }
        let pending = self.pending.take()?;
        let waiting = self.cli == Some(CliState::Waiting);
        let bell = pending.bell && pending.detail.is_none() && !waiting;
        if bell
            && self
                .needed
                .is_some_and(|needed| at.saturating_sub(needed) < BELL_MS)
        {
            return None;
        }
        self.asked = waiting;
        self.needed = Some(at);
        Some(Notice::NeedsYou {
            detail: pending.detail,
            waiting,
            bell,
        })
    }
}

fn lower_contains(text: &str, needle: &str) -> bool {
    text.to_lowercase().contains(needle)
}

/// Claude Code 閒置一陣子會送「Claude is waiting for your input」：那是這一輪做完了，
/// 不是卡在你身上（與網頁的 `needsYou` 同一個判斷，見 web/src/seen.ts）。
pub fn idle_notice(attention: &Attention) -> bool {
    [attention.title.as_deref(), attention.message.as_deref()]
        .into_iter()
        .flatten()
        .any(|text| lower_contains(text, "waiting for your input"))
}

/// 通知裡有內容的那段文字。只說「在等你」的通用文字不算（與會話欄相同，見 web/src/format.ts）；
/// OSC 777 的標題多半只是 CLI 的名字，通知標題裡已經有了，也不算。
fn detail(attention: &Attention) -> Option<String> {
    [attention.message.as_deref(), attention.title.as_deref()]
        .into_iter()
        .flatten()
        .map(str::trim)
        .find(|text| {
            !text.is_empty()
                && !lower_contains(text, "waiting for your input")
                && !lower_contains(text, "needs your attention")
                && !generic_title(text)
        })
        .map(|text| short(text, DETAIL_CHARS))
}

/// 去掉控制字元，最多 `limit` 個字。
fn short(text: &str, limit: usize) -> String {
    let clean = text
        .chars()
        .filter(|character| !character.is_control())
        .collect::<String>();
    let clean = clean.trim();
    if clean.chars().count() <= limit {
        return clean.into();
    }
    let mut cut = clean.chars().take(limit - 1).collect::<String>();
    cut.push('…');
    cut
}

/// CLI 沒有給對話主題時設的通用終端標題（harness/ 的 `Cli::titles`），不當成標題。
fn generic_title(title: &str) -> bool {
    let title = title.to_lowercase();
    crate::harness::cli::CLIS
        .iter()
        .any(|cli| cli.titles().contains(&title.as_str()))
}

/// 會話標題，與網頁的 `displayTitle`（web/src/connection.ts）同一套規則：
/// 你取的名字 → 對話主題 → CLI 的終端標題（去掉狀態符號與目錄）→ 未命名。
pub fn display_title(info: &SessionInfo, name: Option<&str>, topic: Option<&str>) -> String {
    if let Some(name) = name.map(str::trim).filter(|name| !name.is_empty()) {
        return name.into();
    }
    if let Some(topic) = topic.map(str::trim).filter(|topic| !topic.is_empty()) {
        return topic.into();
    }
    let title = info
        .terminal_title
        .as_deref()
        .unwrap_or("")
        .trim_start_matches(|character: char| {
            character.is_whitespace()
                || ('\u{2000}'..='\u{2bff}').contains(&character)
                || ('\u{1f300}'..='\u{1faff}').contains(&character)
        })
        .trim();
    // 終端與其他 CLI：照終端標題，沒有時用會話建立時的「專案 · CLI」。
    if matches!(
        crate::agents::defs::Kind::of(&info.agent),
        crate::agents::defs::Kind::Shell | crate::agents::defs::Kind::Terminal
    ) {
        return if title.is_empty() {
            info.title.clone()
        } else {
            title.into()
        };
    }
    // Codex 的終端標題是「主題 | 目錄」。
    let title = match title.rfind('|') {
        Some(index)
            if title[..index].ends_with(char::is_whitespace)
                && title[index + 1..].starts_with(char::is_whitespace)
                && title[index + 1..].chars().count() >= 2 =>
        {
            title[..index].trim()
        }
        _ => title,
    };
    let project = info.title.split(" · ").next().unwrap_or_default();
    if title.is_empty() || generic_title(title) || title == project {
        return "未命名对话".into();
    }
    title.into()
}

/// 推出去那一刻的細節：內文寫出結果或在問什麼，鎖屏上不打開也知道（見 `Message::notice`）。
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Detail {
    /// 經 hook 交來、等你決定的請求：「等你回答 · 題目」「等你批准 · 运行 npm ci」。
    pub asking: Option<String>,
    /// 最後說的話的第一行（對話紀錄裡最新的一步不是工具時）。
    pub said: Option<String>,
}

impl Detail {
    /// 照會話這一刻的樣子：第一個等你決定的請求、對話紀錄裡最新的一步。一次只鎖一樣。
    fn of(runtime: &Runtime) -> Self {
        let asking = runtime
            .approvals
            .lock()
            .unwrap()
            .first()
            .map(|pending| asking(&pending.view));
        let said = runtime
            .step
            .lock()
            .unwrap()
            .step
            .as_ref()
            .filter(|step| step.tool.is_none() && !step.text.trim().is_empty())
            .map(|step| step.text.trim().to_string());
        let hint = runtime.cli_extra.lock().unwrap().detail.wait_notice;
        Self {
            asking: asking.or_else(|| hint.map(String::from)),
            said,
        }
    }
}

/// 等你決定的請求怎麼寫（與會話欄第二行相同）：提問寫題目，其他寫要批准哪一步。
fn asking(approval: &Approval) -> String {
    if let Some(question) = approval.questions.first() {
        let text = [&question.question, &question.header]
            .into_iter()
            .map(|text| text.trim())
            .find(|text| !text.is_empty())
            .unwrap_or_default();
        return format!("等你回答 · {text}");
    }
    match approval.summary.trim() {
        "" => format!("等你批准 · {}", tool_label(&approval.tool)),
        summary => format!("等你批准 · {} {summary}", tool_label(&approval.tool)),
    }
}

/// 工具的叫法：常見的幾個與網頁的 toolLabel 相同，其他照原名。
fn tool_label(name: &str) -> &str {
    match name {
        "Read" => "读取",
        "Edit" | "MultiEdit" => "编辑",
        "Write" => "写入",
        "NotebookEdit" => "编辑笔记本",
        "Bash" => "运行",
        "Grep" => "搜索",
        "Glob" => "查找文件",
        "WebFetch" => "抓取网页",
        "WebSearch" => "搜索网页",
        "Agent" | "Task" => "子代理",
        "Skill" => "技能",
        "ExitPlanMode" => "计划",
        _ if name.starts_with("mcp__") => "MCP",
        _ => name,
    }
}

/// 一則通知是哪一種：通知渠道照它決定送不送（測試通知不送），通用 JSON 的 `event` 也寫它。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    NeedsYou,
    Finished,
    /// 額度用到 80%、95% 與重置（quota.rs）。
    Quota,
    MemoryGuard,
    /// 共享資料夾的寫回停下、推送被拒絕，或排著的推送有了結果（pool/notices.rs）。
    SharedFolder,
    /// 設定裡按的「发送测试通知」。
    Test,
}

impl Event {
    pub fn key(self) -> &'static str {
        match self {
            Self::NeedsYou => "needs_you",
            Self::Finished => "finished",
            Self::Quota => "quota",
            Self::MemoryGuard => "memory_guard",
            Self::SharedFolder => "shared_folder",
            Self::Test => "test",
        }
    }

    fn from_key(key: &str) -> Option<Self> {
        [
            Self::NeedsYou,
            Self::Finished,
            Self::Quota,
            Self::MemoryGuard,
            Self::SharedFolder,
            Self::Test,
        ]
        .into_iter()
        .find(|event| event.key() == key)
    }

    /// 通知渠道收不收：等你確認、提問、一輪完成與額度提醒，跟系統推送同一個判斷（僅設定外部通知渠道的裝置也能收到額度快用完與重置提醒）；設定裡「测试推送」的系統推送測試不送。
    pub fn for_channels(self) -> bool {
        matches!(
            self,
            Self::NeedsYou | Self::Finished | Self::Quota | Self::MemoryGuard | Self::SharedFolder
        )
    }
}

/// 通知是哪個會話的：會話 ID、名稱（「修复登录」，與會話欄相同）與 CLI 的名稱。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionRef {
    pub id: String,
    pub name: String,
    pub cli: String,
}

/// 通知說的共享資料夾：來源那台的共享，或取得它的那台的副本。點了直接打開它的詳情。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FolderRef {
    /// 副本（`false` 是共享）。
    pub replica: bool,
    pub id: String,
    /// 它所在的那台（backendId）。會話 ID 各台不會撞；共享要知道在哪一台才打得開，轉給其他伺服器時照原樣帶著。
    pub backend: String,
}

impl FolderRef {
    pub(crate) fn kind(&self) -> &'static str {
        if self.replica {
            "replica"
        } else {
            "share"
        }
    }

    /// 頁面的網址（`/#/pool/<share|replica>/<ID>?server=<backendId>`，見 app/lib/logic/page_route.dart）。
    fn url(&self) -> String {
        format!(
            "/#/pool/{}/{}?server={}",
            self.kind(),
            self.id,
            self.backend
        )
    }

    fn parse(url: &str) -> Option<Self> {
        let (kind, rest) = url.strip_prefix("/#/pool/")?.split_once('/')?;
        let (id, backend) = rest.split_once("?server=")?;
        let valid = |text: &str| {
            !text.is_empty()
                && text
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
        };
        (matches!(kind, "share" | "replica") && valid(id) && valid(backend)).then(|| Self {
            replica: kind == "replica",
            id: id.into(),
            backend: backend.into(),
        })
    }
}

/// 從連上的其他伺服器轉來的通知是哪一台的（見 servers.rs）：本機給它的 ID 與名稱，加上那台的 backendId（連上時問
/// /info 記下的，更早加的那幾台可能沒有；App 的網址照它認出直接連接的那一台）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServerRef {
    pub id: String,
    pub name: String,
    pub backend: Option<String>,
}

/// 一則要推出去的通知（解密後交給 sw.js 顯示）。
pub struct Message {
    pub(crate) title: String,
    pub(crate) body: String,
    /// 同一個會話用同一個 tag：新的通知取代舊的。
    tag: String,
    url: String,
    /// App 圖示上的數字（卡在你身上的會話數）；沒有時不動圖示。
    badge: Option<usize>,
    pub(crate) at: u64,
    urgency: Urgency,
    ttl: u32,
    /// 從連上的其他伺服器轉來的（見 servers.rs）：連著這裡的其他伺服器收到不再轉，兩台互連時不會轉來轉去。
    relayed: bool,
    pub(crate) event: Event,
    pub(crate) session: Option<SessionRef>,
    pub(crate) folder: Option<FolderRef>,
    /// 轉來的通知是哪一台的；本機的是 None。
    pub(crate) server: Option<ServerRef>,
}

impl Message {
    pub fn notice(
        session: SessionRef,
        notice: &Notice,
        detail: &Detail,
        badge: usize,
        at: u64,
    ) -> Self {
        // 寫得出在問什麼、說了什麼就寫它；寫不出來照舊（「在等你回应」「这一轮完成了」）。
        let body = match (notice, detail) {
            (
                Notice::NeedsYou { .. },
                Detail {
                    asking: Some(asking),
                    ..
                },
            ) => asking.clone(),
            (
                Notice::Finished { .. },
                Detail {
                    said: Some(said), ..
                },
            ) => format!("完成了 · {said}"),
            _ => notice.body(),
        };
        let id = session.id.clone();
        Self {
            title: short(&with_agent(session.name.clone(), &session.cli), TITLE_CHARS),
            body: short(&body, DETAIL_CHARS),
            tag: id.clone(),
            // 這一輪做完了：點通知直接打開那一輪的交付卡（見 web resultLink.ts）。
            url: match notice {
                Notice::Finished { .. } => format!("/#/s/{id}?result"),
                Notice::NeedsYou { .. } => format!("/#/s/{id}"),
            },
            badge: Some(badge),
            at,
            urgency: notice.urgency(),
            ttl: TTL,
            relayed: false,
            event: match notice {
                Notice::Finished { .. } => Event::Finished,
                Notice::NeedsYou { .. } => Event::NeedsYou,
            },
            session: Some(SessionRef {
                name: short(&session.name, TITLE_CHARS),
                ..session
            }),
            folder: None,
            server: None,
        }
    }

    /// 連上的其他伺服器推來的提醒（見 servers.rs 的 relay_notice）：標題前面寫是哪一台，tag 加上那台的 ID；網址照
    /// 那台的（`/#/s/<會話>`，會話 ID 各台不會撞）。一輪做完的（網址帶 ?result）跟本機的一樣不急，其餘的（等你
    /// 回應）急。是哪一種、哪個會話照那台寫的；更早的版本沒寫時照網址看。
    pub fn relayed(server: ServerRef, notice: &Value, badge: usize, at: u64) -> Self {
        let text = |key: &str| notice[key].as_str().unwrap_or_default();
        let url = notice["url"].as_str().unwrap_or("/").to_string();
        let session_id = url
            .strip_prefix("/#/s/")
            .map(|rest| rest.split(['?', '/']).next().unwrap_or_default())
            .filter(|id| !id.is_empty());
        let event = Event::from_key(text("event")).unwrap_or(match session_id {
            Some(_) if url.ends_with("?result") => Event::Finished,
            Some(_) => Event::NeedsYou,
            None => Event::Test,
        });
        let session = match &notice["session"] {
            Value::Object(session) => session["id"].as_str().map(|id| SessionRef {
                id: id.into(),
                name: short(session["name"].as_str().unwrap_or_default(), TITLE_CHARS),
                cli: session["cli"].as_str().unwrap_or_default().into(),
            }),
            _ => session_id.map(|id| SessionRef {
                id: id.into(),
                name: short(text("title"), TITLE_CHARS),
                cli: String::new(),
            }),
        };
        let urgency = if url.ends_with("?result") {
            Urgency::Normal
        } else {
            Urgency::High
        };
        let title = match text("title") {
            "" => "Tap-Code",
            title => title,
        };
        Self {
            title: short(&format!("{} · {title}", server.name), TITLE_CHARS),
            body: short(text("body"), DETAIL_CHARS),
            tag: format!("{}:{}", server.id, text("tag")),
            url,
            badge: Some(badge),
            at,
            urgency,
            ttl: TTL,
            relayed: true,
            event,
            session,
            folder: FolderRef::parse(text("url")),
            server: Some(server),
        }
    }

    /// 額度提醒（見 quota.rs）：同一個時間窗用同一個 tag，95% 的取代 80% 的，重置的再取代它們。
    pub fn quota(title: String, body: String, tag: String, at: u64) -> Self {
        Self {
            title: short(&title, TITLE_CHARS),
            body,
            tag,
            url: "/".into(),
            badge: None,
            at,
            urgency: Urgency::Normal,
            ttl: TTL,
            relayed: false,
            event: Event::Quota,
            session: None,
            folder: None,
            server: None,
        }
    }

    pub(crate) fn memory_guard(incident: &crate::memory_guard::incidents::Incident) -> Self {
        let session = incident.session_id.as_ref().map(|id| SessionRef {
            id: id.clone(),
            name: short(
                incident.session_title.as_deref().unwrap_or("会话"),
                TITLE_CHARS,
            ),
            cli: String::new(),
        });
        Self {
            title: "内存保护".into(),
            body: incident.message(),
            tag: format!("memory-guard-{}", incident.incident_id),
            url: session
                .as_ref()
                .map_or_else(|| "/".into(), |session| format!("/#/s/{}", session.id)),
            badge: None,
            at: incident.updated_at,
            urgency: Urgency::High,
            ttl: TTL,
            relayed: false,
            event: Event::MemoryGuard,
            session,
            folder: None,
            server: None,
        }
    }

    /// 共享資料夾（見 pool/notices.rs）：同一個共享、同一個副本用同一個 tag，新的取代舊的。
    pub(crate) fn folder(
        folder: FolderRef,
        title: &str,
        body: &str,
        urgent: bool,
        at: u64,
    ) -> Self {
        Self {
            title: short(title, TITLE_CHARS),
            body: short(body, DETAIL_CHARS),
            tag: format!("pool-{}-{}", folder.kind(), folder.id),
            url: folder.url(),
            badge: None,
            at,
            urgency: if urgent {
                Urgency::High
            } else {
                Urgency::Normal
            },
            ttl: TTL,
            relayed: false,
            event: Event::SharedFolder,
            session: None,
            folder: Some(folder),
            server: None,
        }
    }

    pub(crate) fn watchdog(team: &str, at: u64, paused: bool) -> Self {
        Self {
            title: "团队需要关注".into(),
            body: if paused {
                "团队中有任务已暂停，请查看待处理事项。"
            } else {
                "统筹未能接收团队通知，请查看团队状态。"
            }
            .into(),
            tag: format!("team-watchdog-{team}"),
            url: "/".into(),
            badge: None,
            at,
            urgency: Urgency::Normal,
            ttl: TTL,
            relayed: false,
            event: Event::NeedsYou,
            session: None,
            folder: None,
            server: None,
        }
    }

    fn test(at: u64) -> Self {
        Self {
            title: "Tap-Code".into(),
            body: "测试通知：这台设备收得到推送".into(),
            tag: "tap-code-test".into(),
            url: "/".into(),
            badge: None,
            at,
            urgency: Urgency::High,
            ttl: 60,
            relayed: false,
            event: Event::Test,
            session: None,
            folder: None,
            server: None,
        }
    }

    /// 通知渠道的「发送测试通知」（見 channels.rs）。
    pub fn channel_test(at: u64) -> Self {
        Self {
            body: "测试通知：此渠道已可接收 Tap-Code 的通知".into(),
            ..Self::test(at)
        }
    }

    /// 點通知要打開的 App 網址（Tap-Code 客户端登記的 `tapcode://`，見 app/lib/logic/app_link.dart）：
    /// `tapcode://session/<會話>?server=<backendId>`。`server` 是發出通知的這一台（`backend`，渠道設在這台）；從連上的
    /// 其他伺服器轉來的另帶 `origin`（會話所在那台的 backendId，記著的話），App 沒有記住這一台、直接連接了那台時照它
    /// 打開。App 照網址找出記住的那台伺服器，必要時切換過去，再打開會話。共享資料夾的是
    /// `tapcode://pool/<share|replica>/<ID>?…`，`origin` 照它自己記著的那台。兩者都沒有的（額度提醒、測試通知）沒有網址。
    pub fn app_link(&self, backend: &str) -> Option<String> {
        let (host, path) = match (&self.session, &self.folder) {
            (Some(session), _) => ("session", vec![session.id.as_str()]),
            (None, Some(folder)) => ("pool", vec![folder.kind(), folder.id.as_str()]),
            (None, None) => return None,
        };
        let mut url = reqwest::Url::parse(&format!("tapcode://{host}/")).ok()?;
        url.path_segments_mut().ok()?.pop_if_empty().extend(path);
        {
            let mut query = url.query_pairs_mut();
            query.append_pair("server", backend);
            let origin = match &self.folder {
                Some(folder) => Some(folder.backend.as_str()),
                None => self
                    .server
                    .as_ref()
                    .and_then(|server| server.backend.as_deref()),
            };
            if let Some(origin) = origin.filter(|origin| *origin != backend) {
                query.append_pair("origin", origin);
            }
        }
        Some(url.to_string())
    }

    fn payload(&self) -> Vec<u8> {
        let mut value = json!({
            "title": self.title,
            "body": self.body,
            "tag": self.tag,
            "url": self.url,
            "at": self.at,
            "event": self.event.key(),
        });
        if let Some(badge) = self.badge {
            value["badge"] = Value::from(badge);
        }
        if self.relayed {
            value["relayed"] = Value::Bool(true);
        }
        // 連著這裡的其他伺服器照它轉給自己的通知渠道（通用 JSON 寫會話的 ID 與名稱）。
        if let Some(session) = &self.session {
            value["session"] = json!({"id": session.id, "name": session.name, "cli": session.cli});
        }
        value.to_string().into_bytes()
    }
}

/// 一個頁面（一條工作區事件連線）回報的狀態。
struct Page {
    visible: bool,
    /// 最後一次收到這個頁面任何東西（包括回應 ping）的時間。
    heard: u64,
    /// 最後一次回報在不在眼前的時間。
    reported: u64,
}

impl Page {
    fn visible(&self, at: u64) -> bool {
        self.visible
            && at.saturating_sub(self.heard) <= HEARD_MS
            && at.saturating_sub(self.reported) <= REPORTED_MS
    }
}

/// 一條工作區事件連線在推送這邊的登記；連線結束（包括出錯）時自動移除。
pub struct PageHandle {
    push: Arc<Push>,
    id: u64,
}

impl PageHandle {
    /// 頁面回報自己在不在眼前（變化時、連上時，在眼前時每 15 秒一次）。
    pub fn report(&self, visible: bool, at: u64) {
        if let Some(page) = self.push.pages.lock().unwrap().get_mut(&self.id) {
            page.visible = visible;
            page.reported = at;
            page.heard = at;
        }
    }

    /// 收到這個頁面的任何訊框（包括瀏覽器自動回的 pong）。
    pub fn heard(&self, at: u64) {
        if let Some(page) = self.push.pages.lock().unwrap().get_mut(&self.id) {
            page.heard = at;
        }
    }
}

impl Drop for PageHandle {
    fn drop(&mut self) {
        self.push.pages.lock().unwrap().remove(&self.id);
    }
}

pub struct Push {
    vapid: Vapid,
    /// 設定的聯絡方式（`--push-subject`）；沒有時用訂閱時的網頁來源。
    subject: Option<String>,
    client: reqwest::Client,
    store: Arc<Store>,
    pages: Mutex<HashMap<u64, Page>>,
    next_page: AtomicU64,
    trackers: Mutex<HashMap<String, Tracker>>,
    /// 連著通知串流的本機 App（見 `stream`）：要推的每一則（JSON）也送一份給它們。
    local: broadcast::Sender<Arc<str>>,
    /// 通知渠道（Bark、Webhook）的送法，見 channels.rs。
    pub channels: crate::channels::Channels,
}

impl Push {
    /// 讀出（第一次就產生並保存）VAPID 金鑰。私鑰存在 SQLite 的設定表（資料庫檔是 0600）。
    pub fn open(store: Arc<Store>, subject: Option<String>) -> Result<Self> {
        let saved = store.setting(VAPID_SETTING)?;
        let restored = saved
            .as_deref()
            .map(|secret| webpush::decode(secret).and_then(|bytes| Vapid::from_secret(&bytes)));
        let vapid = match restored {
            Some(Ok(vapid)) => vapid,
            // 第一次啟動，或存的私鑰壞了：產生新的。舊的訂閱推不進去，頁面下次打開會發現公鑰變了、重新訂閱。
            restored => {
                if restored.is_some() {
                    crate::log_warn!(
                        "推送密钥无法读取，已重新生成；各设备下次打开页面时会重新订阅"
                    );
                }
                let vapid = Vapid::generate();
                store.set_setting(VAPID_SETTING, Some(&webpush::encode(&vapid.secret())))?;
                vapid
            }
        };
        let subject = subject
            .map(|subject| subject.trim().to_string())
            .filter(|subject| !subject.is_empty());
        let subject = match subject {
            Some(subject) if !valid_subject(&subject) => {
                crate::log_warn!(
                    "推送联系方式无效（需要 mailto: 加真实邮箱，或公开的 https 网址），改用网页地址"
                );
                None
            }
            subject => subject,
        };
        let client = crate::net_proxy::apply_env_proxy(
            reqwest::Client::builder()
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(20))
                .user_agent(concat!("Tap-Code/", env!("CARGO_PKG_VERSION"))),
        )
        .build()
        .context("推送客户端初始化失败")?;
        let channels = crate::channels::Channels::open(&store)?;
        if let Some(origin) = subject.as_deref().and_then(public_origin) {
            channels.seed_origin(&origin);
        }
        Ok(Self {
            vapid,
            subject,
            client,
            store,
            pages: Mutex::new(HashMap::new()),
            next_page: AtomicU64::new(1),
            trackers: Mutex::new(HashMap::new()),
            local: broadcast::channel(32).0,
            channels,
        })
    }

    /// 一則要推的通知交給每一種送法：連著通知串流的本機 App、訂閱推送的裝置與通知渠道（「需要你」、「一轮完成」與
    /// 額度提醒，見 `Event::for_channels`）。要不要推（頁面在不在眼前）由呼叫的地方判斷；送出另開工作，不卡住佇列。
    pub fn dispatch(self: &Arc<Self>, message: Message) {
        self.announce(&message);
        let subscriptions = self.store.push_subscriptions().unwrap_or_default();
        let channels = if message.event.for_channels() {
            crate::channels::enabled(&self.store)
        } else {
            Vec::new()
        };
        if subscriptions.is_empty() && channels.is_empty() {
            return;
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let push = Arc::clone(self);
        handle.spawn(async move {
            futures_util::future::join(
                push.deliver(&subscriptions, &message),
                push.channels.deliver(&push.store, &channels, &message),
            )
            .await;
        });
    }

    /// 有沒有本機的 App 連著通知串流。
    pub fn listening(&self) -> bool {
        self.local.receiver_count() > 0
    }

    #[cfg(test)]
    pub(crate) fn subscribe(&self) -> broadcast::Receiver<Arc<str>> {
        self.local.subscribe()
    }

    /// 交給連著通知串流的本機 App（沒有就不做）。
    pub fn announce(&self, message: &Message) {
        if self.listening() {
            let _ = self
                .local
                .send(String::from_utf8_lossy(&message.payload()).into());
        }
    }

    pub fn public_key(&self) -> &str {
        self.vapid.public_key()
    }

    /// 登記一條通過驗證的工作區事件連線；頁面回報在眼前之前不算在眼前。
    pub fn page(self: &Arc<Self>, at: u64) -> PageHandle {
        let id = self.next_page.fetch_add(1, Ordering::Relaxed);
        self.pages.lock().unwrap().insert(
            id,
            Page {
                visible: false,
                heard: at,
                reported: at,
            },
        );
        PageHandle {
            push: Arc::clone(self),
            id,
        }
    }

    /// 現在要不要安靜：任何一台裝置的頁面在眼前就不推。正在看那個會話的頁面直接看得到，
    /// 看別的會話或清單的頁面也會跳出頁內提醒。
    pub fn quiet(&self, at: u64) -> bool {
        self.pages
            .lock()
            .unwrap()
            .values()
            .any(|page| page.visible(at))
    }

    /// 不在了的會話不再追蹤。
    pub fn forget(&self, live: &[Arc<Runtime>]) {
        let ids = live
            .iter()
            .map(|runtime| runtime.info.lock().unwrap().id.clone())
            .collect::<HashSet<_>>();
        self.trackers
            .lock()
            .unwrap()
            .retain(|id, _| ids.contains(id));
    }

    fn subject(&self, subscription: &PushSubscription) -> String {
        self.subject
            .clone()
            .or_else(|| subscription.origin.clone())
            .unwrap_or_else(|| FALLBACK_SUBJECT.into())
    }

    async fn send(&self, subscription: &PushSubscription, message: &Message) -> Result<Outcome> {
        webpush::send(
            &self.client,
            &self.vapid,
            &self.subject(subscription),
            Target {
                endpoint: &subscription.endpoint,
                p256dh: &subscription.p256dh,
                auth: &subscription.auth,
            },
            &message.payload(),
            (message.ttl, message.urgency),
        )
        .await
    }

    /// 同時推給每一台裝置。
    pub async fn deliver(&self, subscriptions: &[PushSubscription], message: &Message) {
        let outcomes = futures_util::future::join_all(
            subscriptions
                .iter()
                .map(|subscription| self.send(subscription, message)),
        )
        .await;
        for (subscription, outcome) in subscriptions.iter().zip(&outcomes) {
            self.settle(subscription, outcome);
        }
    }

    /// 推送服務說訂閱不在了就刪掉；其他失敗只記推送服務的網域與原因，不記收件地址與內容。
    fn settle(&self, subscription: &PushSubscription, outcome: &Result<Outcome>) {
        let host = || {
            reqwest::Url::parse(&subscription.endpoint)
                .ok()
                .and_then(|url| url.host_str().map(String::from))
                .unwrap_or_default()
        };
        match outcome {
            Ok(Outcome::Delivered) => {}
            Ok(Outcome::Gone) => {
                let _ = self.store.delete_push_subscription(&subscription.endpoint);
            }
            Ok(Outcome::Rejected { status, reason }) => {
                crate::log_warn!("推送服务 {} 拒绝了通知：{status} {reason}", host())
            }
            Err(error) => crate::log_warn!("推送到 {} 失败：{error:#}", host()),
        }
    }
}

/// 每秒（在佇列送出下一則之前）看一次這個會話要不要推送；要推就另開工作送出。
pub fn observe(state: &AppState, runtime: &Runtime, cli: CliState, at: u64) {
    let (id, running) = {
        let info = runtime.info.lock().unwrap();
        (info.id.clone(), info.status == "running")
    };
    let attention = runtime.activity.lock().unwrap().attention.clone();
    let queued = runtime.queue.lock().unwrap().waiting();
    let facts = Facts {
        running,
        cli,
        attention: attention.as_ref(),
        queued,
    };
    let notice = state
        .push
        .trackers
        .lock()
        .unwrap()
        .entry(id.clone())
        .or_default()
        .observe(&facts, at);
    let Some(notice) = notice else {
        return;
    };
    if state.push.quiet(at) || quietly_done(runtime, &notice) {
        return;
    }
    let message = Message::notice(
        session_ref(state, runtime),
        &notice,
        &Detail::of(runtime),
        badge(state),
        at,
    );
    state.push.dispatch(message);
}

/// 定時任務跑完了、只回「无需处理」：會自動歸檔，不必推「完成了」吵你。
fn quietly_done(runtime: &Runtime, notice: &Notice) -> bool {
    if !matches!(notice, Notice::Finished { .. })
        || runtime.info.lock().unwrap().automation.is_none()
    {
        return false;
    }
    runtime
        .step
        .lock()
        .unwrap()
        .step
        .as_ref()
        .is_some_and(|step| {
            step.tool.is_none() && crate::automations::nothing_to_report(&step.text)
        })
}

/// 通知是哪個會話的：名稱照會話欄的標題，CLI 的名稱接在通知標題後面（「對話標題 · CLI」，與頁內提醒相同）。
fn session_ref(state: &AppState, runtime: &Runtime) -> SessionRef {
    let info = runtime.info.lock().unwrap().clone();
    let name = runtime.name.lock().unwrap().clone();
    let topic = runtime.topic.lock().unwrap().clone();
    SessionRef {
        name: display_title(&info, name.as_deref(), topic.as_deref()),
        cli: crate::agents::defs::name_of(&info.agent, &state.sessions.added_agents()),
        id: info.id,
    }
}

/// 標題後面接上 CLI 的名稱；終端會話的標題本來就寫著（「项目 · 终端」），不再接一次。
pub(crate) fn with_agent(title: String, agent: &str) -> String {
    if title.ends_with(agent) {
        title
    } else {
        format!("{title} · {agent}")
    }
}

/// 卡在你身上的會話數（App 圖示上的數字）：在等你回應，或有還沒看的提醒（閒置通知不算）；連上的
/// 其他伺服器卡在你身上的也算進去（見 servers.rs）。
/// 一次只鎖一樣：PTY 讀取執行緒會在鎖著 activity 時去鎖 info。
pub(crate) fn badge(state: &AppState) -> usize {
    state.servers.waiting_total()
        + state
            .sessions
            .live_runtimes()
            .iter()
            .filter(|runtime| {
                // 附屬終端（「终端」分頁開的 shell）不在任何清單裡，也不算。
                let running = {
                    let info = runtime.info.lock().unwrap();
                    info.status == "running" && info.parent.is_none()
                };
                let cli = runtime
                    .cli
                    .lock()
                    .unwrap()
                    .as_ref()
                    .map(|(state, _)| *state);
                let waiting = cli == Some(CliState::Waiting);
                let noticed = runtime
                    .activity
                    .lock()
                    .unwrap()
                    .attention
                    .as_ref()
                    .is_some_and(|attention| attention_needs_you(cli, attention));
                running && (waiting || noticed)
            })
            .count()
}

/// 明確的 CLI 狀態優先於終端提醒；沒有文字的響鈴只作為狀態不明時的備援。
fn attention_needs_you(cli: Option<CliState>, attention: &Attention) -> bool {
    !idle_notice(attention)
        && cli != Some(CliState::Idle)
        && !(attention.kind == "bell" && matches!(cli, Some(CliState::Busy | CliState::Background)))
}

/// 公開的網域名稱：不是 IP、localhost，也不是 .local、.invalid 這類保留或內部用的網域。
fn public_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    if host.starts_with('[') || host.parse::<std::net::IpAddr>().is_ok() || !host.contains('.') {
        return false;
    }
    const RESERVED: [&str; 9] = [
        "localhost",
        "local",
        "localdomain",
        "invalid",
        "test",
        "example",
        "internal",
        "lan",
        "home.arpa",
    ];
    !RESERVED
        .iter()
        .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
}

/// 公開的 HTTPS 來源（`https://<網域>`，不含路徑；排除 IP、localhost 與 `.local` 等內部網域）。
/// VAPID 聯絡方式（`sub`）與 Bark 推送的 Tap-Code 圖示網址共用同一份檢查。
pub(crate) fn public_origin(origin: &str) -> Option<String> {
    let url = reqwest::Url::parse(origin).ok()?;
    (url.scheme() == "https" && url.host_str().is_some_and(public_host))
        .then(|| url.origin().ascii_serialization())
}

/// 網頁來源能不能當 VAPID 的聯絡方式（`sub`）：Apple 只收 https 或 mailto，
/// 而且網域要真的存在（localhost、.local 之類會回 403 BadJwtToken）。
fn contact(origin: &str) -> Option<String> {
    public_origin(origin)
}

/// 設定的聯絡方式：`mailto:` 加真實的信箱，或公開的 https 網址。
/// Apple 連 `mailto: <信箱>` 這種帶空白、角括號的寫法都不收。
fn valid_subject(subject: &str) -> bool {
    if let Some(address) = subject.strip_prefix("mailto:") {
        return address.split_once('@').is_some_and(|(user, domain)| {
            !user.is_empty()
                && !user.contains(|character: char| {
                    character.is_whitespace() || "<>@".contains(character)
                })
                && domain
                    .chars()
                    .all(|character| character.is_ascii_alphanumeric() || "-.".contains(character))
                && public_host(domain)
        });
    }
    reqwest::Url::parse(subject)
        .is_ok_and(|url| url.scheme() == "https" && url.host_str().is_some_and(public_host))
}

#[derive(Deserialize)]
pub struct SubscribeRequest {
    endpoint: String,
    keys: SubscribeKeys,
}

#[derive(Deserialize)]
pub struct SubscribeKeys {
    p256dh: String,
    auth: String,
}

/// 收下瀏覽器的訂閱之前先檢查：收件地址必須是推送服務的公開 HTTPS 網址
/// （也免得後端被拿去打內網），金鑰的格式要對。
fn validate(request: SubscribeRequest, origin: Option<String>) -> Result<PushSubscription> {
    let endpoint = request.endpoint.trim();
    if endpoint.len() > 2048 {
        bail!("推送地址太长");
    }
    let url = reqwest::Url::parse(endpoint).context("推送地址无效")?;
    let public = url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.host_str().is_some_and(public_host);
    if !public {
        bail!("推送地址必须是推送服务的 HTTPS 地址");
    }
    let p256dh = webpush::decode(&request.keys.p256dh)
        .ok()
        .filter(|key| webpush::valid_public_key(key))
        .context("推送订阅的公钥无效")?;
    let auth = webpush::decode(&request.keys.auth)
        .ok()
        .filter(|auth| auth.len() == 16)
        .context("推送订阅的密钥无效")?;
    Ok(PushSubscription {
        endpoint: endpoint.into(),
        p256dh: webpush::encode(&p256dh),
        auth: webpush::encode(&auth),
        origin,
    })
}

/// 本機 App 的通知串流（Server-Sent Events，一則一個 JSON，跟推送的內容一樣）：macOS 的 Tap-Code.app
/// 連著它，用系統通知顯示（App 裡的頁面收不到推送）。每 20 秒一行註解，App 照它發現連線斷了。
/// 後端要關閉時結束這條串流：優雅關閉會等每個回應送完，App 一直連著的話，SIGTERM 之後要半分鐘才結束
/// （重啟、更新都被拖慢）；App 會自己重連。
pub async fn stream(
    State(state): State<Arc<AppState>>,
) -> Sse<impl Stream<Item = Result<SseEvent, Infallible>>> {
    let receiver = state.push.local.subscribe();
    let shutdown = state.shutdown.subscribe();
    let events = futures_util::stream::unfold(
        (receiver, shutdown),
        |(mut receiver, mut shutdown)| async move {
            loop {
                let message = tokio::select! {
                    message = receiver.recv() => message,
                    _ = shutdown.wait_for(|stopped| *stopped) => return None,
                };
                match message {
                    Ok(text) => {
                        let event = Ok(SseEvent::default().data(text.as_ref()));
                        return Some((event, (receiver, shutdown)));
                    }
                    // 送得太快、這個連線來不及收：跳過舊的，從新的接著收。
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => return None,
                }
            }
        },
    );
    Sse::new(events).keep_alive(KeepAlive::new().interval(Duration::from_secs(20)))
}

/// 給瀏覽器訂閱用的公鑰（`applicationServerKey`）。
pub async fn key(State(state): State<Arc<AppState>>) -> Json<Value> {
    Json(json!({ "publicKey": state.push.public_key() }))
}

/// 保存這台裝置的訂閱（每次打開頁面都會再交一次，重複沒關係）。
pub async fn subscribe(
    State(state): State<Arc<AppState>>,
    Extension(TokenId(token)): Extension<TokenId>,
    headers: HeaderMap,
    Json(request): Json<SubscribeRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let origin = headers
        .get(header::ORIGIN)
        .and_then(|value| value.to_str().ok())
        .and_then(contact);
    let subscription = validate(request, origin).map_err(ApiError::bad)?;
    tokio::task::spawn_blocking(move || state.store.save_push_subscription(&subscription, &token))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?;
    Ok((StatusCode::CREATED, Json(json!({"ok":true}))))
}

#[derive(Deserialize)]
pub struct EndpointRequest {
    endpoint: String,
}

/// 關掉提醒：刪掉這台裝置的訂閱（收件地址放在內容裡，不放網址）。
pub async fn unsubscribe(
    State(state): State<Arc<AppState>>,
    Json(request): Json<EndpointRequest>,
) -> Result<Json<Value>, ApiError> {
    let removed = tokio::task::spawn_blocking(move || {
        state.store.delete_push_subscription(&request.endpoint)
    })
    .await
    .map_err(ApiError::bad)?
    .map_err(ApiError::bad)?;
    Ok(Json(json!({"ok":true,"removed":removed})))
}

/// 推一則測試通知到這台裝置，並把推送服務的回應交給設定頁（例如 Apple 不收聯絡方式時的原因）。
#[derive(Deserialize)]
pub struct TestRequest {
    /// 這台裝置的訂閱（瀏覽器）
    #[serde(default)]
    endpoint: Option<String>,
    /// 改送到通知串流（macOS 的 Tap-Code.app）
    #[serde(default)]
    local: bool,
}

pub async fn test(
    State(state): State<Arc<AppState>>,
    Json(request): Json<TestRequest>,
) -> Result<Json<Value>, ApiError> {
    if request.local {
        if !state.push.listening() {
            return Ok(Json(
                json!({"ok":false,"reason":"Tap-Code 应用尚未连接通知，请稍后再试"}),
            ));
        }
        state.push.announce(&Message::test(now()));
        return Ok(Json(json!({"ok":true})));
    }
    let endpoint = request.endpoint.unwrap_or_default();
    let store = Arc::clone(&state.store);
    let subscription = tokio::task::spawn_blocking(move || store.push_subscription(&endpoint))
        .await
        .map_err(ApiError::bad)?
        .map_err(ApiError::bad)?
        .ok_or_else(|| ApiError(StatusCode::NOT_FOUND, "这台设备还没有订阅推送".into()))?;
    let outcome = state.push.send(&subscription, &Message::test(now())).await;
    state.push.settle(&subscription, &outcome);
    Ok(Json(match outcome {
        Ok(Outcome::Delivered) => json!({"ok":true}),
        Ok(Outcome::Gone) => {
            json!({"ok":false,"status":410,"reason":"订阅已失效，请关掉提醒再打开"})
        }
        Ok(Outcome::Rejected { status, reason }) => {
            json!({"ok":false,"status":status,"reason":reason})
        }
        // 連不上推送服務（網路、DNS）：只給最底層的原因，完整的錯誤在後端日誌。
        Err(error) => {
            json!({"ok":false,"reason":format!("连不上推送服务：{}", error.root_cause())})
        }
    }))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    fn attention(
        at: u64,
        kind: &'static str,
        title: Option<&str>,
        message: Option<&str>,
    ) -> Attention {
        Attention {
            at,
            kind,
            title: title.map(String::from),
            message: message.map(String::from),
        }
    }

    fn session(id: &str, name: &str, cli: &str) -> SessionRef {
        SessionRef {
            id: id.into(),
            name: name.into(),
            cli: cli.into(),
        }
    }

    /// 依序餵進每秒的事實，收集推出的通知。
    struct Run {
        tracker: Tracker,
        at: u64,
        sent: Vec<(u64, Notice)>,
    }

    impl Run {
        fn new() -> Self {
            Self {
                tracker: Tracker::default(),
                at: 1_000_000,
                sent: Vec::new(),
            }
        }

        fn tick(&mut self, cli: CliState, attention: Option<&Attention>, queued: bool) {
            self.at += 1000;
            let facts = Facts {
                running: true,
                cli,
                attention,
                queued,
            };
            if let Some(notice) = self.tracker.observe(&facts, self.at) {
                self.sent.push((self.at, notice));
            }
        }

        fn ticks(&mut self, count: usize, cli: CliState, attention: Option<&Attention>) {
            for _ in 0..count {
                self.tick(cli, attention, false);
            }
        }

        fn notices(&self) -> Vec<Notice> {
            self.sent.iter().map(|(_, notice)| notice.clone()).collect()
        }
    }

    #[test]
    fn notices_say_what_it_asks_and_what_it_said() {
        // 鎖屏上不打開也知道：提問寫題目、權限寫要批准哪一步、做完了寫最後說的話的第一行。
        let needs = Notice::NeedsYou {
            detail: None,
            waiting: true,
            bell: false,
        };
        let finished = Notice::Finished { detail: None };
        let body = |notice: &Notice, detail: &Detail| {
            Message::notice(
                session("s", "修复登录", "Claude Code"),
                notice,
                detail,
                0,
                1,
            )
            .body
        };
        assert_eq!(body(&needs, &Detail::default()), "在等你回应");
        assert_eq!(body(&finished, &Detail::default()), "这一轮完成了");
        let said = Detail {
            said: Some("修好了：首页闪烁是动画重复触发".into()),
            ..Detail::default()
        };
        assert_eq!(
            body(&finished, &said),
            "完成了 · 修好了：首页闪烁是动画重复触发"
        );
        // 在等你的時候不寫上一輪說的話。
        assert_eq!(body(&needs, &said), "在等你回应");
        let bash = crate::approvals::describe(
            "a",
            &json!({ "tool_name": "Bash", "tool_input": { "command": "npm ci" } }),
            1,
        );
        assert_eq!(asking(&bash), "等你批准 · 运行 npm ci");
        let question = crate::approvals::describe(
            "b",
            &json!({ "tool_name": "AskUserQuestion", "tool_input": { "questions": [{
                "question": "想先做哪个新功能？", "header": "新功能", "multiSelect": true,
                "options": [{ "label": "定时任务" }, { "label": "交叉审查" }]
            }] } }),
            1,
        );
        let asked = Detail {
            asking: Some(asking(&question)),
            ..said
        };
        assert_eq!(body(&needs, &asked), "等你回答 · 想先做哪个新功能？");
        // 很長的截短。
        let long = Detail {
            said: Some("很".repeat(300)),
            ..Detail::default()
        };
        assert_eq!(body(&finished, &long).chars().count(), DETAIL_CHARS);
    }

    #[test]
    fn waiting_for_subagents_is_not_finished_yet() {
        let mut run = Run::new();
        run.ticks(3, CliState::Busy, None);
        // 這一輪停下來等子代理：還沒做完，等多久都不推。
        run.ticks(30, CliState::Background, None);
        assert!(run.notices().is_empty());
        // 子代理回報、CLI 接著做完，真正空下來：推一則「完成了」。
        run.ticks(2, CliState::Busy, None);
        run.ticks(5, CliState::Idle, None);
        assert_eq!(run.notices(), [Notice::Finished { detail: None }]);
    }

    #[test]
    fn a_permission_prompt_pushes_once_then_the_finished_turn_once() {
        let mut run = Run::new();
        run.ticks(3, CliState::Busy, None);
        // Claude Code 的程序登記變成等你，同時送出權限通知：併成一則，帶上通知文字。
        let ask = attention(
            run.at + 500,
            "notify",
            Some("Claude Code"),
            Some("Claude needs your permission to use Bash"),
        );
        run.tick(CliState::Waiting, Some(&ask), false);
        run.ticks(10, CliState::Waiting, Some(&ask));
        // 還在等同一件事：響鈴、閒置通知都不再推。
        let bell = attention(run.at + 1, "bell", None, None);
        run.ticks(3, CliState::Waiting, Some(&bell));
        assert_eq!(
            run.notices(),
            [Notice::NeedsYou {
                detail: Some("Claude needs your permission to use Bash".into()),
                waiting: true,
                bell: false,
            }]
        );
        assert_eq!(
            run.notices()[0].body(),
            "需要你确认：Claude needs your permission to use Bash"
        );
        // 你回應之後繼續工作，做完了推一則「完成了」。
        run.ticks(5, CliState::Busy, None);
        run.ticks(6, CliState::Idle, None);
        assert_eq!(run.notices()[1], Notice::Finished { detail: None });
        assert_eq!(run.notices()[1].body(), "这一轮完成了");
        assert_eq!(run.sent.len(), 2);
        // 下一次權限確認是新的一件事，照樣推。
        run.ticks(2, CliState::Busy, None);
        run.ticks(3, CliState::Waiting, None);
        assert_eq!(
            run.notices()[2],
            Notice::NeedsYou {
                detail: None,
                waiting: true,
                bell: false
            }
        );
        assert_eq!(run.notices()[2].body(), "在等你回应");
    }

    #[test]
    fn a_notice_that_arrives_before_the_registry_is_not_pushed_twice() {
        let mut run = Run::new();
        run.ticks(2, CliState::Busy, None);
        let ask = attention(
            run.at,
            "notify",
            None,
            Some("Claude needs your permission to use Edit"),
        );
        run.ticks(3, CliState::Busy, Some(&ask));
        assert_eq!(run.sent.len(), 1);
        // 程序登記幾秒後才變成等你：同一件事。
        run.ticks(5, CliState::Waiting, Some(&ask));
        assert_eq!(run.sent.len(), 1);
    }

    #[test]
    fn reviewing_bell_after_artifacts_finishes_the_turn() {
        use crate::harness::agy::tests::{reviewing_screen, REVIEW_DONE};
        let mut run = Run::new();
        run.ticks(3, CliState::Busy, None);
        let bell = attention(run.at, "bell", None, None);
        let (cli, _) = reviewing_screen(REVIEW_DONE);
        run.ticks(5, cli, Some(&bell));
        assert_eq!(run.notices(), [Notice::Finished { detail: None }]);
    }

    pub(crate) fn check_waiting_bell(runtime: &Runtime, expected: &str) {
        let mut run = Run::new();
        let bell = attention(run.at, "bell", None, None);
        let state = runtime.cli.lock().unwrap().unwrap().0;
        run.ticks(4, state, Some(&bell));
        assert!(!state.takes_input());
        let message = Message::notice(
            session("s", "测试", "CLI"),
            &run.notices()[0],
            &Detail::of(runtime),
            1,
            run.at,
        );
        assert_eq!(message.body, expected);
    }

    #[test]
    fn the_idle_notice_and_idle_bells_do_not_count_as_needing_you() {
        let mut run = Run::new();
        run.ticks(4, CliState::Busy, None);
        run.ticks(3, CliState::Idle, None);
        assert_eq!(run.notices(), [Notice::Finished { detail: None }]);
        // 一分鐘後 Claude Code 送「等你輸入」：那是做完了，不是卡在你身上。
        let idle = attention(
            run.at,
            "notify",
            Some("Claude Code"),
            Some("Claude is waiting for your input"),
        );
        run.ticks(5, CliState::Idle, Some(&idle));
        // terminal_bell 的閒置提醒只有響鈴：CLI 空著，也不推。
        let bell = attention(run.at, "bell", None, None);
        run.ticks(5, CliState::Idle, Some(&bell));
        assert_eq!(run.sent.len(), 1);
        // 判斷不出 CLI 狀態時：閒置通知仍然不算，其他提醒才推。
        let mut unknown = Run::new();
        let idle = attention(
            unknown.at,
            "notify",
            None,
            Some("Claude is waiting for your input"),
        );
        unknown.ticks(5, CliState::Unknown, Some(&idle));
        assert!(unknown.sent.is_empty());
        let bell = attention(unknown.at, "bell", None, None);
        unknown.ticks(3, CliState::Unknown, Some(&bell));
        assert_eq!(
            unknown.notices(),
            [Notice::NeedsYou {
                detail: None,
                waiting: false,
                bell: true
            }]
        );
        assert_eq!(unknown.notices()[0].body(), "终端响铃，可能在等你处理");
        // 一直響鈴：一分鐘內不再推。
        for _ in 0..10 {
            let again = attention(unknown.at, "bell", None, None);
            unknown.ticks(4, CliState::Unknown, Some(&again));
        }
        assert_eq!(unknown.sent.len(), 1);
        unknown.ticks(30, CliState::Unknown, None);
        let later = attention(unknown.at, "bell", None, None);
        unknown.ticks(3, CliState::Unknown, Some(&later));
        assert_eq!(unknown.sent.len(), 2);
        // 只說「需要你注意」的通用文字不當內容；有文字的提醒不受響鈴的限制。
        let generic = attention(
            unknown.at,
            "notify",
            Some("Claude Code"),
            Some("Claude needs your attention"),
        );
        unknown.ticks(3, CliState::Unknown, Some(&generic));
        assert_eq!(unknown.notices()[2].body(), "在等你回应");
    }

    #[test]
    fn bells_do_not_interrupt_known_work_or_survive_a_later_working_state() {
        for cli in [CliState::Busy, CliState::Background] {
            let mut run = Run::new();
            run.ticks(3, cli, None);
            let bell = attention(run.at, "bell", None, None);
            run.ticks(4, cli, Some(&bell));
            assert!(run.notices().is_empty());
            run.ticks(3, CliState::Idle, Some(&bell));
            assert_eq!(run.notices(), [Notice::Finished { detail: None }]);

            // 鈴聲先到、CLI 的狀態下一秒才到：未發出的備援提醒也不能變成待回應通知。
            let mut unknown = Run::new();
            let bell = attention(unknown.at, "bell", None, None);
            unknown.tick(CliState::Unknown, Some(&bell), false);
            unknown.ticks(4, cli, None);
            assert!(unknown.notices().is_empty());
        }
    }

    #[test]
    fn badge_and_push_use_the_same_terminal_attention_priority() {
        let bell = attention(1, "bell", None, None);
        let permission = attention(1, "notify", None, Some("Permission needed"));
        for cli in [None, Some(CliState::Unknown), Some(CliState::Waiting)] {
            assert!(attention_needs_you(cli, &bell));
        }
        for cli in [CliState::Idle, CliState::Busy, CliState::Background] {
            assert!(!attention_needs_you(Some(cli), &bell));
        }
        assert!(!attention_needs_you(Some(CliState::Idle), &permission));
        assert!(attention_needs_you(Some(CliState::Busy), &permission));
        assert!(attention_needs_you(Some(CliState::Waiting), &permission));
    }

    #[test]
    fn an_idle_notification_can_still_supply_the_finished_summary() {
        let mut run = Run::new();
        run.ticks(3, CliState::Busy, None);
        let complete = attention(run.at, "notify", None, Some("检查已完成"));
        run.ticks(3, CliState::Idle, Some(&complete));
        assert_eq!(
            run.notices(),
            [Notice::Finished {
                detail: Some("检查已完成".into())
            }]
        );
    }

    #[test]
    fn queued_messages_suppress_the_finished_push() {
        let mut run = Run::new();
        run.ticks(3, CliState::Busy, None);
        // 這一輪結束時還有排隊的訊息：佇列會接著送，不推。
        run.tick(CliState::Idle, None, true);
        run.tick(CliState::Idle, None, true);
        run.tick(CliState::Idle, None, false);
        run.tick(CliState::Idle, None, false);
        assert!(run.sent.is_empty());
        // 下一則做完、佇列空了：推一則。
        run.ticks(4, CliState::Busy, None);
        run.ticks(4, CliState::Idle, None);
        assert_eq!(run.notices(), [Notice::Finished { detail: None }]);
    }

    #[test]
    fn a_notice_sent_as_the_turn_ends_becomes_one_finished_push() {
        let mut run = Run::new();
        run.ticks(5, CliState::Busy, None);
        // Codex 做完一輪時送出回覆摘要的通知，rollout 同時顯示這一輪結束。
        let done = attention(
            run.at + 200,
            "notify",
            Some("Codex"),
            Some("已经修好登录页的跳转"),
        );
        run.tick(CliState::Busy, Some(&done), false);
        run.ticks(5, CliState::Idle, Some(&done));
        assert_eq!(
            run.notices(),
            [Notice::Finished {
                detail: Some("已经修好登录页的跳转".into())
            }]
        );
        assert_eq!(
            run.notices()[0].body(),
            "这一轮完成了：已经修好登录页的跳转"
        );
        // 一輪推過之後才到的通知不再推。
        let late = attention(run.at, "notify", None, Some("Agent turn complete"));
        run.ticks(5, CliState::Idle, Some(&late));
        assert_eq!(run.sent.len(), 1);
        // 一個短暫的空檔（一秒）不算做完。
        run.ticks(3, CliState::Busy, None);
        run.tick(CliState::Idle, None, false);
        run.ticks(3, CliState::Busy, None);
        assert_eq!(run.sent.len(), 1);
    }

    #[test]
    fn approvals_during_a_codex_turn_each_push() {
        let mut run = Run::new();
        run.ticks(2, CliState::Busy, None);
        let first = attention(
            run.at,
            "notify",
            None,
            Some("Approval requested: cargo test"),
        );
        run.ticks(3, CliState::Busy, Some(&first));
        let second = attention(
            run.at,
            "notify",
            None,
            Some("Codex wants to edit src/main.rs"),
        );
        run.ticks(3, CliState::Busy, Some(&second));
        assert_eq!(
            run.notices().iter().map(Notice::body).collect::<Vec<_>>(),
            [
                "需要你确认：Approval requested: cargo test",
                "需要你确认：Codex wants to edit src/main.rs"
            ]
        );
        // 判斷不出狀態的那一刻沿用上次的（忙），不會因此誤判做完。
        run.ticks(3, CliState::Unknown, None);
        assert_eq!(run.sent.len(), 2);
    }

    #[test]
    fn stopped_sessions_reset_and_never_push() {
        let mut tracker = Tracker::default();
        let busy = Facts {
            running: true,
            cli: CliState::Busy,
            attention: None,
            queued: false,
        };
        tracker.observe(&busy, 1_000);
        let ask = attention(
            1_500,
            "notify",
            None,
            Some("Claude needs your permission to use Bash"),
        );
        let stopped = Facts {
            running: false,
            cli: CliState::Unknown,
            attention: Some(&ask),
            queued: false,
        };
        for at in [2_000, 3_000, 9_000] {
            assert_eq!(tracker.observe(&stopped, at), None);
        }
        assert!(!tracker.working && tracker.pending.is_none());
    }

    #[test]
    fn titles_name_the_cli_once() {
        assert_eq!(
            with_agent("修好登录".into(), "Claude Code"),
            "修好登录 · Claude Code"
        );
        // 終端會話的標題本來就是「项目 · 终端」。
        assert_eq!(with_agent("verify · 终端".into(), "终端"), "verify · 终端");
    }

    #[tokio::test]
    async fn every_notice_also_goes_to_the_local_apps_on_the_stream() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        let push = Push::open(Arc::clone(&store), None).unwrap();
        // 沒有 App 連著：不算在聽，送了也不出錯。
        assert!(!push.listening());
        push.announce(&Message::quota(
            "额度".into(),
            "已用 80%".into(),
            "quota".into(),
            1,
        ));
        let mut app = push.local.subscribe();
        assert!(push.listening());
        let asking = Detail {
            asking: Some("等你批准 · 运行 npm ci".into()),
            said: None,
        };
        let needs = Notice::NeedsYou {
            detail: None,
            waiting: true,
            bell: false,
        };
        push.announce(&Message::notice(
            session("s1", "修好登录", "Claude Code"),
            &needs,
            &asking,
            2,
            5,
        ));
        let finished = Notice::Finished { detail: None };
        let said = Detail {
            asking: None,
            said: Some("已修好".into()),
        };
        push.announce(&Message::notice(
            session("s1", "修好登录", "Claude Code"),
            &finished,
            &said,
            0,
            6,
        ));
        // 跟推送的內容一樣：標題、內容、同一個會話同一個 tag、點了打開的網址、App 圖示上的數字。
        let first: Value = serde_json::from_str(&app.recv().await.unwrap()).unwrap();
        assert_eq!(first["title"], "修好登录 · Claude Code");
        assert_eq!(first["body"], "等你批准 · 运行 npm ci");
        assert_eq!(first["tag"], "s1");
        assert_eq!(first["url"], "/#/s/s1");
        assert_eq!(first["badge"], 2);
        // 是哪一種、哪個會話：連著這裡的其他伺服器照它轉給自己的通知渠道。
        assert_eq!(first["event"], "needs_you");
        assert_eq!(
            first["session"],
            json!({"id":"s1","name":"修好登录","cli":"Claude Code"})
        );
        let second: Value = serde_json::from_str(&app.recv().await.unwrap()).unwrap();
        assert_eq!(second["body"], "完成了 · 已修好");
        assert_eq!(second["url"], "/#/s/s1?result");
        assert_eq!(second["event"], "finished");
        drop(app);
        assert!(!push.listening());
    }

    #[test]
    fn shared_folder_notices_open_the_folder_on_the_server_that_owns_it() {
        let folder = FolderRef {
            replica: false,
            id: "f1".into(),
            backend: "nas".into(),
        };
        let message = Message::folder(folder.clone(), "共享文件夹「web」已停止写回", "", true, 7);
        assert!(message.event.for_channels());
        assert_eq!(message.tag, "pool-share-f1");
        assert_eq!(message.url, "/#/pool/share/f1?server=nas");
        assert_eq!(
            message.app_link("nas").as_deref(),
            Some("tapcode://pool/share/f1?server=nas")
        );
        // 轉到另一台：網址照樣寫著共享所在的那台，本機沒有記下它的 backendId 也打得開。
        let payload = serde_json::from_slice::<Value>(&message.payload()).unwrap();
        let server = ServerRef {
            id: "srv".into(),
            name: "NAS".into(),
            backend: None,
        };
        let relayed = Message::relayed(server.clone(), &payload, 0, 7);
        assert_eq!(relayed.event, Event::SharedFolder);
        assert_eq!(relayed.folder, Some(folder));
        assert_eq!(relayed.url, message.url);
        assert_eq!(
            relayed.app_link("mac").as_deref(),
            Some("tapcode://pool/share/f1?server=mac&origin=nas")
        );
        for url in [
            "/",
            "/#/s/s1",
            "/#/pool/other/f1?server=nas",
            "/#/pool/share/f1",
            "/#/pool/share/?server=nas",
            "/#/pool/share/f1?server=",
            "/#/pool/replica/a/b?server=nas",
        ] {
            assert_eq!(FolderRef::parse(url), None, "{url}");
        }
    }

    #[test]
    fn relayed_notices_keep_their_kind_and_session_even_from_older_servers() {
        let server = || ServerRef {
            id: "srv".into(),
            name: "Mac mini".into(),
            backend: None,
        };
        // 新版的那台寫了是哪一種、哪個會話。
        let current = Message::relayed(
            server(),
            &json!({"title":"修复登录 · Codex","body":"完成了 · 已修好","tag":"s9","url":"/#/s/s9?result",
                "event":"finished","session":{"id":"s9","name":"修复登录","cli":"Codex"},"badge":3}),
            1,
            7,
        );
        assert_eq!(current.title, "Mac mini · 修复登录 · Codex");
        assert_eq!(current.tag, "srv:s9");
        assert_eq!(current.event, Event::Finished);
        assert_eq!(
            current.session,
            Some(SessionRef {
                id: "s9".into(),
                name: "修复登录".into(),
                cli: "Codex".into()
            })
        );
        assert_eq!(current.server, Some(server()));
        // 更早的版本沒寫：照網址看。等你的、做完的送到通知渠道；網址是 / 的（測試，或更早的版本的額度提醒）不送。
        let older = |url: &str| {
            Message::relayed(
                server(),
                &json!({"title":"修复登录 · Codex","body":"在等你回应","tag":"s9","url":url}),
                0,
                7,
            )
        };
        assert_eq!(older("/#/s/s9").event, Event::NeedsYou);
        assert_eq!(older("/#/s/s9").session.unwrap().id, "s9");
        assert_eq!(older("/#/s/s9?result").event, Event::Finished);
        assert_eq!(older("/").event, Event::Test);
        assert!(older("/#/s/s9").event.for_channels());
        assert!(!older("/").event.for_channels());
        // 額度提醒跟系統推送一樣送到通知渠道；系統推送的測試不送。
        assert!(
            Message::quota("额度".into(), "已用 80%".into(), "q".into(), 1)
                .event
                .for_channels()
        );
        assert!(!Message::test(1).event.for_channels());
    }

    #[test]
    fn app_links_name_the_server_and_the_session() {
        let backend = "0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b";
        let session = SessionRef {
            id: "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60".into(),
            name: "修复登录".into(),
            cli: "Claude Code".into(),
        };
        let notice = Notice::NeedsYou {
            detail: None,
            waiting: true,
            bell: false,
        };
        let detail = Detail {
            asking: None,
            said: None,
        };
        let local = Message::notice(session.clone(), &notice, &detail, 1, 7);
        assert_eq!(
            local.app_link(backend).as_deref(),
            Some(
                "tapcode://session/6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60?server=0b7e9c1a-5d2f-4e8b-9a61-3c4d5e6f7a8b"
            )
        );
        // 轉來的：另帶會話所在那台的 backendId；更早加的那台沒記著時只有本機。
        let relayed = |backend: Option<&str>| {
            Message::relayed(
                ServerRef {
                    id: "srv".into(),
                    name: "Mac mini".into(),
                    backend: backend.map(String::from),
                },
                &json!({"title":"修复登录 · Codex","body":"完成了 · 已修好","tag":"s9","url":"/#/s/s9?result",
                    "event":"finished","session":{"id":"s9","name":"修复登录","cli":"Codex"}}),
                0,
                7,
            )
        };
        assert_eq!(
            relayed(Some("aa11")).app_link("bb22").as_deref(),
            Some("tapcode://session/s9?server=bb22&origin=aa11")
        );
        assert_eq!(
            relayed(None).app_link("bb22").as_deref(),
            Some("tapcode://session/s9?server=bb22")
        );
        // 那台寫的會話 ID 不是 UUID：照網址的規則編碼，不會多出一段路徑或參數。
        let odd = Message::relayed(
            ServerRef {
                id: "srv".into(),
                name: "Mac mini".into(),
                backend: Some("a&b".into()),
            },
            &json!({"title":"x","body":"y","tag":"t","url":"/#/s/a?b","event":"needs_you",
                "session":{"id":"a/b?c=d#e","name":"x","cli":""}}),
            0,
            7,
        );
        assert_eq!(
            odd.app_link("bb22").as_deref(),
            Some("tapcode://session/a%2Fb%3Fc=d%23e?server=bb22&origin=a%26b")
        );
        // 沒有會話的沒有網址。
        assert_eq!(
            Message::quota("额度".into(), "已用 80%".into(), "q".into(), 1).app_link(backend),
            None
        );
        assert_eq!(Message::channel_test(1).app_link(backend), None);
    }

    #[test]
    fn any_visible_page_keeps_pushes_quiet_until_it_hides_goes_stale_or_disconnects() {
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        let push = Arc::new(Push::open(Arc::clone(&store), None).unwrap());
        let at = 1_000_000;
        assert!(!push.quiet(at));
        let phone = push.page(at);
        let laptop = push.page(at);
        // 連上但還沒回報：不算在眼前（舊版頁面不會回報）。
        assert!(!push.quiet(at));
        phone.report(true, at);
        assert!(push.quiet(at + 1000));
        phone.report(false, at + 2000);
        assert!(!push.quiet(at + 2000));
        // 另一台在眼前也算。
        laptop.report(true, at + 3000);
        assert!(push.quiet(at + 3000));
        // 連 ping 都沒回（手機鎖屏、網路斷了）：10 秒後不再算。
        assert!(push.quiet(at + 3000 + HEARD_MS));
        assert!(!push.quiet(at + 3001 + HEARD_MS));
        // 有回 ping、但頁面不再回報（凍結了）：45 秒後也不再算。
        for second in 1..=50 {
            laptop.heard(at + 3000 + second * 1000);
        }
        assert!(!push.quiet(at + 3000 + 50_000));
        laptop.report(true, at + 60_000);
        assert!(push.quiet(at + 60_000));
        drop(laptop);
        assert!(!push.quiet(at + 60_000));
        drop(phone);
        assert!(push.pages.lock().unwrap().is_empty());
        // 同一把 VAPID 金鑰：重開也一樣；存的私鑰壞了就換一把新的，後端照樣啟動。
        let again = Push::open(Arc::clone(&store), None).unwrap();
        assert_eq!(again.public_key(), push.public_key());
        store.set_setting(VAPID_SETTING, Some("壞掉")).unwrap();
        let renewed = Push::open(Arc::clone(&store), None).unwrap();
        assert_ne!(renewed.public_key(), push.public_key());
        assert_eq!(
            Push::open(Arc::clone(&store), None).unwrap().public_key(),
            renewed.public_key()
        );
    }

    fn info(agent: &str, title: &str, terminal: Option<&str>) -> SessionInfo {
        SessionInfo {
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
            id: "s".into(),
            project_id: "p".into(),
            title: title.into(),
            agent: agent.into(),
            executable: agent.into(),
            args: vec![],
            created_at: 0,
            status: "running".into(),
            exit_code: None,
            terminal_title: terminal.map(String::from),
            agent_session_id: None,
            replaces: None,
            worktree: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
        }
    }

    /// 與 web/src/connection.test.ts 的 displayTitle 用例相同。
    #[test]
    fn titles_follow_the_web_rules() {
        let claude = |terminal: Option<&str>| info("claude", "tap-code · claude", terminal);
        assert_eq!(
            display_title(&claude(Some("✳ X")), Some(" 登录页 "), Some("修复登录")),
            "登录页"
        );
        assert_eq!(
            display_title(&claude(Some("✳ 别的")), None, Some("修复登录")),
            "修复登录"
        );
        assert_eq!(
            display_title(&claude(Some("✳ 修复登录流程")), None, None),
            "修复登录流程"
        );
        assert_eq!(
            display_title(&claude(Some("⠋ Building")), None, None),
            "Building"
        );
        assert_eq!(
            display_title(
                &info(
                    "codex",
                    "tap-code · codex",
                    Some("⠙ Review approvals | tap-code")
                ),
                None,
                None
            ),
            "Review approvals"
        );
        assert_eq!(
            display_title(&claude(Some("✳ Claude Code")), None, None),
            "未命名对话"
        );
        assert_eq!(display_title(&claude(Some("✳ ")), None, None), "未命名对话");
        assert_eq!(
            display_title(&claude(Some("tap-code")), None, None),
            "未命名对话"
        );
        assert_eq!(display_title(&claude(None), Some("  "), None), "未命名对话");
        let shell = |terminal: Option<&str>| info("shell", "tap-code · shell", terminal);
        assert_eq!(
            display_title(&shell(Some("root@host: ~/code")), None, None),
            "root@host: ~/code"
        );
        assert_eq!(display_title(&shell(None), None, None), "tap-code · shell");
        // 其他 CLI 跟終端一樣照終端標題。
        let gemini = info("gemini", "tap-code · Gemini CLI", Some("✦ Gemini - ~/code"));
        assert_eq!(display_title(&gemini, None, None), "Gemini - ~/code");
        assert_eq!(short(&"长".repeat(100), 10).chars().count(), 10);
        assert_eq!(short("a\x1b[31mb\n", 10), "a[31mb");
    }

    fn device_keys() -> (p256::SecretKey, String, [u8; 16]) {
        use p256::elliptic_curve::sec1::ToEncodedPoint;
        let secret = p256::SecretKey::random(&mut rand::rngs::OsRng);
        let public = webpush::encode(secret.public_key().to_encoded_point(false).as_bytes());
        (secret, public, *b"0123456789abcdef")
    }

    #[test]
    fn subscriptions_are_validated_before_they_are_kept() {
        let (_, public, auth) = device_keys();
        let request = |endpoint: &str, p256dh: &str, auth: &str| SubscribeRequest {
            endpoint: endpoint.into(),
            keys: SubscribeKeys {
                p256dh: p256dh.into(),
                auth: auth.into(),
            },
        };
        let auth = webpush::encode(&auth);
        let kept = validate(
            request(
                "https://web.push.apple.com/QGuQyavXutnMH6",
                &format!("{public}="),
                &auth,
            ),
            Some("https://tap.example.com".into()),
        )
        .unwrap();
        assert_eq!(kept.p256dh, public);
        assert_eq!(kept.origin.as_deref(), Some("https://tap.example.com"));
        for endpoint in [
            "http://fcm.googleapis.com/fcm/send/x",
            "https://127.0.0.1/push",
            "https://[::1]/push",
            "https://localhost/push",
            "https://push.local/x",
            "https://user:pass@fcm.googleapis.com/x",
            "not a url",
        ] {
            assert!(
                validate(request(endpoint, &public, &auth), None).is_err(),
                "{endpoint}"
            );
        }
        assert!(validate(request("https://fcm.googleapis.com/x", "AAAA", &auth), None).is_err());
        assert!(validate(
            request("https://fcm.googleapis.com/x", &public, "AAAA"),
            None
        )
        .is_err());
        let long = format!("https://fcm.googleapis.com/{}", "x".repeat(2100));
        assert!(validate(request(&long, &public, &auth), None).is_err());
    }

    #[test]
    fn contacts_are_ones_apple_accepts() {
        assert_eq!(
            contact("https://tap-app.cdn.example.com").as_deref(),
            Some("https://tap-app.cdn.example.com")
        );
        assert_eq!(
            contact("https://box.tail1a2b3c.ts.net:8443").as_deref(),
            Some("https://box.tail1a2b3c.ts.net:8443")
        );
        for origin in [
            "http://tap.example.com",
            "https://localhost:3000",
            "https://100.64.0.10",
            "https://tap.local",
            "https://tap.invalid",
            "null",
        ] {
            assert_eq!(contact(origin), None, "{origin}");
        }
        assert!(valid_subject("mailto:me@gmail.com"));
        assert!(valid_subject("https://tap.example.com"));
        assert!(!valid_subject("mailto:tap-code@localhost"));
        assert!(!valid_subject("mailto: <me@gmail.com>"));
        assert!(!valid_subject("me@gmail.com"));
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        let subscription = PushSubscription {
            endpoint: "https://web.push.apple.com/x".into(),
            p256dh: String::new(),
            auth: String::new(),
            origin: Some("https://tap.example.com".into()),
        };
        // 設定的聯絡方式優先，其次是訂閱時的網頁來源；無效的設定不用。
        let push = Push::open(Arc::clone(&store), Some(" mailto:me@gmail.com ".into())).unwrap();
        assert_eq!(push.subject(&subscription), "mailto:me@gmail.com");
        let push = Push::open(Arc::clone(&store), Some("tap-code@localhost".into())).unwrap();
        assert_eq!(push.subject(&subscription), "https://tap.example.com");
        let bare = PushSubscription {
            origin: None,
            ..subscription
        };
        assert_eq!(push.subject(&bare), FALLBACK_SUBJECT);
    }

    struct Captured {
        path: String,
        headers: HeaderMap,
        body: Vec<u8>,
    }

    /// 本機的假推送服務：記下收到的請求；`gone` 回 410，`bad` 回 Apple 式的 403。
    async fn mock_push_service() -> (String, tokio::sync::mpsc::UnboundedReceiver<Captured>) {
        use axum::{body::Bytes, extract::Path, routing::post};
        let (sender, receiver) = tokio::sync::mpsc::unbounded_channel();
        let app = axum::Router::new().route(
            "/push/{device}",
            post(
                move |Path(device): Path<String>, headers: HeaderMap, body: Bytes| {
                    let sender = sender.clone();
                    async move {
                        let response = match device.as_str() {
                            "gone" => StatusCode::GONE.into_response(),
                            "bad" => (StatusCode::FORBIDDEN, r#"{"reason":"BadJwtToken"}"#)
                                .into_response(),
                            _ => StatusCode::CREATED.into_response(),
                        };
                        let _ = sender.send(Captured {
                            path: device,
                            headers,
                            body: body.to_vec(),
                        });
                        response
                    }
                },
            ),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await });
        (format!("http://{address}"), receiver)
    }

    /// 從頭到尾：加密送到假推送服務，用裝置的私鑰解開，內容、標頭與 VAPID 簽名都對；
    /// 410 的訂閱被刪掉，403 的留著。
    #[tokio::test]
    async fn delivers_encrypted_notifications_that_the_device_can_read() {
        use p256::ecdsa::{signature::Verifier, Signature, VerifyingKey};
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        let token = store.create_token("手机").unwrap()["id"]
            .as_str()
            .unwrap()
            .to_string();
        let push = Push::open(Arc::clone(&store), None).unwrap();
        let (base, mut requests) = mock_push_service().await;
        let (secret, public, auth) = device_keys();
        let subscription = |device: &str| PushSubscription {
            endpoint: format!("{base}/push/{device}"),
            p256dh: public.clone(),
            auth: webpush::encode(&auth),
            origin: Some("https://tap.example.com".into()),
        };
        for device in ["phone", "gone", "bad"] {
            store
                .save_push_subscription(&subscription(device), &token)
                .unwrap();
        }
        let notice = Notice::NeedsYou {
            detail: Some("Claude needs your permission to use Bash".into()),
            waiting: true,
            bell: false,
        };
        let id = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";
        let message = Message::notice(
            session(id, "修复登录", "Claude Code"),
            &notice,
            &Detail::default(),
            2,
            1_760_000_000_000,
        );
        push.deliver(&store.push_subscriptions().unwrap(), &message)
            .await;

        let mut captured = HashMap::new();
        for _ in 0..3 {
            let request = requests.recv().await.unwrap();
            captured.insert(request.path.clone(), request);
        }
        let phone = &captured["phone"];
        let header = |name: &str| {
            phone
                .headers
                .get(name)
                .unwrap()
                .to_str()
                .unwrap()
                .to_string()
        };
        assert_eq!(header("ttl"), "3600");
        assert_eq!(header("urgency"), "high");
        assert_eq!(header("content-encoding"), "aes128gcm");
        assert!(phone.headers.get("topic").is_none());
        let (jwt, key) = header("authorization")
            .strip_prefix("vapid t=")
            .unwrap()
            .split_once(", k=")
            .map(|(jwt, key)| (jwt.to_string(), key.to_string()))
            .unwrap();
        assert_eq!(key, push.public_key());
        let (input, signature) = jwt.rsplit_once('.').unwrap();
        VerifyingKey::from_sec1_bytes(&webpush::decode(&key).unwrap())
            .unwrap()
            .verify(
                input.as_bytes(),
                &Signature::from_slice(&webpush::decode(signature).unwrap()).unwrap(),
            )
            .unwrap();
        let claims: Value =
            serde_json::from_slice(&webpush::decode(input.split_once('.').unwrap().1).unwrap())
                .unwrap();
        assert_eq!(claims["aud"], base);
        assert_eq!(claims["sub"], "https://tap.example.com");
        let expires = claims["exp"].as_u64().unwrap();
        let seconds = now() / 1000;
        assert!(expires > seconds && expires <= seconds + 24 * 3600);

        // 只有這台裝置的私鑰解得開。
        let payload: Value =
            serde_json::from_slice(&webpush::decrypt(&secret, &auth, &phone.body).unwrap())
                .unwrap();
        assert_eq!(
            payload,
            json!({
                "title": "修复登录 · Claude Code",
                "body": "需要你确认：Claude needs your permission to use Bash",
                "tag": id,
                "url": format!("/#/s/{id}"),
                "badge": 2,
                "at": 1_760_000_000_000u64,
                "event": "needs_you",
                "session": {"id": id, "name": "修复登录", "cli": "Claude Code"},
            })
        );
        let stranger = p256::SecretKey::random(&mut rand::rngs::OsRng);
        assert!(webpush::decrypt(&stranger, &auth, &phone.body).is_err());

        let left = store
            .push_subscriptions()
            .unwrap()
            .into_iter()
            .map(|subscription| subscription.endpoint)
            .collect::<Vec<_>>();
        assert_eq!(
            left,
            [subscription("phone").endpoint, subscription("bad").endpoint]
        );

        // 完成了：一般優先級。
        let finished = Message::notice(
            session(id, "修复登录", "Codex"),
            &Notice::Finished { detail: None },
            &Detail::default(),
            0,
            1,
        );
        push.deliver(&[subscription("phone")], &finished).await;
        let request = requests.recv().await.unwrap();
        assert_eq!(request.headers["urgency"], "normal");
        let payload: Value =
            serde_json::from_slice(&webpush::decrypt(&secret, &auth, &request.body).unwrap())
                .unwrap();
        assert_eq!(
            (payload["body"].as_str(), payload["badge"].as_u64()),
            (Some("这一轮完成了"), Some(0))
        );
        // 點了直接打開交付卡。
        assert_eq!(payload["url"], format!("/#/s/{id}?result"));
        // 測試通知不動 App 圖示的數字。
        assert!(
            serde_json::from_slice::<Value>(&Message::test(1).payload()).unwrap()["badge"]
                .is_null()
        );
    }
}
