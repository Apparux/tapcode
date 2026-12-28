//! 對話紀錄裡使用者事件的來源標記（Tap-Code 送出 vs 使用者頁面送出 vs 終端直接輸入）。
//!
//! 原理與 `teams/attempts.rs` 相同：在送入 CLI 之前於輸入鎖內記下原生紀錄檔尾游標、正規化文字摘要與
//! 結構化來源／前言分界；CLI 寫進紀錄後以增量掃描比對時間與摘要，將配對到的 `event_key` 持久化在
//! `session_message_origins` 表，供對話紀錄接口與即時推送直接附掛到 `Event::User`／`Event::Queued`。
//! 絕不做整段文字相等比對，可容忍換行變空白、上傳圖片路徑剝除與 `<pasted_content>` 包裝及跳脫。

use crate::{
    queue::{QueueOrigin, Queued, TeamKind},
    sessions::{Manager, Runtime, SendFailure},
    storage::{now, Store},
    teams::{attempts, replies},
    transcript::{self, Event},
};
use anyhow::Result;
#[cfg(test)]
use rusqlite::OptionalExtension;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
};
use uuid::Uuid;

/// 寫入後等待 CLI 落盤的觀察期限（毫秒）；與 `teams/attempts.rs` 相同。
const PICKUP_WINDOW_MS: u64 = 10 * 60_000;

/// 訊息來源：Tap-Code 自動送出，或使用者從 Tap-Code 頁面送出。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OriginSource {
    Tapcode,
    User,
}

impl OriginSource {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Tapcode => "tapcode",
            Self::User => "user",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "tapcode" => Some(Self::Tapcode),
            "user" => Some(Self::User),
            _ => None,
        }
    }
}

/// Tap-Code 自動送出的訊息種類。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TapCodeKind {
    /// 任務派工（具體動作見 `dispatch_kind`：assign / steer / resume / retry / reassign / resend）。
    Dispatch,
    /// 團隊通知（成員進展、改名、角色變更通知、休眠、評價請求等）。
    Notice,
    /// 團隊看守通知與催報提醒。
    Watchdog,
    /// 首次統籌團隊說明（單獨拆段送出時）。
    Briefing,
    /// 首次角色說明（單獨拆段送出時）。
    Role,
    /// 角色說明更新（單獨拆段送出時）。
    RoleUpdate,
    /// 首次團隊規則（單獨拆段送出時）。
    Rules,
    /// 團隊規則更新（單獨拆段送出時）。
    RulesUpdate,
    /// 資源提醒（記憶體超限）。
    Resource,
    /// 驗證結果。
    Verify,
    /// 附加內容（續）（拆段後的第二段起）。
    Continued,
    /// 統籌交接包與交接草稿提示。
    Handoff,
    /// 私人工作評價。
    PrivateReview,
}

impl TapCodeKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Dispatch => "dispatch",
            Self::Notice => "notice",
            Self::Watchdog => "watchdog",
            Self::Briefing => "briefing",
            Self::Role => "role",
            Self::RoleUpdate => "role_update",
            Self::Rules => "rules",
            Self::RulesUpdate => "rules_update",
            Self::Resource => "resource",
            Self::Verify => "verify",
            Self::Continued => "continued",
            Self::Handoff => "handoff",
            Self::PrivateReview => "private_review",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "dispatch" => Some(Self::Dispatch),
            "notice" => Some(Self::Notice),
            "watchdog" => Some(Self::Watchdog),
            "briefing" => Some(Self::Briefing),
            "role" => Some(Self::Role),
            "role_update" => Some(Self::RoleUpdate),
            "rules" => Some(Self::Rules),
            "rules_update" => Some(Self::RulesUpdate),
            "resource" => Some(Self::Resource),
            "verify" => Some(Self::Verify),
            "continued" => Some(Self::Continued),
            "handoff" => Some(Self::Handoff),
            "private_review" => Some(Self::PrivateReview),
            _ => None,
        }
    }
}

/// 附帶前言包含的段落種類（依出現順序）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrefaceKind {
    Briefing,
    Role,
    RoleUpdate,
    Rules,
    RulesUpdate,
    Notice,
}

impl PrefaceKind {
    pub fn to_standalone_kind(self) -> TapCodeKind {
        match self {
            Self::Briefing => TapCodeKind::Briefing,
            Self::Role => TapCodeKind::Role,
            Self::RoleUpdate => TapCodeKind::RoleUpdate,
            Self::Rules => TapCodeKind::Rules,
            Self::RulesUpdate => TapCodeKind::RulesUpdate,
            Self::Notice => TapCodeKind::Notice,
        }
    }
}

/// 隨佇列與資料庫持久保存的前言分界資料（供讀取紀錄時對齊實際事件文字）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredPreface {
    pub kinds: Vec<PrefaceKind>,
    pub preface: String,
    pub body: String,
}

/// 附掛在對話紀錄事件（`Event::User`／`Event::Queued`）上的前言與正文分界。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessagePreface {
    /// 附帶前言包含的段落種類（依出現順序）。
    pub kinds: Vec<PrefaceKind>,
    /// 正文在事件 `text` 中的起始位置（UTF-16 碼元偏移，與 Dart／JS 的 `substring` 一致）；
    /// 無法對齊時省略，用戶端可直接使用 `body`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body_start: Option<usize>,
    /// 正文內容（去除前言後的實際訊息文字；若含上傳圖片路徑則與對話紀錄一致去除圖片路徑）。
    pub body: String,
}

/// 隨佇列與資料庫持久保存的單個自動段落（供讀取紀錄時逐段對齊到實際事件文字）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredSection {
    pub kind: TapCodeKind,
    pub text: String,
}

/// 隨佇列與資料庫持久保存的分段中繼資料。
/// - `Whole(kind)`：整條自動訊息為單一段落（不重複保存全文，對齊時直接覆蓋整段非空 `event.text`）。
/// - `Parts(vec)`：多段組合（含前言段落與自動正文段落、或拆段後的子段落），讀取時逐段對齊。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StoredSections {
    Whole(TapCodeKind),
    Parts(Vec<StoredSection>),
}

/// 附掛在 `MessageOrigin` 上的單個段落範圍（半開區間 `[start, end)`，UTF-16 碼元偏移）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageSection {
    pub kind: TapCodeKind,
    pub start: usize,
    pub end: usize,
}

/// 附掛在對話紀錄事件（`Event::User`／`Event::Queued`）上的來源標記。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageOrigin {
    /// 送出記錄的 ID（頁面直接送出時，`input_ack` 帶回同一個 ID）：頁面照它認出「已发送」的那一則，不必比對文字。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub source: OriginSource,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<TapCodeKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dispatch_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preface: Option<MessagePreface>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sections: Option<Vec<MessageSection>>,
}

/// 隨 `queue::Queued` 保存的結構化來源中繼資料（跨重啟、交接與重試保留）。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QueuedOrigin {
    pub source: OriginSource,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<TapCodeKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dispatch_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preface: Option<StoredPreface>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sections: Option<StoredSections>,
}

impl QueuedOrigin {
    pub fn user() -> Self {
        Self {
            source: OriginSource::User,
            kind: None,
            dispatch_kind: None,
            preface: None,
            sections: None,
        }
    }

    pub fn user_with_preface(kinds: Vec<PrefaceKind>, preface: String, body: String) -> Self {
        Self {
            source: OriginSource::User,
            kind: None,
            dispatch_kind: None,
            preface: Some(StoredPreface {
                kinds,
                preface,
                body,
            }),
            sections: None,
        }
    }

    pub fn tapcode(kind: TapCodeKind) -> Self {
        Self {
            source: OriginSource::Tapcode,
            kind: Some(kind),
            dispatch_kind: None,
            preface: None,
            sections: Some(StoredSections::Whole(kind)),
        }
    }

    pub fn dispatch(dispatch_kind: impl Into<String>) -> Self {
        Self {
            source: OriginSource::Tapcode,
            kind: Some(TapCodeKind::Dispatch),
            dispatch_kind: Some(dispatch_kind.into()),
            preface: None,
            sections: Some(StoredSections::Whole(TapCodeKind::Dispatch)),
        }
    }

    pub fn with_preface(mut self, kinds: Vec<PrefaceKind>, preface: String, body: String) -> Self {
        self.preface = Some(StoredPreface {
            kinds,
            preface,
            body,
        });
        self.sections = None;
        self
    }

    pub fn with_sections(mut self, sections: StoredSections) -> Self {
        self.sections = Some(sections);
        self
    }

    pub fn with_preface_and_sections(
        mut self,
        kinds: Vec<PrefaceKind>,
        preface: String,
        body: String,
        mut preface_sections: Vec<StoredSection>,
    ) -> Self {
        if self.source == OriginSource::Tapcode {
            if let Some(body_kind) = self.kind {
                if !clean_body(&body).trim().is_empty() {
                    preface_sections.push(StoredSection {
                        kind: body_kind,
                        text: body.trim().to_string(),
                    });
                }
            }
        }
        self.preface = Some(StoredPreface {
            kinds,
            preface,
            body,
        });
        self.sections =
            (!preface_sections.is_empty()).then_some(StoredSections::Parts(preface_sections));
        self
    }

    /// 舊佇列項目沒有 `delivery_origin` 時，依 `QueueOrigin` 與 `team_notice` 安全推斷。
    pub fn from_queued(item: &Queued) -> Self {
        if let Some(origin) = &item.delivery_origin {
            return origin.clone();
        }
        match item.origin {
            Some(QueueOrigin::Team {
                kind: TeamKind::Task,
            }) => Self::tapcode(TapCodeKind::Dispatch),
            Some(QueueOrigin::Team {
                kind: TeamKind::Notice,
            }) => {
                if let Some(notice) = &item.team_notice {
                    if notice.payload["watchdog"] == true {
                        return Self::tapcode(TapCodeKind::Watchdog);
                    }
                    if notice.payload["directVerification"] == true {
                        return Self::tapcode(TapCodeKind::Verify);
                    }
                    if notice.payload["privateReview"] == true {
                        return Self::tapcode(TapCodeKind::PrivateReview);
                    }
                    if notice.payload.get("leaderHandoff").is_some()
                        || notice.payload["leaderHandoffDraft"] == true
                    {
                        return Self::tapcode(TapCodeKind::Handoff);
                    }
                }
                Self::tapcode(TapCodeKind::Notice)
            }
            Some(QueueOrigin::User) | None => Self::user(),
        }
    }
}

/// 舊資料庫一次性回填標記（寫在 `settings` 表）。
const BACKFILL_KEY: &str = "message_origin.backfill.v1";

/// 每次 `IN (...)` 查詢最多攜帶的鍵數，避免超過 SQLite 參數上限。
const KEY_QUERY_CHUNK: usize = 200;

/// 已解析來源標記（`(conversation_id, revision, keys)` → `HashMap<String, MessageOrigin>`）的有界 LRU 上限。
const ORIGIN_CACHE_MAX_ENTRIES: usize = 32;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct OriginCacheKey {
    conversation: String,
    revision: u64,
    keys: Vec<String>,
}

struct OriginCacheEntry {
    text_hash: u64,
    resolved: HashMap<String, MessageOrigin>,
    last_tick: u64,
}

#[derive(Default)]
struct OriginCacheLru {
    entries: HashMap<OriginCacheKey, OriginCacheEntry>,
    tick: u64,
}

impl OriginCacheLru {
    fn next_tick(&mut self) -> u64 {
        self.tick = self.tick.wrapping_add(1);
        self.tick
    }
}

/// 每個 `Store` 持有的對話來源修訂號與已解析頁來源 LRU 快取。
/// 修訂號於持有 `store.0` 資料庫鎖期間緊隨 `session_message_origins` 的新增、修改、刪除遞增，
/// 讓重複讀取未變動頁面時零次取得 SQLite 鎖，且新的 `observe` 確認結果立即生效、絕不讀到舊快取。
pub(crate) struct OriginCache {
    revision: std::sync::atomic::AtomicU64,
    lru: std::sync::Mutex<OriginCacheLru>,
    #[cfg(test)]
    db_queries: std::sync::atomic::AtomicU64,
    #[cfg(test)]
    cache_hits: std::sync::atomic::AtomicU64,
}

impl Default for OriginCache {
    fn default() -> Self {
        Self {
            revision: std::sync::atomic::AtomicU64::new(1),
            lru: std::sync::Mutex::new(OriginCacheLru::default()),
            #[cfg(test)]
            db_queries: std::sync::atomic::AtomicU64::new(0),
            #[cfg(test)]
            cache_hits: std::sync::atomic::AtomicU64::new(0),
        }
    }
}

impl OriginCache {
    fn get(
        &self,
        conversation: &str,
        revision: u64,
        text_hash: u64,
        keys: &[String],
    ) -> Option<HashMap<String, MessageOrigin>> {
        let lookup = OriginCacheKey {
            conversation: conversation.to_string(),
            revision,
            keys: keys.to_vec(),
        };
        let mut lru = self.lru.lock().unwrap();
        let tick = lru.next_tick();
        let entry = lru.entries.get_mut(&lookup)?;
        if entry.text_hash != text_hash {
            return None;
        }
        entry.last_tick = tick;
        let resolved = entry.resolved.clone();
        #[cfg(test)]
        self.cache_hits
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Some(resolved)
    }

    fn put(
        &self,
        conversation: &str,
        revision: u64,
        text_hash: u64,
        keys: Vec<String>,
        resolved: HashMap<String, MessageOrigin>,
    ) {
        let key = OriginCacheKey {
            conversation: conversation.to_string(),
            revision,
            keys,
        };
        let mut lru = self.lru.lock().unwrap();
        // 修訂號單調遞增，早於目前修訂號的舊快照不會再次命中，優先清掉以免佔用容量。
        lru.entries
            .retain(|existing, _| existing.revision >= revision);
        if !lru.entries.contains_key(&key) {
            while lru.entries.len() >= ORIGIN_CACHE_MAX_ENTRIES {
                let Some(oldest) = lru
                    .entries
                    .iter()
                    .min_by_key(|(_, entry)| entry.last_tick)
                    .map(|(k, _)| k.clone())
                else {
                    break;
                };
                lru.entries.remove(&oldest);
            }
        }
        let tick = lru.next_tick();
        lru.entries.insert(
            key,
            OriginCacheEntry {
                text_hash,
                resolved,
                last_tick: tick,
            },
        );
    }
}

pub(crate) fn revision(store: &Store) -> u64 {
    store.9.revision.load(std::sync::atomic::Ordering::Acquire)
}

pub(crate) fn bump_revision(store: &Store) {
    store
        .9
        .revision
        .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
}

/// 建表、建立精準查詢索引，並一次性回填既有已確認的 `team_task_attempts` 與 `team_watchdog_outbox`。
pub(crate) fn migrate(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS session_message_origins (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            conversation_id TEXT,
            queue_id TEXT,
            source TEXT NOT NULL,
            kind TEXT,
            dispatch_kind TEXT,
            preface_json TEXT,
            sections_json TEXT,
            digest TEXT NOT NULL,
            loose TEXT,
            baseline TEXT,
            checkpoint TEXT,
            write_started_at INTEGER NOT NULL,
            write_finished_at INTEGER,
            written_at INTEGER,
            write_state TEXT NOT NULL DEFAULT 'writing',
            confirmed_at INTEGER,
            event_at INTEGER,
            event_key TEXT
        );
        DROP INDEX IF EXISTS idx_message_origins_pending;
        DROP INDEX IF EXISTS idx_message_origins_conversation_key;
        CREATE INDEX IF NOT EXISTS idx_message_origins_session
            ON session_message_origins(session_id);
        CREATE INDEX IF NOT EXISTS idx_message_origins_conversation
            ON session_message_origins(conversation_id)
            WHERE conversation_id IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_message_origins_pending_session
            ON session_message_origins(session_id, write_started_at)
            WHERE confirmed_at IS NULL AND write_state IN ('writing','written','interrupted','partial');
        CREATE INDEX IF NOT EXISTS idx_message_origins_pending_conv
            ON session_message_origins(conversation_id, write_started_at)
            WHERE confirmed_at IS NULL AND conversation_id IS NOT NULL
              AND write_state IN ('writing','written','interrupted','partial');
        CREATE INDEX IF NOT EXISTS idx_message_origins_unconfirmed
            ON session_message_origins(write_started_at)
            WHERE confirmed_at IS NULL;
        CREATE INDEX IF NOT EXISTS idx_message_origins_writing
            ON session_message_origins(id)
            WHERE write_state = 'writing';
        CREATE UNIQUE INDEX IF NOT EXISTS idx_message_origins_unique_event
            ON session_message_origins(conversation_id, event_key)
            WHERE conversation_id IS NOT NULL AND event_key IS NOT NULL;",
    )?;

    // 既有資料庫平滑升級：補上可空欄位 sections_json，升級前的舊列保持 NULL（不反推分段）。
    // 寬鬆摘要欄位 loose 同樣可空：升級前的舊列只用一般摘要比對。
    let columns: Vec<String> = {
        let mut stmt = conn.prepare("PRAGMA table_info(session_message_origins)")?;
        let names = stmt.query_map([], |row| row.get::<_, String>(1))?;
        names.flatten().collect()
    };
    if !columns.iter().any(|name| name == "sections_json") {
        conn.execute(
            "ALTER TABLE session_message_origins ADD COLUMN sections_json TEXT",
            [],
        )?;
    }
    if !columns.iter().any(|name| name == "loose") {
        conn.execute(
            "ALTER TABLE session_message_origins ADD COLUMN loose TEXT",
            [],
        )?;
    }

    // 僅於首次升級執行一次回填；之後啟動直接跳過，避免重啟前後對未確認派工的標記不一致。
    let already_backfilled: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM settings WHERE key=?1)",
            [BACKFILL_KEY],
            |row| row.get(0),
        )
        .unwrap_or(false);
    if already_backfilled {
        return Ok(());
    }

    // 派工回填：在 Rust 比對 `digest(body)` 與 `a.digest`：
    // - `body` 缺失時無法判斷是否合併了前言，跳過讓頁面退回舊文字辨識；
    // - 摘要相等表示無前言，直接回填；
    // - 摘要不同表示合併了前言，帶上只含正文 `body` 的 `StoredPreface`，讀取時依事件文字切出前言與種類。
    let mut attempt_rows = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT a.id, a.session_id, a.conversation_id, a.queue_id, a.kind, a.digest,
                    COALESCE(a.write_started_at, a.queued_at), a.write_finished_at, a.written_at,
                    a.write_state, a.confirmed_at, a.event_at, a.event_key, a.body
             FROM team_task_attempts a
             WHERE a.conversation_id IS NOT NULL AND a.event_key IS NOT NULL AND a.confirmed_at IS NOT NULL",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Option<String>>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, u64>(6)?,
                row.get::<_, Option<u64>>(7)?,
                row.get::<_, Option<u64>>(8)?,
                row.get::<_, String>(9)?,
                row.get::<_, u64>(10)?,
                row.get::<_, Option<u64>>(11)?,
                row.get::<_, String>(12)?,
                row.get::<_, Option<String>>(13)?,
            ))
        })?;
        for row in rows {
            attempt_rows.push(row?);
        }
    }
    {
        let mut insert_stmt = conn.prepare(
            "INSERT OR IGNORE INTO session_message_origins (
                id, session_id, conversation_id, queue_id, source, kind, dispatch_kind,
                preface_json, digest, baseline, checkpoint, write_started_at, write_finished_at,
                written_at, write_state, confirmed_at, event_at, event_key
            ) VALUES (?1,?2,?3,?4,'tapcode','dispatch',?5,?6,?7,NULL,NULL,?8,?9,?10,?11,?12,?13,?14)",
        )?;
        let mut patch_stmt = conn.prepare(
            "UPDATE session_message_origins
                SET preface_json=?2, baseline=NULL, checkpoint=NULL
              WHERE id=?1 AND preface_json IS NULL",
        )?;
        for (
            att_id,
            session_id,
            conversation_id,
            queue_id,
            kind,
            att_digest,
            write_started_at,
            write_finished_at,
            written_at,
            write_state,
            confirmed_at,
            event_at,
            event_key,
            body,
        ) in attempt_rows
        {
            let Some(body) = body.filter(|b| !b.trim().is_empty()) else {
                continue;
            };
            let dispatch_kind = match kind.as_str() {
                "assign" | "steer" | "resume" | "retry" | "reassign" | "resend" => {
                    Some(kind.as_str())
                }
                _ => None,
            };
            let preface_json = if digest(&body) == att_digest || legacy_digest(&body) == att_digest
            {
                None
            } else {
                Some(serde_json::to_string(&StoredPreface {
                    kinds: Vec::new(),
                    preface: String::new(),
                    body,
                })?)
            };
            let row_id = format!("attempt:{att_id}");
            let inserted = insert_stmt.execute(params![
                row_id,
                session_id,
                conversation_id,
                queue_id,
                dispatch_kind,
                preface_json,
                att_digest,
                write_started_at,
                write_finished_at,
                written_at,
                write_state,
                confirmed_at,
                event_at,
                event_key,
            ])?;
            if inserted == 0 {
                if let Some(preface_json) = preface_json {
                    let _ = patch_stmt.execute(params![row_id, preface_json])?;
                }
            }
        }
    }
    conn.execute(
        "INSERT OR IGNORE INTO session_message_origins (
            id, session_id, conversation_id, queue_id, source, kind, dispatch_kind,
            preface_json, digest, baseline, checkpoint, write_started_at, write_finished_at,
            written_at, write_state, confirmed_at, event_at, event_key
        )
        SELECT
            'outbox:' || o.incident_id || ':' || o.delivery_no,
            COALESCE(o.leader_id, ''),
            o.conversation_id,
            o.queue_id,
            'tapcode',
            'watchdog',
            NULL,
            NULL,
            COALESCE(o.digest, ''),
            NULL,
            NULL,
            COALESCE(o.started_at, o.created_at),
            o.finished_at,
            o.written_at,
            'written',
            o.acknowledged_at,
            o.acknowledged_at,
            o.event_key
        FROM team_watchdog_outbox o
        WHERE o.conversation_id IS NOT NULL AND o.event_key IS NOT NULL AND o.acknowledged_at IS NOT NULL",
        [],
    )?;
    let _ = conn.execute(
        "INSERT OR REPLACE INTO settings (key, value) VALUES (?1, '1')",
        [BACKFILL_KEY],
    );
    Ok(())
}

/// 刪除已超過觀察窗仍未確認的列（走 `idx_message_origins_unconfirmed` 索引定位）。
pub(crate) fn prune_expired_conn(conn: &Connection, at: u64) -> Result<usize> {
    let cutoff = at.saturating_sub(PICKUP_WINDOW_MS);
    let deleted = conn.execute(
        "DELETE FROM session_message_origins
          WHERE confirmed_at IS NULL AND write_started_at < ?1",
        [cutoff],
    )?;
    Ok(deleted)
}

/// 後端啟動時把前一次中斷在途的 `writing` 改為 `interrupted`、清理過期未確認列，並重置記憶體快取。
pub(crate) fn recover(store: &Store) -> Result<()> {
    {
        let db = store.0.lock().unwrap();
        let updated = db.execute(
            "UPDATE session_message_origins SET write_state='interrupted' WHERE write_state='writing'",
            [],
        )?;
        let pruned = prune_expired_conn(&db, now())?;
        if updated > 0 || pruned > 0 {
            bump_revision(store);
        }
    }
    *store.6.lock().unwrap() = None;
    Ok(())
}

/// 正規化文字摘要（與 `teams/attempts::digest` 完全相同，已含 `transcript::unescape_pasted_content_tag`）。
pub(crate) fn digest(text: &str) -> String {
    attempts::digest(text)
}

/// 舊版資料庫回填專用摘要（不含 `unescape_pasted_content_tag`），避免正文含 `<\pasted_content` 的舊派工被誤判成帶前言。
fn legacy_digest(text: &str) -> String {
    let text = crate::uploads::strip_images(text)
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace('\u{FFFC}', "");
    let mut hash = Sha256::new();
    for word in text.split_whitespace() {
        hash.update(word.as_bytes());
        hash.update([0]);
    }
    format!("{:x}", hash.finalize())
}

/// 計算使用者事件的唯一鍵（與 `teams/attempts.rs` 一致）：有非空 `uuid` 用 `user:<uuid>`，否則用 `user:<at>:<offset>`。
pub(crate) fn event_key(
    uuid: Option<&str>,
    at: Option<u64>,
    offset: Option<u64>,
) -> Option<String> {
    if let Some(id) = uuid.filter(|id| !id.is_empty()) {
        return Some(format!("user:{id}"));
    }
    Some(format!("user:{}:{}", at?, offset?))
}

/// 檢查對話紀錄中的文字是否與送出時的摘要吻合：支援換行變空白、上傳圖片路徑剝除與 `<pasted_content>` 跳脫正規化
/// （外層 `<pasted_content id="…">` 包裝已由外掛解析器照 2.1.347 規則統一剝除，核心不再維護第二套剝包裝規則）。
pub(crate) fn text_matches_digest(event_text: &str, wanted: &str) -> bool {
    digest(event_text) == wanted
}

fn mark_pending(store: &Store, session: &str) {
    let mut cache = store.6.lock().unwrap();
    if let Some(set) = cache.as_mut() {
        set.insert(session.to_string());
    }
}

fn ensure_pending_loaded(store: &Store, at: u64) -> HashSet<String> {
    let mut cache = store.6.lock().unwrap();
    if let Some(set) = cache.as_ref() {
        return set.clone();
    }
    let cutoff = at.saturating_sub(PICKUP_WINDOW_MS);
    let loaded = (|| -> Result<HashSet<String>> {
        let db = store.0.lock().unwrap();
        let mut stmt = db.prepare_cached(
            "SELECT DISTINCT session_id FROM session_message_origins
             WHERE confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at >= ?1",
        )?;
        let rows = stmt.query_map([cutoff], |row| row.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<HashSet<_>>>()?)
    })()
    .unwrap_or_default();
    *cache = Some(loaded.clone());
    loaded
}

/// 快速檢查這個會話（或對話）目前是否可能有待配對的送出記錄（無待配對時不查資料庫）。
pub(crate) fn session_has_pending(store: &Store, session: &str, at: u64) -> bool {
    let cache = store.6.lock().unwrap();
    if let Some(set) = cache.as_ref() {
        return set.contains(session);
    }
    drop(cache);
    ensure_pending_loaded(store, at).contains(session)
}

/// 在持有 `store.6` 快取鎖的情況下確認是否已無有效待配對列，並同步清理過期／失敗未確認列與快取項目。
/// 鎖順序固定為 `store.6` 在前、`store.0` 在後（與 `ensure_pending_loaded` 一致），避免與 `begin_raw` 競態漏標。
pub(crate) fn maybe_clear_pending(store: &Store, session: &str, at: u64) {
    let mut cache = store.6.lock().unwrap();
    let Some(set) = cache.as_mut() else {
        return;
    };
    let cutoff = at.saturating_sub(PICKUP_WINDOW_MS);
    let db = store.0.lock().unwrap();
    let still_pending = db
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM session_message_origins
             WHERE session_id=?1 AND confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at>=?2)",
            params![session, cutoff],
            |row| row.get::<_, bool>(0),
        )
        .unwrap_or(true);
    if !still_pending {
        // 該會話已無有效待配對列：順手清除其已過期或寫入失敗的未確認列，避免表隨時間增長。
        let deleted = db
            .execute(
                "DELETE FROM session_message_origins
                  WHERE session_id=?1 AND confirmed_at IS NULL
                    AND (write_started_at<?2 OR write_state='failed')",
                params![session, cutoff],
            )
            .unwrap_or(0);
        if deleted > 0 {
            bump_revision(store);
        }
        set.remove(session);
    }
}

/// 寫入 CLI 前呼叫（於輸入鎖內）：記錄本次排隊訊息的寫前游標、摘要與來源中繼資料。
pub(crate) fn begin_queued(
    sessions: &Manager,
    store: &Store,
    runtime: &Runtime,
    session: &str,
    item: &Queued,
) -> Result<String> {
    let meta = QueuedOrigin::from_queued(item);
    begin_with_runtime(
        sessions,
        store,
        runtime,
        session,
        Some(item.id.as_str()),
        &item.text,
        &meta,
    )
}

/// 頁面直接送出（WebSocket `submit` 且 `enter == true`）寫入 CLI 前呼叫。
pub(crate) fn begin_direct(
    sessions: &Manager,
    store: &Store,
    runtime: &Runtime,
    session: &str,
    text: &str,
    meta: &QueuedOrigin,
) -> Result<String> {
    begin_with_runtime(sessions, store, runtime, session, None, text, meta)
}

fn begin_with_runtime(
    sessions: &Manager,
    store: &Store,
    runtime: &Runtime,
    session: &str,
    queue_id: Option<&str>,
    text: &str,
    meta: &QueuedOrigin,
) -> Result<String> {
    let (conversation, baseline) = replies::before_write(sessions, store, runtime);
    begin_raw(
        store,
        session,
        conversation.as_deref(),
        queue_id,
        text,
        meta,
        baseline,
        now(),
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn begin_raw(
    store: &Store,
    session: &str,
    conversation: Option<&str>,
    queue_id: Option<&str>,
    text: &str,
    meta: &QueuedOrigin,
    baseline: Option<attempts::Cursor>,
    at: u64,
) -> Result<String> {
    let id = Uuid::new_v4().to_string();
    let baseline_json = baseline
        .map(|cursor| serde_json::to_string(&cursor))
        .transpose()?;
    let preface_json = meta
        .preface
        .as_ref()
        .map(serde_json::to_string)
        .transpose()?;
    let sections_json = meta
        .sections
        .as_ref()
        .map(serde_json::to_string)
        .transpose()?;
    {
        let db = store.0.lock().unwrap();
        db.execute(
            "INSERT INTO session_message_origins (
                id, session_id, conversation_id, queue_id, source, kind, dispatch_kind,
                preface_json, sections_json, digest, loose, baseline, checkpoint, write_started_at, write_state
            ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?13,?11,?11,?12,'writing')",
            params![
                id,
                session,
                conversation,
                queue_id,
                meta.source.as_str(),
                meta.kind.map(TapCodeKind::as_str),
                meta.dispatch_kind.as_deref(),
                preface_json,
                sections_json,
                digest(text),
                baseline_json,
                at,
                attempts::loose_digest(text),
            ],
        )?;
        bump_revision(store);
    }
    mark_pending(store, session);
    Ok(id)
}

/// 寫入 CLI 完成或失敗後更新狀態；不影響已搶先在寫入途中配對成功的 `event_key`。
pub(crate) fn finish(
    store: &Store,
    id: &str,
    at: u64,
    failure: Option<&SendFailure>,
) -> Result<()> {
    let state = match failure {
        None => "written",
        Some(failure) if failure.partial => "partial",
        Some(_) => "failed",
    };
    let db = store.0.lock().unwrap();
    let updated = db.execute(
        "UPDATE session_message_origins
         SET write_state=?2, write_finished_at=?3,
             written_at=CASE WHEN ?2='written' THEN ?3 ELSE written_at END
         WHERE id=?1 AND write_state='writing'",
        params![id, state, at],
    )?;
    if updated > 0 {
        bump_revision(store);
    }
    Ok(())
}

struct PendingRow {
    rowid: i64,
    id: String,
    session_id: String,
    digest: String,
    loose: Option<String>,
    started: u64,
    cursor: Option<attempts::Cursor>,
    anchored: bool,
}

struct MatchedEvent {
    key: String,
    at: u64,
}

/// 這一筆送出記錄要找的文字：一般摘要，與字數夠多時的寬鬆摘要。
struct Wanted<'a> {
    digest: &'a str,
    loose: Option<&'a str>,
}

/// 先找一般摘要相符的事件；一則都沒有時才改用寬鬆摘要（CLI 改寫了標點、跳脫或看不見的字元），
/// 回傳的第二欄表示是否用了寬鬆摘要（歧義檢查要照同一種摘要比對其他待配對記錄）。
fn find_matches(
    events: &[(u64, Event)],
    wanted: &Wanted<'_>,
    started: u64,
    anchored: bool,
) -> (Vec<MatchedEvent>, bool) {
    let exact = find_matches_by(events, started, anchored, |text| {
        text_matches_digest(text, wanted.digest)
    });
    if !exact.is_empty() {
        return (exact, false);
    }
    let Some(loose) = wanted.loose else {
        return (exact, false);
    };
    let found = find_matches_by(events, started, anchored, |text| {
        attempts::loose_digest(text).as_deref() == Some(loose)
    });
    (found, true)
}

fn find_matches_by(
    events: &[(u64, Event)],
    started: u64,
    anchored: bool,
    matches: impl Fn(&str) -> bool,
) -> Vec<MatchedEvent> {
    let mut found: Vec<MatchedEvent> = Vec::new();
    for (offset, event) in events {
        let (uuid, at, text) = match event {
            Event::User { uuid, at, text, .. } | Event::Queued { uuid, at, text, .. } => {
                (uuid.as_deref(), *at, text.as_str())
            }
            _ => continue,
        };
        let Some(at) = at.filter(|at| {
            let earliest = if anchored && at % 1_000 == 0 {
                started / 1_000 * 1_000
            } else {
                started
            };
            *at >= earliest
        }) else {
            continue;
        };
        if !matches(text) {
            continue;
        }
        let Some(key) = event_key(uuid, Some(at), Some(*offset)) else {
            continue;
        };
        if found.iter().any(|old| old.key == key && old.at == at) {
            continue;
        }
        found.push(MatchedEvent { key, at });
    }
    found
}

/// 依精準部分索引查詢指定會話與對話的未確認待配對列，合併去重後依 `(write_started_at, rowid)` 排序。
fn load_pending_rows(
    db: &Connection,
    session: &str,
    conversation: &str,
    cutoff: u64,
) -> Result<Vec<PendingRow>> {
    type RawPending = (
        i64,
        String,
        String,
        String,
        u64,
        Option<String>,
        bool,
        Option<String>,
    );
    let map_row = |row: &rusqlite::Row<'_>| -> rusqlite::Result<RawPending> {
        Ok((
            row.get::<_, i64>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, u64>(4)?,
            row.get::<_, Option<String>>(5)?,
            row.get::<_, bool>(6)?,
            row.get::<_, Option<String>>(7)?,
        ))
    };
    let mut seen = HashSet::new();
    let mut raw_rows: Vec<RawPending> = Vec::new();
    {
        // 支路 1：走 `idx_message_origins_pending_session(session_id, write_started_at)` 精準定位。
        let mut stmt = db.prepare_cached(
            "SELECT rowid, id, session_id, digest, write_started_at, checkpoint, baseline IS NOT NULL, loose
             FROM session_message_origins
             WHERE session_id=?1
               AND (conversation_id IS NULL OR conversation_id=?2)
               AND confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at>=?3",
        )?;
        for row in stmt.query_map(params![session, conversation, cutoff], map_row)? {
            let row = row?;
            if seen.insert(row.1.clone()) {
                raw_rows.push(row);
            }
        }
    }
    {
        // 支路 2：走 `idx_message_origins_pending_conv(conversation_id, write_started_at)` 精準定位。
        let mut stmt = db.prepare_cached(
            "SELECT rowid, id, session_id, digest, write_started_at, checkpoint, baseline IS NOT NULL, loose
             FROM session_message_origins
             WHERE conversation_id IS NOT NULL
               AND conversation_id=?1
               AND confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at>=?2",
        )?;
        for row in stmt.query_map(params![conversation, cutoff], map_row)? {
            let row = row?;
            if seen.insert(row.1.clone()) {
                raw_rows.push(row);
            }
        }
    }
    raw_rows.sort_by_key(|row| (row.4, row.0));
    raw_rows
        .into_iter()
        .map(
            |(rowid, id, session_id, digest, started, cursor, anchored, loose)| {
                Ok(PendingRow {
                    rowid,
                    id,
                    session_id,
                    digest,
                    loose,
                    started,
                    cursor: cursor.as_deref().map(serde_json::from_str).transpose()?,
                    anchored,
                })
            },
        )
        .collect()
}

/// 掃描紀錄檔中新增的使用者事件，將待配對的來源記錄與 `event_key` 綁定並持久保存。
pub(crate) fn observe(
    store: &Store,
    session: &str,
    conversation: &str,
    path: &Path,
    at: u64,
    parser: impl Fn() -> Box<dyn transcript::LineParser>,
) -> Result<bool> {
    let cutoff = at.saturating_sub(PICKUP_WINDOW_MS);
    let rows = {
        let db = store.0.lock().unwrap();
        let rows = load_pending_rows(&db, session, conversation, cutoff)?;
        if rows.is_empty() {
            drop(db);
            maybe_clear_pending(store, session, at);
            return Ok(false);
        }
        rows
    };

    let mut changed = false;
    for pending in rows {
        let _ = pending.rowid;
        let Some((mut cursor, reset, events)) =
            replies::pickup_page(path, pending.cursor.clone(), &parser)?
        else {
            continue;
        };
        let mut first_input_probe = false;
        let wanted = Wanted {
            digest: &pending.digest,
            loose: pending.loose.as_deref(),
        };
        let (matches, loosely) = match cursor.first_input_checked {
            Some(true) => (Vec::new(), false),
            Some(false) => {
                if reset {
                    cursor.first_input_checked = Some(true);
                    (Vec::new(), false)
                } else if let Some(index) = events
                    .iter()
                    .position(|(_, ev)| matches!(ev, Event::User { .. } | Event::Queued { .. }))
                {
                    cursor.first_input_checked = Some(true);
                    first_input_probe = true;
                    find_matches(&events[index..=index], &wanted, pending.started, true)
                } else {
                    (Vec::new(), false)
                }
            }
            None => find_matches(&events, &wanted, pending.started, pending.anchored),
        };

        let mut db = store.0.lock().unwrap();
        let tx = db.transaction()?;
        // 僅針對本批候選鍵走唯一索引剔除已被認領的事件，不掃描整個對話歷史。
        let mut unclaimed: Vec<MatchedEvent> = Vec::with_capacity(matches.len());
        if !matches.is_empty() {
            let mut key_stmt = tx.prepare_cached(
                "SELECT EXISTS(SELECT 1 FROM session_message_origins
                 WHERE conversation_id IS NOT NULL AND conversation_id=?1
                   AND event_key IS NOT NULL AND event_key=?2)",
            )?;
            for candidate in matches {
                let taken: bool =
                    key_stmt.query_row(params![conversation, candidate.key], |row| row.get(0))?;
                if !taken {
                    unclaimed.push(candidate);
                }
            }
        }
        // 對齊 `attempts::match_evidence`：同一視窗內出現兩則以上相符事件，或觀察窗內存在任何另一筆
        // 未確認、同摘要的待配對記錄（無論來源或前言是否相同）時，一律視為歧義並拒絕猜測；
        // 用寬鬆摘要找到的，照寬鬆摘要找同樣的其他記錄。
        let matched = if unclaimed.len() == 1 {
            let first = unclaimed.pop().unwrap();
            let latest = if first.at % 1_000 == 0 {
                first.at.saturating_add(999)
            } else {
                first.at
            };
            let ambiguous: bool = tx.query_row(
                "SELECT EXISTS(
                    SELECT 1 FROM session_message_origins other
                     WHERE other.session_id=?2
                       AND (other.conversation_id IS NULL OR other.conversation_id=?3)
                       AND other.confirmed_at IS NULL
                       AND other.write_state IN ('writing','written','interrupted','partial')
                       AND other.write_started_at>=?6
                       AND other.write_started_at<=?5
                       AND other.id!=?1
                       AND (other.digest=?4 OR (?7 IS NOT NULL AND other.loose=?7))
                 ) OR EXISTS(
                    SELECT 1 FROM session_message_origins other
                     WHERE other.conversation_id IS NOT NULL
                       AND other.conversation_id=?3
                       AND other.confirmed_at IS NULL
                       AND other.write_state IN ('writing','written','interrupted','partial')
                       AND other.write_started_at>=?6
                       AND other.write_started_at<=?5
                       AND other.id!=?1
                       AND (other.digest=?4 OR (?7 IS NOT NULL AND other.loose=?7))
                 )",
                params![
                    pending.id,
                    pending.session_id,
                    conversation,
                    pending.digest,
                    latest,
                    cutoff,
                    if loosely {
                        pending.loose.as_deref()
                    } else {
                        None
                    },
                ],
                |row| row.get(0),
            )?;
            (!ambiguous).then_some(first)
        } else {
            None
        };

        if first_input_probe && matched.is_some() {
            cursor.first_input_checked = None;
        }

        let prev_cursor = pending
            .cursor
            .map(|cursor| serde_json::to_string(&cursor))
            .transpose()?;
        let saved = if let Some(matched_ref) = &matched {
            // 確認成功後清空不再使用的 `baseline` 與 `checkpoint` JSON，避免佔用資料庫空間。
            tx.execute(
                "UPDATE session_message_origins
                 SET baseline=NULL,
                     checkpoint=NULL,
                     conversation_id=?2,
                     confirmed_at=?3,
                     event_at=?4,
                     event_key=?5
                 WHERE id=?1 AND checkpoint IS ?6 AND confirmed_at IS NULL
                   AND write_state IN ('writing','written','interrupted','partial')",
                params![
                    pending.id,
                    conversation,
                    at,
                    matched_ref.at,
                    matched_ref.key.as_str(),
                    prev_cursor,
                ],
            )?
        } else {
            tx.execute(
                "UPDATE session_message_origins
                 SET checkpoint=?2,
                     conversation_id=?3
                 WHERE id=?1 AND checkpoint IS ?4 AND confirmed_at IS NULL
                   AND write_state IN ('writing','written','interrupted','partial')",
                params![
                    pending.id,
                    serde_json::to_string(&cursor)?,
                    conversation,
                    prev_cursor,
                ],
            )?
        };
        tx.commit()?;
        if saved > 0 {
            bump_revision(store);
            if matched.is_some() {
                changed = true;
            }
        }
    }
    maybe_clear_pending(store, session, at);
    Ok(changed)
}

/// 供 `queue::flush` 背景呼叫：只對有待配對記錄的執行中會話解析紀錄檔並更新配對。
pub(crate) fn observe_runtime(sessions: &Manager, store: &Store, runtime: &Runtime, at: u64) {
    let info = runtime.info.lock().unwrap().clone();
    if !session_has_pending(store, &info.id, at) {
        return;
    }
    let Some(harness) = sessions.native.harness(&info.agent) else {
        return;
    };
    let status = sessions.statusline(&info.id);
    let live = runtime
        .pid
        .and_then(|pid| harness.live(pid, info.created_at))
        .or_else(|| {
            status
                .as_ref()
                .and_then(|value| harness.statusline_live(value, info.created_at))
        });
    let conversation = live
        .as_ref()
        .and_then(|live| live.conversation.clone())
        .or(info.agent_session_id.clone());
    let Some(conversation) = conversation else {
        return;
    };
    let projects = store.projects().unwrap_or_default();
    let cwd = crate::worktree::cli_dir(&info, &projects);
    let Some(path) = live
        .and_then(|live| live.path)
        .or_else(|| harness.find(&conversation, cwd.as_deref()))
    else {
        return;
    };
    if let Err(error) = observe(store, &info.id, &conversation, &path, at, || {
        harness.parser(cwd.clone())
    }) {
        crate::log_warn!("无法核对消息来源记录：{error:#}");
    }
}

/// 資料庫中已確認的來源記錄（尚未針對特定 `event.text` 計算 `bodyStart` 與 `sections` 範圍）。
#[derive(Debug, Clone)]
pub(crate) struct ConfirmedOrigin {
    pub id: Option<String>,
    pub source: OriginSource,
    pub kind: Option<TapCodeKind>,
    pub dispatch_kind: Option<String>,
    pub preface: Option<StoredPreface>,
    pub sections: Option<StoredSections>,
}

/// 收集一頁事件內所有 `Event::User`／`Event::Queued` 的去重 `event_key`。
pub(crate) fn page_event_keys(page: &transcript::Page) -> Vec<String> {
    let mut keys = Vec::new();
    let mut seen = HashSet::new();
    for (index, event) in page.events.iter().enumerate() {
        let offset = page.offsets.get(index).copied().flatten();
        match event {
            Event::User { uuid, at, .. } | Event::Queued { uuid, at, .. } => {
                if let Some(key) = event_key(uuid.as_deref(), *at, offset) {
                    if seen.insert(key.clone()) {
                        keys.push(key);
                    }
                }
            }
            _ => {}
        }
    }
    keys
}

/// 僅查詢本頁所需的 `event_key` 已確認來源標記（走唯一索引分塊定位，持鎖只取原始列與當下修訂號，鎖外解析 JSON）。
fn load_confirmed_for_keys_with_rev(
    store: &Store,
    conversation: &str,
    keys: &[String],
) -> (u64, HashMap<String, ConfirmedOrigin>) {
    if keys.is_empty() {
        return (revision(store), HashMap::new());
    }
    let mut raw_rows: Vec<RawConfirmed> = Vec::new();
    let rev = {
        let db = store.0.lock().unwrap();
        #[cfg(test)]
        store
            .9
            .db_queries
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let rev = revision(store);
        for chunk in keys.chunks(KEY_QUERY_CHUNK) {
            let mut sql = String::from(
                "SELECT event_key, source, kind, dispatch_kind, preface_json, sections_json, id
                 FROM session_message_origins
                 WHERE conversation_id IS NOT NULL AND conversation_id=?1
                   AND event_key IS NOT NULL AND event_key IN (",
            );
            for i in 0..chunk.len() {
                if i > 0 {
                    sql.push(',');
                }
                sql.push('?');
                sql.push_str(&(i + 2).to_string());
            }
            sql.push(')');
            let Ok(mut stmt) = db.prepare(&sql) else {
                continue;
            };
            let mut param_values: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
            let conv_owned = conversation;
            param_values.push(&conv_owned);
            for key in chunk {
                param_values.push(key);
            }
            let Ok(rows) = stmt.query_map(rusqlite::params_from_iter(param_values), |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                    row.get::<_, Option<String>>(4)?,
                    row.get::<_, Option<String>>(5)?,
                    row.get::<_, String>(6)?,
                ))
            }) else {
                continue;
            };
            for row in rows.flatten() {
                raw_rows.push(row);
            }
        }
        rev
    };
    (rev, parse_confirmed_rows(raw_rows))
}

/// 僅查詢本頁所需的 `event_key` 已確認來源標記（走唯一索引分塊定位，持鎖只取原始列，鎖外解析 JSON）。
#[cfg(test)]
pub(crate) fn load_confirmed_for_keys(
    store: &Store,
    conversation: &str,
    keys: &[String],
) -> HashMap<String, ConfirmedOrigin> {
    load_confirmed_for_keys_with_rev(store, conversation, keys).1
}

/// 已確認列的原始欄位：event_key、source、kind、dispatch_kind、preface_json、sections_json、id。
type RawConfirmed = (
    String,
    String,
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
    String,
);

fn parse_confirmed_rows(raw_rows: Vec<RawConfirmed>) -> HashMap<String, ConfirmedOrigin> {
    let mut map = HashMap::with_capacity(raw_rows.len());
    for (key, source_raw, kind_raw, dispatch_kind, preface_json, sections_json, id) in raw_rows {
        let Some(source) = OriginSource::parse(&source_raw) else {
            continue;
        };
        let kind = kind_raw.as_deref().and_then(TapCodeKind::parse);
        let preface = preface_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<StoredPreface>(raw).ok());
        let sections = sections_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<StoredSections>(raw).ok());
        map.insert(
            key,
            ConfirmedOrigin {
                // 只有使用者從頁面送出的需要：頁面照它收起「已发送」的暫時氣泡。
                id: (source == OriginSource::User).then_some(id),
                source,
                kind,
                dispatch_kind,
                preface,
                sections,
            },
        );
    }
    map
}

/// 讀取指定對話所有已確認的來源標記（僅供測試檢查整份對話使用；正式讀取一律用 `load_confirmed_for_keys`）。
#[cfg(test)]
pub(crate) fn load_confirmed(
    store: &Store,
    conversation: &str,
) -> HashMap<String, ConfirmedOrigin> {
    let raw_rows = {
        let db = store.0.lock().unwrap();
        let Ok(mut stmt) = db.prepare_cached(
            "SELECT event_key, source, kind, dispatch_kind, preface_json, sections_json, id
             FROM session_message_origins
             WHERE conversation_id IS NOT NULL AND conversation_id=?1 AND event_key IS NOT NULL",
        ) else {
            return HashMap::new();
        };
        let Ok(rows) = stmt.query_map([conversation], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, Option<String>>(3)?,
                row.get::<_, Option<String>>(4)?,
                row.get::<_, Option<String>>(5)?,
                row.get::<_, String>(6)?,
            ))
        }) else {
            return HashMap::new();
        };
        rows.flatten().collect::<Vec<_>>()
    };
    parse_confirmed_rows(raw_rows)
}

/// 查詢資料庫中某條記錄的已確認來源（供測試使用）。
#[cfg(test)]
pub(crate) fn confirmed_for_key(
    store: &Store,
    conversation: &str,
    key: &str,
) -> Option<ConfirmedOrigin> {
    load_confirmed_for_keys(store, conversation, &[key.to_string()]).remove(key)
}

/// 清除已儲存文字中與對話解析器一致的上傳圖片路徑。
fn clean_body(body: &str) -> String {
    if crate::uploads::image_paths(body).is_empty() {
        body.to_string()
    } else {
        crate::uploads::strip_images(body).trim().to_string()
    }
}

/// 將附帶前言的非空白詞段對齊到實際對話紀錄文字 `event_text`，找出正文在 `event_text` 中的
/// UTF-16 碼元起始位置；能容忍換行變空白與 `<pasted_content>` 跳脫正規化（外層包裝已由外掛解析器剝除）。
pub(crate) fn align_body_start_utf16(preface: &str, event_text: &str) -> Option<usize> {
    let cleaned_preface = crate::uploads::strip_images(preface)
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace('\u{FFFC}', "");
    let cleaned_preface = crate::transcript::unescape_pasted_content_tag(&cleaned_preface);
    let expected: Vec<&str> = cleaned_preface.split_whitespace().collect();
    if expected.is_empty() {
        return None;
    }
    let mut pos = 0usize;
    let bytes = event_text.as_bytes();
    for token in expected {
        while let Some(ch) = event_text[pos..].chars().next() {
            if ch.is_whitespace() {
                pos += ch.len_utf8();
            } else {
                break;
            }
        }
        if pos >= bytes.len() {
            return None;
        }
        let token_start = pos;
        while let Some(ch) = event_text[pos..].chars().next() {
            if ch.is_whitespace() {
                break;
            }
            pos += ch.len_utf8();
        }
        let actual = &event_text[token_start..pos];
        if actual != token
            && crate::transcript::unescape_pasted_content_tag(actual).as_ref() != token
        {
            return None;
        }
    }
    // 前言最後一個詞段結束後，跳過中間空白即為正文起點。
    while let Some(ch) = event_text[pos..].chars().next() {
        if ch.is_whitespace() {
            pos += ch.len_utf8();
        } else {
            break;
        }
    }
    Some(event_text[..pos].encode_utf16().count())
}

/// 從前言文字中按出現順序辨識已知的前言種類（供舊派工回填記錄推斷 `kinds`，同時兼容舊版 `【Tap-Code …】` 與新版無產品名標頭）。
fn detect_preface_kinds(preface_slice: &str) -> Vec<PrefaceKind> {
    use crate::teams::headers;
    const MARKERS: &[(&str, PrefaceKind)] = &[
        ("【Tap-Code 团队说明】", PrefaceKind::Briefing),
        ("【Tap-Code 團隊說明】", PrefaceKind::Briefing),
        (headers::BRIEFING, PrefaceKind::Briefing),
        ("【團隊說明】", PrefaceKind::Briefing),
        ("【Tap-Code 角色说明已更新】", PrefaceKind::RoleUpdate),
        ("【Tap-Code 角色說明已更新】", PrefaceKind::RoleUpdate),
        (headers::ROLE_UPDATED, PrefaceKind::RoleUpdate),
        ("【角色說明已更新】", PrefaceKind::RoleUpdate),
        ("【Tap-Code 角色说明】", PrefaceKind::Role),
        ("【Tap-Code 角色說明】", PrefaceKind::Role),
        (headers::ROLE, PrefaceKind::Role),
        ("【角色說明】", PrefaceKind::Role),
        ("【Tap-Code 团队规则已更新】", PrefaceKind::RulesUpdate),
        ("【Tap-Code 團隊規則已更新】", PrefaceKind::RulesUpdate),
        (headers::RULES_UPDATED, PrefaceKind::RulesUpdate),
        ("【團隊規則已更新】", PrefaceKind::RulesUpdate),
        ("【Tap-Code 团队规则】", PrefaceKind::Rules),
        ("【Tap-Code 團隊規則】", PrefaceKind::Rules),
        (headers::RULES, PrefaceKind::Rules),
        ("【團隊規則】", PrefaceKind::Rules),
        ("【Tap-Code 团队通知】", PrefaceKind::Notice),
        ("【Tap-Code 團隊通知】", PrefaceKind::Notice),
        (headers::NOTICE, PrefaceKind::Notice),
        ("【團隊通知】", PrefaceKind::Notice),
    ];
    let mut found: Vec<(usize, PrefaceKind)> = Vec::new();
    for &(marker, kind) in MARKERS {
        if let Some(pos) = preface_slice.find(marker) {
            found.push((pos, kind));
        }
    }
    found.sort_by_key(|(pos, _)| *pos);
    let mut kinds = Vec::with_capacity(found.len());
    for (_, kind) in found {
        if !kinds.contains(&kind) {
            kinds.push(kind);
        }
    }
    kinds
}

/// 舊派工回填僅保留正文 `body`、沒有前言原文時，從 `event_text` 尾端以詞段對齊正文起點，
/// 再從前方切片辨識前言種類並計算 UTF-16 `bodyStart`。
/// 若 `byte_start == 0`（正文直接從頭開始，實際無前言），回傳 `None` 以避免輸出空前言區塊。
fn align_backfilled_preface(
    body: &str,
    event_text: &str,
) -> Option<(Vec<PrefaceKind>, Option<usize>)> {
    let cleaned_body = crate::uploads::strip_images(body)
        .replace("\x1b[200~", "")
        .replace("\x1b[201~", "")
        .replace('\u{FFFC}', "");
    let cleaned_body = crate::transcript::unescape_pasted_content_tag(&cleaned_body);
    let expected: Vec<&str> = cleaned_body.split_whitespace().collect();
    if expected.is_empty() {
        let kinds = detect_preface_kinds(event_text);
        return (!kinds.is_empty()).then_some((kinds, None));
    }
    let effective = event_text.trim_end();
    let mut tokens: Vec<(usize, &str)> = Vec::new();
    let mut pos = 0usize;
    let bytes = effective.as_bytes();
    while pos < bytes.len() {
        while let Some(ch) = effective[pos..].chars().next() {
            if ch.is_whitespace() {
                pos += ch.len_utf8();
            } else {
                break;
            }
        }
        if pos >= bytes.len() {
            break;
        }
        let start = pos;
        while let Some(ch) = effective[pos..].chars().next() {
            if ch.is_whitespace() {
                break;
            }
            pos += ch.len_utf8();
        }
        tokens.push((start, &effective[start..pos]));
    }
    if tokens.len() < expected.len() {
        return Some((detect_preface_kinds(event_text), None));
    }
    let tail_tokens = &tokens[tokens.len() - expected.len()..];
    let matched = tail_tokens
        .iter()
        .zip(expected.iter())
        .all(|((_, actual), exp)| {
            *actual == *exp
                || crate::transcript::unescape_pasted_content_tag(actual).as_ref() == *exp
        });
    if !matched {
        return Some((detect_preface_kinds(event_text), None));
    }
    let byte_start = tail_tokens[0].0;
    if event_text[..byte_start].trim().is_empty() {
        // 正文就在開頭、前面沒有任何前言文字：不輸出空的前言區塊。
        return None;
    }
    let kinds = detect_preface_kinds(&event_text[..byte_start]);
    let body_start = Some(event_text[..byte_start].encode_utf16().count());
    Some((kinds, body_start))
}

const PREFACE_SEPARATORS: &[&str] = &[
    "以下是用户的消息：",
    "以下是用戶的消息：",
    "以下是本次的消息：",
];

fn skip_ws(text: &str, mut pos: usize) -> usize {
    while let Some(ch) = text[pos..].chars().next() {
        if ch.is_whitespace() {
            pos += ch.len_utf8();
        } else {
            break;
        }
    }
    pos
}

/// 在 `event_text[from_byte..]` 上依空白分詞順序比對單段內容，回傳該段在 `event_text` 中的
/// `(byte_start, byte_end)`。最後一個詞段在 `allow_adjacent_end == true` 時允許緊鄰下一段開頭
/// （例如拆段續段 `【附加内容（续）】【角色说明】...`）。
fn match_section_tokens_at(
    expected: &[&str],
    event_text: &str,
    from_byte: usize,
    allow_adjacent_end: bool,
) -> Option<(usize, usize)> {
    if expected.is_empty() {
        return None;
    }
    let span_start = skip_ws(event_text, from_byte);
    if span_start >= event_text.len() {
        return None;
    }
    let mut pos = span_start;
    for (idx, &exp) in expected.iter().enumerate() {
        if idx > 0 {
            let next_pos = skip_ws(event_text, pos);
            if next_pos == pos || next_pos >= event_text.len() {
                return None;
            }
            pos = next_pos;
        }
        let is_last = idx + 1 == expected.len();
        let rest = &event_text[pos..];
        if rest.starts_with(exp) {
            let candidate_end = pos + exp.len();
            let boundary_ok = (is_last && allow_adjacent_end)
                || candidate_end == event_text.len()
                || event_text[candidate_end..]
                    .chars()
                    .next()
                    .is_some_and(char::is_whitespace);
            if boundary_ok {
                pos = candidate_end;
                continue;
            }
        }
        // 回退至完整詞段讀取，容忍 `<pasted_content>` 跳脫正規化差異。
        let mut tok_end = pos;
        while let Some(ch) = event_text[tok_end..].chars().next() {
            if ch.is_whitespace() {
                break;
            }
            tok_end += ch.len_utf8();
        }
        let actual = &event_text[pos..tok_end];
        let unescaped = crate::transcript::unescape_pasted_content_tag(actual);
        if unescaped.as_ref() == exp {
            pos = tok_end;
            continue;
        }
        return None;
    }
    Some((span_start, pos))
}

/// 跳過位於前言與正文之間的固定分隔行（`以下是用户的消息：`／`以下是本次的消息：`）。
fn skip_known_separator(event_text: &str, from_byte: usize) -> Option<usize> {
    let start = skip_ws(event_text, from_byte);
    let rest = &event_text[start..];
    for &sep in PREFACE_SEPARATORS {
        if let Some(after) = rest.strip_prefix(sep) {
            if after.is_empty() || after.chars().next().is_some_and(char::is_whitespace) {
                return Some(start + sep.len());
            }
        }
    }
    None
}

/// 將送出時記錄的 [`StoredSections`] 逐段對齊到實際對話紀錄文字 `event_text`，產出 UTF-16 碼元半開區間。
/// 任一段無法對齊、或 `Tapcode` 訊息尾端殘留未涵蓋文字時回傳 `None`（保守省略，不輸出錯位區間）。
pub(crate) fn align_sections_utf16(
    source: OriginSource,
    stored: &StoredSections,
    event_text: &str,
) -> Option<Vec<MessageSection>> {
    match stored {
        StoredSections::Whole(kind) => {
            if event_text.trim().is_empty() {
                return None;
            }
            let end = event_text.encode_utf16().count();
            (end > 0).then(|| {
                vec![MessageSection {
                    kind: *kind,
                    start: 0,
                    end,
                }]
            })
        }
        StoredSections::Parts(parts) => {
            if parts.is_empty() || event_text.trim().is_empty() {
                return None;
            }
            let mut out = Vec::with_capacity(parts.len());
            let mut cursor_byte = 0usize;
            for (index, part) in parts.iter().enumerate() {
                let cleaned = crate::uploads::strip_images(&part.text)
                    .replace("\x1b[200~", "")
                    .replace("\x1b[201~", "")
                    .replace('\u{FFFC}', "");
                let cleaned = crate::transcript::unescape_pasted_content_tag(&cleaned);
                let expected: Vec<&str> = cleaned.split_whitespace().collect();
                if expected.is_empty() {
                    return None;
                }
                let allow_adjacent_end = index + 1 < parts.len();
                let matched =
                    match_section_tokens_at(&expected, event_text, cursor_byte, allow_adjacent_end)
                        .or_else(|| {
                            if index == 0 {
                                return None;
                            }
                            let after_sep = skip_known_separator(event_text, cursor_byte)?;
                            match_section_tokens_at(
                                &expected,
                                event_text,
                                after_sep,
                                allow_adjacent_end,
                            )
                        });
                let (byte_start, byte_end) = matched?;
                let start = event_text[..byte_start].encode_utf16().count();
                let end = event_text[..byte_end].encode_utf16().count();
                if start >= end {
                    return None;
                }
                out.push(MessageSection {
                    kind: part.kind,
                    start,
                    end,
                });
                cursor_byte = byte_end;
            }
            if source == OriginSource::Tapcode {
                let tail = event_text[cursor_byte..].trim();
                if !tail.is_empty() && !PREFACE_SEPARATORS.contains(&tail) {
                    return None;
                }
            }
            Some(out)
        }
    }
}

impl ConfirmedOrigin {
    pub(crate) fn resolve(&self, event_text: &str) -> MessageOrigin {
        let preface = self.preface.as_ref().and_then(|stored| {
            let body = clean_body(&stored.body);
            if stored.preface.is_empty() {
                let (kinds, body_start) = align_backfilled_preface(&stored.body, event_text)?;
                Some(MessagePreface {
                    kinds,
                    body_start,
                    body,
                })
            } else {
                let body_start = align_body_start_utf16(&stored.preface, event_text);
                Some(MessagePreface {
                    kinds: stored.kinds.clone(),
                    body_start,
                    body,
                })
            }
        });
        let sections = self
            .sections
            .as_ref()
            .and_then(|stored| align_sections_utf16(self.source, stored, event_text));
        MessageOrigin {
            id: self.id.clone(),
            source: self.source,
            kind: self.kind,
            dispatch_kind: self.dispatch_kind.clone(),
            preface,
            sections,
        }
    }
}

/// 將已確認的來源標記附掛到 `Page` 的所有 `Event::User` 與 `Event::Queued`。
#[cfg(test)]
pub(crate) fn attach(confirmed: &HashMap<String, ConfirmedOrigin>, page: &mut transcript::Page) {
    let _ = resolve_and_attach(confirmed, page);
}

fn resolve_and_attach(
    confirmed: &HashMap<String, ConfirmedOrigin>,
    page: &mut transcript::Page,
) -> HashMap<String, MessageOrigin> {
    let mut resolved = HashMap::with_capacity(confirmed.len());
    if confirmed.is_empty() {
        return resolved;
    }
    for (index, event) in page.events.iter_mut().enumerate() {
        let offset = page.offsets.get(index).copied().flatten();
        match event {
            Event::User {
                uuid,
                at,
                text,
                origin,
                ..
            }
            | Event::Queued {
                uuid,
                at,
                text,
                origin,
                ..
            } => {
                if let Some(key) = event_key(uuid.as_deref(), *at, offset) {
                    if let Some(found) = confirmed.get(&key) {
                        let item = found.resolve(text);
                        resolved.insert(key, item.clone());
                        *origin = Some(item);
                    }
                }
            }
            _ => {}
        }
    }
    resolved
}

fn attach_resolved(resolved: &HashMap<String, MessageOrigin>, page: &mut transcript::Page) {
    if resolved.is_empty() {
        return;
    }
    for (index, event) in page.events.iter_mut().enumerate() {
        let offset = page.offsets.get(index).copied().flatten();
        match event {
            Event::User {
                uuid, at, origin, ..
            }
            | Event::Queued {
                uuid, at, origin, ..
            } => {
                if let Some(key) = event_key(uuid.as_deref(), *at, offset) {
                    if let Some(found) = resolved.get(&key) {
                        *origin = Some(found.clone());
                    }
                }
            }
            _ => {}
        }
    }
}

/// 計算頁內所有使用者事件文字的雜湊，並確認同鍵事件未攜帶相異文字（防止合成重複鍵混淆已對齊的偏移）。
fn page_user_text_guard<'a>(page: &'a transcript::Page) -> (u64, bool) {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    let mut seen_texts: HashMap<String, &'a str> = HashMap::new();
    let mut can_cache = true;
    for (index, event) in page.events.iter().enumerate() {
        let offset = page.offsets.get(index).copied().flatten();
        match event {
            Event::User { uuid, at, text, .. } | Event::Queued { uuid, at, text, .. } => {
                if let Some(key) = event_key(uuid.as_deref(), *at, offset) {
                    key.hash(&mut hasher);
                    text.hash(&mut hasher);
                    if let Some(prev) = seen_texts.get(&key) {
                        if *prev != text.as_str() {
                            can_cache = false;
                        }
                    } else {
                        seen_texts.insert(key, text.as_str());
                    }
                }
            }
            _ => {}
        }
    }
    (hasher.finish(), can_cache)
}

/// 為對話紀錄頁附掛來源標記：`session_message_origins` 修訂號未變且無待配對觀察需求時直接命中記憶體 LRU，
/// 完全不取得 SQLite 鎖；有待配對記錄或修訂號變更時自動配對並重新載入最新確認結果。
pub(crate) fn attach_page_origins(
    store: &Store,
    session_id: &str,
    conversation: &str,
    path: &Path,
    observed_to: &std::cell::Cell<Option<u64>>,
    page: &mut transcript::Page,
    parser: impl Fn() -> Box<dyn transcript::LineParser>,
) {
    let keys = page_event_keys(page);
    if keys.is_empty() {
        return;
    }
    let (text_hash, can_cache) = page_user_text_guard(page);
    if can_cache {
        let cur_rev = revision(store);
        if let Some(resolved) = store.9.get(conversation, cur_rev, text_hash, &keys) {
            let all_present = keys.iter().all(|key| resolved.contains_key(key));
            let need_observe = !all_present
                && observed_to.get().is_none_or(|seen| page.size > seen)
                && session_has_pending(store, session_id, now());
            if !need_observe {
                attach_resolved(&resolved, page);
                return;
            }
        }
    }

    let (mut loaded_rev, mut confirmed) =
        load_confirmed_for_keys_with_rev(store, conversation, &keys);
    let missing: Vec<String> = keys
        .iter()
        .filter(|key| !confirmed.contains_key(*key))
        .cloned()
        .collect();
    if !missing.is_empty() {
        if observed_to.get().is_none_or(|seen| page.size > seen)
            && session_has_pending(store, session_id, now())
        {
            observed_to.set(Some(page.size));
            if let Err(error) = observe(store, session_id, conversation, path, now(), parser) {
                crate::log_warn!("无法核对消息来源记录：{error:#}");
            }
        }
        // 兩個裝置同時觀看或背景輪詢搶先確認並更新了修訂號時，補查一次未命中的鍵以確保首次推送即帶 origin；
        // 修訂號未變則資料庫快照完全相同，省去第二次取鎖查詢。
        if revision(store) != loaded_rev {
            let (next_rev, extra) = load_confirmed_for_keys_with_rev(store, conversation, &missing);
            loaded_rev = next_rev;
            confirmed.extend(extra);
        }
    }
    let resolved = resolve_and_attach(&confirmed, page);
    if can_cache && revision(store) == loaded_rev {
        store
            .9
            .put(conversation, loaded_rev, text_hash, keys, resolved);
    }
}

/// 單筆查詢某條事件是否已有確認記錄（測試與診斷用）。
#[cfg(test)]
pub(crate) fn row_state(store: &Store, id: &str) -> Option<(String, Option<String>)> {
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT write_state, event_key FROM session_message_origins WHERE id=?1",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .ok()
        .flatten()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transcript::LineParser;
    use std::io::Write;

    struct FakeUserParser;
    impl LineParser for FakeUserParser {
        fn parse_line(&mut self, raw: &[u8], out: &mut Vec<Event>) {
            let Ok(v) = serde_json::from_slice::<serde_json::Value>(raw) else {
                return;
            };
            let uuid = v["uuid"].as_str().map(String::from);
            let at = v["at"].as_u64();
            let text = v["text"].as_str().unwrap_or_default().to_string();
            match v["kind"].as_str() {
                Some("user") => out.push(Event::User {
                    uuid,
                    at,
                    text,
                    images: None,
                    origin: None,
                }),
                Some("queued") => out.push(Event::Queued {
                    uuid,
                    at,
                    text,
                    images: None,
                    origin: None,
                }),
                _ => {}
            }
        }
    }

    fn append_line(path: &Path, value: &serde_json::Value) {
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        writeln!(file, "{value}").unwrap();
    }

    #[test]
    fn unwrap_and_digest_match_pasted_content_wrapper_escapes_and_whitespace() {
        let sent =
            "【Tap-Code 团队通知】\n任务标题含 <pasted_content> 与 </pasted_content>\n第二行内容";
        let wanted = digest(sent);

        // 1. Claude Code 2.1.347 真實格式包裝並以 <\ 與 <\/ 跳脫內文標籤，經外掛解析還原後摘要完全吻合。
        let wrapped = "\n\n<pasted_content id=\"87b5\">\n【Tap-Code 团队通知】\n任务标题含 <\\pasted_content> 与 <\\/pasted_content>\n第二行内容\n</pasted_content id=\"87b5\">\n";
        let (unwrapped, _) = crate::harness::claude::parse::unwrap_pasted_content_checked(wrapped);
        assert!(text_matches_digest(unwrapped.as_ref(), &wanted));

        // 2. 終端把換行壓成空白，且支援跳脫與大小寫詞界正規化（對齊 transcript::unescape_pasted_content_tag）。
        let flattened =
            "【Tap-Code 团队通知】 任务标题含 <\\pasted_content> 与 <\\/pasted_content> 第二行内容";
        assert!(text_matches_digest(flattened, &wanted));
        let upper_sent = "标题含 <PASTED_CONTENT> 与 </PASTED_CONTENT> 与 <pasted_content标签>";
        assert!(text_matches_digest(
            "标题含 <\\PASTED_CONTENT> 与 <\\/PASTED_CONTENT> 与 <\\pasted_content标签>",
            &digest(upper_sent)
        ));

        // 3. 句子中間出現字面標籤不被核心額外誤剝（核心已移除第二套剝包裝規則）。
        let literal = "【Tap-Code 团队通知】 <pasted_content id=\"908f\"> 不是包装 </pasted_content id=\"908f\">";
        assert!(!text_matches_digest(literal, &wanted));

        // 4. 內容確實不同時不應誤配對。
        assert!(!text_matches_digest(
            "【Tap-Code 团队通知】\n别的内容",
            &wanted
        ));
    }

    #[test]
    fn preface_alignment_survives_newlines_to_spaces_and_pasted_wrapper() {
        let preface = "【Tap-Code 团队说明】你是统筹。\n\n以下是用户的消息：";
        let body = "请检查这段：\n以下是用户的消息：\n【Tap-Code 团队通知】测试";
        let full = format!("{preface}\n{body}");

        let start = align_body_start_utf16(preface, &full).unwrap();
        let utf16: Vec<u16> = full.encode_utf16().collect();
        let slice = String::from_utf16(&utf16[start..]).unwrap();
        assert_eq!(slice, body);

        // 換行變空白後仍準確定位到正文開頭。
        let flattened = format!("{} {}", preface.replace('\n', " "), body.replace('\n', " "));
        let flat_start = align_body_start_utf16(preface, &flattened).unwrap();
        let flat_utf16: Vec<u16> = flattened.encode_utf16().collect();
        let flat_slice = String::from_utf16(&flat_utf16[flat_start..]).unwrap();
        assert_eq!(flat_slice, body.replace('\n', " "));

        // 經 Claude 解析器還原 <pasted_content> 包裝後也能準確定位並還原乾淨正文。
        let wrapped = format!(
            "\n\n<pasted_content id=\"abcd\">\n{preface}\n{body}\n</pasted_content id=\"abcd\">\n"
        );
        let (parsed_text, _) =
            crate::harness::claude::parse::unwrap_pasted_content_checked(&wrapped);
        let confirmed = ConfirmedOrigin {
            id: None,
            source: OriginSource::User,
            kind: None,
            dispatch_kind: None,
            preface: Some(StoredPreface {
                kinds: vec![PrefaceKind::Briefing],
                preface: preface.to_string(),
                body: body.to_string(),
            }),
            sections: None,
        };
        let resolved = confirmed.resolve(parsed_text.as_ref());
        let p = resolved.preface.unwrap();
        assert_eq!(p.kinds, vec![PrefaceKind::Briefing]);
        assert_eq!(p.body, body);
        assert!(p.body_start.is_some());
        let w_utf16: Vec<u16> = parsed_text.encode_utf16().collect();
        let after = String::from_utf16(&w_utf16[p.body_start.unwrap()..]).unwrap();
        assert_eq!(after, body);
    }

    /// 送出一則、寫進紀錄的是另一種寫法，回傳是否確認。
    fn confirms_rewritten(sent: &str, recorded: &str) -> bool {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("conv.jsonl");
        std::fs::write(&path, "").unwrap();
        let baseline = replies::eof_cursor(&path).unwrap();
        let id = begin_raw(
            &store,
            "s1",
            Some("conv1"),
            None,
            sent,
            &QueuedOrigin::user(),
            Some(baseline),
            10_000,
        )
        .unwrap();
        finish(&store, &id, 10_010, None).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u1", "at": 10_050, "text": recorded}),
        );
        observe(&store, "s1", "conv1", &path, 10_100, || {
            Box::new(FakeUserParser)
        })
        .unwrap();
        row_state(&store, &id).unwrap().1.as_deref() == Some("user:u1")
    }

    #[test]
    fn confirms_when_cli_drops_invisible_characters_from_a_paste() {
        // Claude Code 2.1.347 收到貼上時悄悄刪掉零寬空格、字形選擇符、軟連字號、方向控制與標籤字元。
        let sent = "我\u{200B}發現的六個問題\u{2060}\n1. 遠端核心\u{FEFF}可能\u{00AD}拿著舊程式碼 C\u{FE0F}D \u{202E}P0 tag\u{E0041}";
        let recorded = "我發現的六個問題\n1. 遠端核心可能拿著舊程式碼 CD P0 tag";
        assert!(confirms_rewritten(sent, recorded));
    }

    #[test]
    fn confirms_long_text_when_cli_rewrites_punctuation_and_symbols() {
        // 一般摘要對不上（標點與 emoji 被改寫）時，字數夠多的訊息改用只看文字與數字的寬鬆摘要。
        let sent = "请检查共享文件夹：推送前列出将提交的文件（新增、修改、删除）🔴";
        let recorded = "请检查共享文件夹: 推送前列出将提交的文件(新增,修改,删除)";
        assert!(confirms_rewritten(sent, recorded));
        // 文字本身不同就不算。
        assert!(!confirms_rewritten(
            sent,
            "请检查共享文件夹：推送前列出将提交的目录"
        ));
        // 字數太少的不用寬鬆摘要：「好的。」與「好的！」是兩則。
        assert!(!confirms_rewritten("好的。", "好的！"));
    }

    #[test]
    fn loose_match_refuses_when_another_pending_send_reads_the_same() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("conv.jsonl");
        std::fs::write(&path, "").unwrap();
        let baseline = replies::eof_cursor(&path).unwrap();
        let mut ids = Vec::new();
        for (text, at) in [
            ("请检查共享文件夹：推送前列出将提交的文件。", 10_000),
            ("请检查共享文件夹，推送前列出将提交的文件！", 10_020),
        ] {
            let id = begin_raw(
                &store,
                "s1",
                Some("conv1"),
                None,
                text,
                &QueuedOrigin::user(),
                Some(baseline.clone()),
                at,
            )
            .unwrap();
            finish(&store, &id, at + 10, None).unwrap();
            ids.push(id);
        }
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u1", "at": 10_050, "text": "请检查共享文件夹 推送前列出将提交的文件"}),
        );
        observe(&store, "s1", "conv1", &path, 10_100, || {
            Box::new(FakeUserParser)
        })
        .unwrap();
        for id in &ids {
            assert_eq!(
                row_state(&store, id).unwrap().1,
                None,
                "兩筆寬鬆摘要相同時不猜"
            );
        }
    }

    #[test]
    fn old_rows_without_loose_digest_still_match_exactly() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("conv.jsonl");
        std::fs::write(&path, "").unwrap();
        let text = "升级前写入的送出记录没有宽松摘要";
        let baseline = replies::eof_cursor(&path).unwrap();
        let id = begin_raw(
            &store,
            "s1",
            Some("conv1"),
            None,
            text,
            &QueuedOrigin::user(),
            Some(baseline),
            10_000,
        )
        .unwrap();
        finish(&store, &id, 10_010, None).unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "UPDATE session_message_origins SET loose=NULL WHERE id=?1",
                [&id],
            )
            .unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u1", "at": 10_050, "text": text}),
        );
        observe(&store, "s1", "conv1", &path, 10_100, || {
            Box::new(FakeUserParser)
        })
        .unwrap();
        assert_eq!(
            row_state(&store, &id).unwrap().1.as_deref(),
            Some("user:u1")
        );
    }

    #[test]
    fn user_typing_tap_code_header_is_marked_user_and_terminal_input_stays_unmarked() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("conv.jsonl");
        std::fs::write(&path, "").unwrap();

        let text = "【Tap-Code 团队通知】请解释为什么会显示这段";
        let baseline = replies::eof_cursor(&path).unwrap();
        let id = begin_raw(
            &store,
            "s1",
            Some("conv1"),
            None,
            text,
            &QueuedOrigin::user(),
            Some(baseline),
            10_000,
        )
        .unwrap();
        finish(&store, &id, 10_010, None).unwrap();

        // 頁面送出的「【Tap-Code ...」與終端直接打的另一則訊息先後寫入紀錄。
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-page", "at": 10_050, "text": text}),
        );
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-term", "at": 10_080, "text": "【Tap-Code 团队通知】终端手打"}),
        );

        assert!(observe(&store, "s1", "conv1", &path, 10_100, || Box::new(
            FakeUserParser
        ))
        .unwrap());

        let confirmed = load_confirmed(&store, "conv1");
        let mut page = transcript::read_with(
            &path,
            transcript::Window::Tail,
            &transcript::Limits::default(),
            FakeUserParser,
        )
        .unwrap();
        attach(&confirmed, &mut page);

        // 頁面送出的標成 user（不帶 kind / preface），並帶著送出記錄的 ID。
        match &page.events[0] {
            Event::User { origin, .. } => {
                assert_eq!(
                    origin.as_ref(),
                    Some(&MessageOrigin {
                        id: Some(id.clone()),
                        source: OriginSource::User,
                        kind: None,
                        dispatch_kind: None,
                        preface: None,
                        sections: None,
                    })
                );
            }
            other => panic!("unexpected event: {other:?}"),
        }
        // 終端手打的沒有配對記錄，省略 origin。
        match &page.events[1] {
            Event::User { origin, .. } => assert!(origin.is_none()),
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[test]
    fn matches_codex_style_events_without_uuid_using_byte_offset_and_persists_across_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("codex.jsonl");
        std::fs::write(&path, "").unwrap();
        let at_send = now();

        {
            let store = Store::open(dir.path()).unwrap();
            let baseline = replies::eof_cursor(&path).unwrap();
            let text = "【Tap-Code 验证结果】后端测试 · 通过 · 用时 2 分钟";
            let id = begin_raw(
                &store,
                "s-codex",
                Some("conv-codex"),
                Some("q1"),
                text,
                &QueuedOrigin::tapcode(TapCodeKind::Verify),
                Some(baseline),
                at_send,
            )
            .unwrap();
            // 故意模擬還在 writing 狀態時紀錄已落盤（即時推送競態）。
            append_line(
                &path,
                &serde_json::json!({"kind": "user", "at": at_send + 50, "text": text}),
            );
            assert!(
                observe(&store, "s-codex", "conv-codex", &path, at_send + 60, || {
                    Box::new(FakeUserParser)
                })
                .unwrap()
            );
            finish(&store, &id, at_send + 70, None).unwrap();
            let (state, key) = row_state(&store, &id).unwrap();
            assert_eq!(state, "written");
            assert_eq!(
                key.as_deref(),
                Some(format!("user:{}:0", at_send + 50).as_str())
            );
        }

        // 重開資料庫後，配對結果與附掛完全保留。
        let reopened = Store::open(dir.path()).unwrap();
        let confirmed = load_confirmed(&reopened, "conv-codex");
        let mut page = transcript::read_with(
            &path,
            transcript::Window::Tail,
            &transcript::Limits::default(),
            FakeUserParser,
        )
        .unwrap();
        attach(&confirmed, &mut page);
        match &page.events[0] {
            Event::User { origin, .. } => {
                let origin = origin
                    .as_ref()
                    .expect("origin should persist across reopen");
                assert_eq!(origin.source, OriginSource::Tapcode);
                assert_eq!(origin.kind, Some(TapCodeKind::Verify));
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[test]
    fn old_database_migrates_and_backfills_attempts_and_watchdog_outbox() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("tap-code.sqlite3");
        let plain_body = "[团队任务 T01] 实现接口";
        let plain_digest = digest(plain_body);
        let prefaced_body = "[团队任务 T02] 实现首轮任务";
        let prefaced_full = format!(
            "【Tap-Code 角色说明】后端开发。\n\n【Tap-Code 团队规则】完成附提交。\n\n以下是本次的消息：\n{prefaced_body}"
        );
        let prefaced_digest = digest(&prefaced_full);
        {
            // 模擬舊版資料庫：尚未有 session_message_origins，含無前言派工、帶前言派工、缺 body 遠古派工與看守記錄。
            let conn = Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "CREATE TABLE team_task_attempts (
                    id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                    session_id TEXT NOT NULL, queue_id TEXT NOT NULL, parent_attempt_id TEXT,
                    kind TEXT NOT NULL, digest TEXT NOT NULL, queued_at INTEGER NOT NULL,
                    write_started_at INTEGER, write_finished_at INTEGER, written_at INTEGER,
                    write_state TEXT NOT NULL DEFAULT 'queued', conversation_id TEXT,
                    baseline TEXT, checkpoint TEXT, confirmed_at INTEGER, event_at INTEGER,
                    event_key TEXT, corroborated INTEGER NOT NULL DEFAULT 0, body TEXT
                );
                CREATE TABLE team_watchdog_incidents (
                    id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                    attempt_id TEXT NOT NULL, kind TEXT NOT NULL, since INTEGER NOT NULL,
                    resolved_at INTEGER, data TEXT NOT NULL, episode INTEGER NOT NULL DEFAULT 1
                );
                CREATE TABLE team_watchdog_outbox (
                    incident_id TEXT NOT NULL, team_id TEXT NOT NULL, created_at INTEGER NOT NULL,
                    phase TEXT NOT NULL, queue_id TEXT, leader_id TEXT, queued_at INTEGER,
                    started_at INTEGER, finished_at INTEGER, written_at INTEGER,
                    acknowledged_at INTEGER, conversation_id TEXT, checkpoint TEXT,
                    anchored INTEGER NOT NULL DEFAULT 0, digest TEXT, event_key TEXT,
                    block_reason TEXT, eligible_at INTEGER, user_notified_at INTEGER,
                    delivery_no INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(incident_id, delivery_no)
                );",
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_task_attempts (
                    id, team_id, task_id, session_id, queue_id, kind, digest, queued_at,
                    write_started_at, written_at, write_state, conversation_id, confirmed_at,
                    event_at, event_key, body
                ) VALUES
                    ('att-plain', 't1', 'task-1', 'm1', 'q1', 'assign', ?1, 1000,
                     1001, 1002, 'written', 'conv-old', 1050, 1040, 'user:uuid-task-plain', ?2),
                    ('att-preface', 't1', 'task-2', 'm1', 'q2', 'assign', ?3, 1100,
                     1101, 1102, 'written', 'conv-old', 1150, 1140, 'user:uuid-task-preface', ?4),
                    ('att-no-body', 't1', 'task-3', 'm1', 'q3', 'assign', 'legacy', 1200,
                     1201, 1202, 'written', 'conv-old', 1250, 1240, 'user:uuid-task-nobody', NULL)",
                params![plain_digest, plain_body, prefaced_digest, prefaced_body],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO team_watchdog_outbox (
                    incident_id, team_id, created_at, phase, queue_id, leader_id, started_at,
                    written_at, acknowledged_at, conversation_id, digest, event_key, delivery_no
                ) VALUES (
                    'inc-1', 't1', 2000, 'acknowledged', 'q4', 'leader-1', 2001,
                    2002, 2050, 'conv-leader', 'def', 'user:uuid-wd-1', 0
                )",
                [],
            )
            .unwrap();
        }

        let store = Store::open(dir.path()).unwrap();
        // 1. 無前言派工正常回填，無 preface。
        let plain_origin = confirmed_for_key(&store, "conv-old", "user:uuid-task-plain").unwrap();
        assert_eq!(plain_origin.source, OriginSource::Tapcode);
        assert_eq!(plain_origin.kind, Some(TapCodeKind::Dispatch));
        assert_eq!(plain_origin.dispatch_kind.as_deref(), Some("assign"));
        assert!(plain_origin.preface.is_none());

        // 2. 帶前言派工回填帶上 preface，resolve 時自動切出前言種類與 bodyStart，正文不混入說明全文。
        let prefaced_origin =
            confirmed_for_key(&store, "conv-old", "user:uuid-task-preface").unwrap();
        let resolved = prefaced_origin.resolve(&prefaced_full);
        assert_eq!(resolved.source, OriginSource::Tapcode);
        assert_eq!(resolved.kind, Some(TapCodeKind::Dispatch));
        let p = resolved
            .preface
            .expect("backfilled dispatch should carry preface");
        assert_eq!(p.kinds, vec![PrefaceKind::Role, PrefaceKind::Rules]);
        assert_eq!(p.body, prefaced_body);
        let utf16: Vec<u16> = prefaced_full.encode_utf16().collect();
        let slice = String::from_utf16(&utf16[p.body_start.unwrap()..]).unwrap();
        assert_eq!(slice, prefaced_body);

        // 3. 缺 body 的遠古派工保守跳過，不誤標成無前言派工卡。
        assert!(confirmed_for_key(&store, "conv-old", "user:uuid-task-nobody").is_none());

        // 3b. 正文含 <\pasted_content> 且由舊版 digest（無跳脫正規化）計算摘要的舊派工，
        //     回填後不會被誤判成「帶前言」，且即使遇到 byte_start == 0 也不會輸出空前言區塊。
        {
            let dir_legacy = tempfile::tempdir().unwrap();
            let legacy_db = dir_legacy.path().join("tap-code.sqlite3");
            let escaped_body = "[团队任务 T09] 处理 <\\pasted_content> 标签";
            let old_digest = legacy_digest(escaped_body);
            assert_ne!(old_digest, digest(escaped_body));
            {
                let conn = Connection::open(&legacy_db).unwrap();
                conn.execute_batch(
                    "CREATE TABLE team_task_attempts (
                        id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                        session_id TEXT NOT NULL, queue_id TEXT NOT NULL, parent_attempt_id TEXT,
                        kind TEXT NOT NULL, digest TEXT NOT NULL, queued_at INTEGER NOT NULL,
                        write_started_at INTEGER, write_finished_at INTEGER, written_at INTEGER,
                        write_state TEXT NOT NULL DEFAULT 'queued', conversation_id TEXT,
                        baseline TEXT, checkpoint TEXT, confirmed_at INTEGER, event_at INTEGER,
                        event_key TEXT, corroborated INTEGER NOT NULL DEFAULT 0, body TEXT
                    );
                    CREATE TABLE team_watchdog_incidents (
                        id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                        attempt_id TEXT NOT NULL, kind TEXT NOT NULL, since INTEGER NOT NULL,
                        resolved_at INTEGER, data TEXT NOT NULL, episode INTEGER NOT NULL DEFAULT 1
                    );
                    CREATE TABLE team_watchdog_outbox (
                        incident_id TEXT NOT NULL, team_id TEXT NOT NULL, created_at INTEGER NOT NULL,
                        phase TEXT NOT NULL, queue_id TEXT, leader_id TEXT, queued_at INTEGER,
                        started_at INTEGER, finished_at INTEGER, written_at INTEGER,
                        acknowledged_at INTEGER, conversation_id TEXT, checkpoint TEXT,
                        anchored INTEGER NOT NULL DEFAULT 0, digest TEXT, event_key TEXT,
                        block_reason TEXT, eligible_at INTEGER, user_notified_at INTEGER,
                        delivery_no INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(incident_id, delivery_no)
                    );",
                )
                .unwrap();
                conn.execute(
                    "INSERT INTO team_task_attempts (
                        id, team_id, task_id, session_id, queue_id, kind, digest, queued_at,
                        write_started_at, written_at, write_state, conversation_id, confirmed_at,
                        event_at, event_key, body
                    ) VALUES (
                        'att-escaped', 't1', 'task-9', 'm1', 'q9', 'assign', ?1, 1000,
                        1001, 1002, 'written', 'conv-esc', 1050, 1040, 'user:uuid-esc', ?2
                    )",
                    params![old_digest, escaped_body],
                )
                .unwrap();
            }
            let legacy_store = Store::open(dir_legacy.path()).unwrap();
            let got = confirmed_for_key(&legacy_store, "conv-esc", "user:uuid-esc").unwrap();
            assert!(
                got.preface.is_none(),
                "舊版 digest 的無前言派工不應因跳脫正規化差異被誤判為帶前言"
            );
            // 防線二：即便資料裡有回填 StoredPreface 但正文就在位置 0，resolve 也不輸出空前言。
            let guard = ConfirmedOrigin {
                id: None,
                source: OriginSource::Tapcode,
                kind: Some(TapCodeKind::Dispatch),
                dispatch_kind: Some("assign".into()),
                preface: Some(StoredPreface {
                    kinds: Vec::new(),
                    preface: String::new(),
                    body: escaped_body.into(),
                }),
                sections: None,
            };
            assert!(
                guard
                    .resolve("[团队任务 T09] 处理 <pasted_content> 标签")
                    .preface
                    .is_none(),
                "byte_start == 0 時不應輸出空前言區塊"
            );
        }

        // 4. 看守記錄正常回填且不保留游標 JSON。
        let wd_origin = confirmed_for_key(&store, "conv-leader", "user:uuid-wd-1").unwrap();
        assert_eq!(wd_origin.source, OriginSource::Tapcode);
        assert_eq!(wd_origin.kind, Some(TapCodeKind::Watchdog));
        let cursors_left: i64 = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM session_message_origins WHERE baseline IS NOT NULL OR checkpoint IS NOT NULL",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(cursors_left, 0);

        // 5. 一次性回填：之後在 team_task_attempts 新增的已確認派工，重啟後不再被回填，避免重啟前後標記漂移。
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "INSERT INTO team_task_attempts (
                    id, team_id, task_id, session_id, queue_id, kind, digest, queued_at,
                    write_started_at, written_at, write_state, conversation_id, confirmed_at,
                    event_at, event_key, body
                ) VALUES (
                    'att-after', 't1', 'task-4', 'm1', 'q5', 'assign', ?1, 3000,
                    3001, 3002, 'written', 'conv-old', 3050, 3040, 'user:uuid-task-after', ?2
                )",
                params![plain_digest, plain_body],
            )
            .unwrap();
        }
        drop(store);
        let store2 = Store::open(dir.path()).unwrap();
        assert!(confirmed_for_key(&store2, "conv-old", "user:uuid-task-plain").is_some());
        assert!(
            confirmed_for_key(&store2, "conv-old", "user:uuid-task-after").is_none(),
            "回填只應執行一次，後續重啟不得再次從 attempts 回填"
        );
    }

    #[test]
    fn matches_every_tapcode_message_kind_and_dispatch_variant() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("all-kinds.jsonl");
        std::fs::write(&path, "").unwrap();
        let base_at = now();

        let cases: Vec<(&str, QueuedOrigin, &str, &str)> = vec![
            (
                "assign",
                QueuedOrigin::dispatch("assign"),
                "[团队任务 T01] 实现接口",
                "user",
            ),
            (
                "steer",
                QueuedOrigin::dispatch("steer"),
                "[团队任务 T01] 立即改用新方案",
                "queued",
            ),
            (
                "resume",
                QueuedOrigin::dispatch("resume"),
                "[团队任务 T01] 续派任务",
                "user",
            ),
            (
                "retry",
                QueuedOrigin::dispatch("retry"),
                "[团队任务 T01] 重试任务",
                "user",
            ),
            (
                "reassign",
                QueuedOrigin::dispatch("reassign"),
                "[团队任务 T01] 转派任务",
                "user",
            ),
            (
                "resend",
                QueuedOrigin::dispatch("resend"),
                "[团队任务 T01] 重送任务",
                "user",
            ),
            (
                "notice",
                QueuedOrigin::tapcode(TapCodeKind::Notice),
                "【Tap-Code 团队通知】成员有新的进展",
                "user",
            ),
            (
                "watchdog",
                QueuedOrigin::tapcode(TapCodeKind::Watchdog),
                "【Tap-Code 团队看守】以下任务需要关注",
                "user",
            ),
            (
                "briefing",
                QueuedOrigin::tapcode(TapCodeKind::Briefing),
                "【Tap-Code 团队说明】你是团队的统筹",
                "user",
            ),
            (
                "role",
                QueuedOrigin::tapcode(TapCodeKind::Role),
                "【Tap-Code 角色说明】负责后端",
                "user",
            ),
            (
                "role_update",
                QueuedOrigin::tapcode(TapCodeKind::RoleUpdate),
                "【Tap-Code 角色说明已更新】负责后端与测试",
                "user",
            ),
            (
                "rules",
                QueuedOrigin::tapcode(TapCodeKind::Rules),
                "【Tap-Code 团队规则】完成需附提交",
                "user",
            ),
            (
                "rules_update",
                QueuedOrigin::tapcode(TapCodeKind::RulesUpdate),
                "【Tap-Code 团队规则已更新】每15分钟汇报",
                "user",
            ),
            (
                "resource",
                QueuedOrigin::tapcode(TapCodeKind::Resource),
                "【Tap-Code 资源】本会话有 1 个进程因内存上限被系统结束",
                "user",
            ),
            (
                "verify",
                QueuedOrigin::tapcode(TapCodeKind::Verify),
                "【Tap-Code 验证结果】后端测试 · 通过",
                "user",
            ),
            (
                "continued",
                QueuedOrigin::tapcode(TapCodeKind::Continued),
                "【Tap-Code 附加内容（续）】剩余说明",
                "user",
            ),
            (
                "handoff",
                QueuedOrigin::tapcode(TapCodeKind::Handoff),
                "[Tap-Code 统筹交接包 · 方向：交出]",
                "user",
            ),
            (
                "private_review",
                QueuedOrigin::tapcode(TapCodeKind::PrivateReview),
                "【Tap-Code 私人工作评价】-42\n请审阅评价",
                "user",
            ),
            (
                "leader_with_preface",
                QueuedOrigin::user_with_preface(
                    vec![PrefaceKind::Briefing, PrefaceKind::Rules, PrefaceKind::Role],
                    "【Tap-Code 团队说明】统筹说明\n\n以下是用户的消息：".into(),
                    "请先做登录接口".into(),
                ),
                "【Tap-Code 团队说明】统筹说明\n\n以下是用户的消息：\n请先做登录接口",
                "user",
            ),
            (
                "user_plain",
                QueuedOrigin::user(),
                "【Tap-Code 团队通知】我自己打的文字",
                "user",
            ),
        ];

        for (i, (label, meta, text, ev_kind)) in cases.iter().enumerate() {
            let t = base_at + (i as u64) * 100;
            let baseline = replies::eof_cursor(&path).unwrap();
            let id = begin_raw(
                &store,
                "s-all",
                Some("conv-all"),
                Some(&format!("q-{label}")),
                text,
                meta,
                Some(baseline),
                t,
            )
            .unwrap();
            finish(&store, &id, t + 5, None).unwrap();
            let written_text = if i % 3 == 0 {
                // 每隔 3 條模擬 Claude 2.1.347 包裝經外掛還原後的正文。
                let raw_wrapped = format!(
                    "\n\n<pasted_content id=\"ab{:02x}\">\n{text}\n</pasted_content id=\"ab{:02x}\">\n",
                    i, i
                );
                crate::harness::claude::parse::unwrap_pasted_content_checked(&raw_wrapped)
                    .0
                    .into_owned()
            } else if i % 3 == 1 {
                // 每隔 3 條模擬換行壓成單行空白。
                text.replace('\n', " ")
            } else {
                text.to_string()
            };
            append_line(
                &path,
                &serde_json::json!({
                    "kind": ev_kind,
                    "uuid": format!("u-{label}"),
                    "at": t + 20,
                    "text": written_text,
                }),
            );
            assert!(
                observe(&store, "s-all", "conv-all", &path, t + 30, || Box::new(
                    FakeUserParser
                ))
                .unwrap(),
                "failed to match case {label}"
            );
        }

        let confirmed = load_confirmed(&store, "conv-all");
        let mut page = transcript::read_with(
            &path,
            transcript::Window::Tail,
            &transcript::Limits::default(),
            FakeUserParser,
        )
        .unwrap();
        attach(&confirmed, &mut page);
        assert_eq!(page.events.len(), cases.len());

        for (event, (label, expected, _, _)) in page.events.iter().zip(cases.iter()) {
            let origin = match event {
                Event::User { origin, .. } | Event::Queued { origin, .. } => origin
                    .as_ref()
                    .unwrap_or_else(|| panic!("missing origin for {label}")),
                other => panic!("unexpected event for {label}: {other:?}"),
            };
            assert_eq!(
                origin.source, expected.source,
                "source mismatch for {label}"
            );
            assert_eq!(origin.kind, expected.kind, "kind mismatch for {label}");
            assert_eq!(
                origin.dispatch_kind, expected.dispatch_kind,
                "dispatch_kind mismatch for {label}"
            );
            if let Some(exp_preface) = &expected.preface {
                let got_preface = origin
                    .preface
                    .as_ref()
                    .unwrap_or_else(|| panic!("missing preface for {label}"));
                assert_eq!(got_preface.kinds, exp_preface.kinds);
                assert_eq!(got_preface.body, exp_preface.body);
                assert!(got_preface.body_start.is_some());
            } else {
                assert!(origin.preface.is_none(), "unexpected preface for {label}");
            }
        }
    }

    #[test]
    fn ambiguous_duplicate_with_terminal_input_and_failed_write_stay_unmarked() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("ambiguous.jsonl");
        std::fs::write(&path, "").unwrap();
        let t = now();

        // 1. 寫入前即失敗（partial=false）的送訊不可配對。
        let baseline = replies::eof_cursor(&path).unwrap();
        let failed_id = begin_raw(
            &store,
            "s-amb",
            Some("conv-amb"),
            None,
            "失败的消息",
            &QueuedOrigin::user(),
            Some(baseline),
            t,
        )
        .unwrap();
        finish(
            &store,
            &failed_id,
            t + 5,
            Some(&SendFailure {
                reason: "not_controller".into(),
                partial: false,
            }),
        )
        .unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-fail", "at": t + 10, "text": "失败的消息"}),
        );
        assert!(
            !observe(&store, "s-amb", "conv-amb", &path, t + 20, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );

        // 2. 同一個掃描視窗內出現兩則相同文字（1 次頁面送出 + 1 次終端手打）：拒絕猜測，兩則都不標。
        let baseline2 = replies::eof_cursor(&path).unwrap();
        let id2 = begin_raw(
            &store,
            "s-amb",
            Some("conv-amb"),
            None,
            "继续",
            &QueuedOrigin::user(),
            Some(baseline2),
            t + 100,
        )
        .unwrap();
        finish(&store, &id2, t + 105, None).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-dup-1", "at": t + 110, "text": "继续"}),
        );
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-dup-2", "at": t + 120, "text": "继续"}),
        );
        assert!(
            !observe(&store, "s-amb", "conv-amb", &path, t + 130, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        assert!(load_confirmed(&store, "conv-amb").is_empty());
    }

    #[test]
    fn interrupted_writing_record_recovers_after_restart_and_still_matches() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("restart.jsonl");
        std::fs::write(&path, "").unwrap();
        let t = now();

        let id = {
            let store = Store::open(dir.path()).unwrap();
            let baseline = replies::eof_cursor(&path).unwrap();
            // 寫入途中後端被重啟（未呼叫 finish，留在 writing）。
            begin_raw(
                &store,
                "s-rst",
                Some("conv-rst"),
                Some("q-rst"),
                "【Tap-Code 团队通知】重启前刚写入",
                &QueuedOrigin::tapcode(TapCodeKind::Notice),
                Some(baseline),
                t,
            )
            .unwrap()
        };

        // 後端重啟：recover 把 writing 轉為 interrupted，隨後 CLI 才把紀錄寫進檔案。
        let reopened = Store::open(dir.path()).unwrap();
        recover(&reopened).unwrap();
        assert_eq!(row_state(&reopened, &id).unwrap().0, "interrupted");
        assert!(session_has_pending(&reopened, "s-rst", t + 50));

        append_line(
            &path,
            &serde_json::json!({
                "kind": "user",
                "uuid": "u-after-restart",
                "at": t + 40,
                "text": "【Tap-Code 团队通知】重启前刚写入",
            }),
        );
        assert!(
            observe(&reopened, "s-rst", "conv-rst", &path, t + 60, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        let got = confirmed_for_key(&reopened, "conv-rst", "user:u-after-restart").unwrap();
        assert_eq!(got.source, OriginSource::Tapcode);
        assert_eq!(got.kind, Some(TapCodeKind::Notice));
    }

    #[test]
    fn own_prompt_classification_trusts_backend_origin_and_falls_back_when_absent() {
        let user_looking_like_notice = MessageOrigin {
            id: None,
            source: OriginSource::User,
            kind: None,
            dispatch_kind: None,
            preface: None,
            sections: None,
        };
        let tapcode_notice = MessageOrigin {
            id: None,
            source: OriginSource::Tapcode,
            kind: Some(TapCodeKind::Notice),
            dispatch_kind: None,
            preface: None,
            sections: None,
        };
        assert!(transcript::is_own_prompt(
            "【Tap-Code 团队通知】这是我自己打的",
            Some(&user_looking_like_notice),
        ));
        assert!(transcript::is_own_prompt(
            "【团队通知】这是我自己打的",
            Some(&user_looking_like_notice),
        ));
        assert!(!transcript::is_own_prompt(
            "普通文字但由 Tap-Code 发送",
            Some(&tapcode_notice),
        ));
        // 無 origin 時退回既有文字規則（新舊兩套標頭都認得）。
        assert!(!transcript::is_own_prompt(
            "【Tap-Code 团队通知】成员有新的进展",
            None,
        ));
        assert!(!transcript::is_own_prompt(
            "【团队通知】成员有新的进展",
            None,
        ));
        assert!(!transcript::is_own_prompt(
            "【验证结果】后端测试 · 通过 · 用时 1 分钟",
            None,
        ));
        assert!(transcript::is_own_prompt(
            "【团队说明】说明\n\n以下是用户的消息：\n请修复登录",
            None,
        ));
        assert!(transcript::is_own_prompt("请修复登录", None));
    }

    #[test]
    fn two_identical_tapcode_records_one_lost_and_terminal_same_text_stays_unmarked() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("dup-watchdog.jsonl");
        std::fs::write(&path, "").unwrap();
        let t = now();
        let text = "【Tap-Code 团队看守】请汇报任务进度";

        // 兩筆同摘要的 tapcode 記錄（一筆沒送到、一筆送到），加上使用者在終端輸入同一句：
        // 同視窗內有兩則相符事件，絕不得依序認領把終端那則誤標成 watchdog。
        let baseline = replies::eof_cursor(&path).unwrap();
        let id1 = begin_raw(
            &store,
            "s-dup",
            Some("conv-dup"),
            Some("q1"),
            text,
            &QueuedOrigin::tapcode(TapCodeKind::Watchdog),
            Some(baseline.clone()),
            t,
        )
        .unwrap();
        finish(&store, &id1, t + 5, None).unwrap();
        let id2 = begin_raw(
            &store,
            "s-dup",
            Some("conv-dup"),
            Some("q2"),
            text,
            &QueuedOrigin::tapcode(TapCodeKind::Watchdog),
            Some(baseline),
            t + 20,
        )
        .unwrap();
        finish(&store, &id2, t + 25, None).unwrap();

        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-tap", "at": t + 40, "text": text}),
        );
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-term", "at": t + 60, "text": text}),
        );

        assert!(
            !observe(&store, "s-dup", "conv-dup", &path, t + 80, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        assert!(
            load_confirmed(&store, "conv-dup").is_empty(),
            "多筆同摘要事件存在時不得猜測標記終端輸入"
        );

        // 交錯觀察情境（對齊 attempts.rs：同摘要待配對紀錄一律視為歧義）：
        // 兩筆相同文字都仍在待配對，第一則落盤後先觀察一次，隨後使用者終端再打同一句並觀察，兩則皆不標。
        let inter_text = "【Tap-Code 团队看守】交错观察同摘要";
        let inter_base = replies::eof_cursor(&path).unwrap();
        let i1 = begin_raw(
            &store,
            "s-inter",
            Some("conv-inter"),
            Some("qi1"),
            inter_text,
            &QueuedOrigin::tapcode(TapCodeKind::Watchdog),
            Some(inter_base.clone()),
            t + 50,
        )
        .unwrap();
        finish(&store, &i1, t + 55, None).unwrap();
        let i2 = begin_raw(
            &store,
            "s-inter",
            Some("conv-inter"),
            Some("qi2"),
            inter_text,
            &QueuedOrigin::tapcode(TapCodeKind::Watchdog),
            Some(inter_base),
            t + 60,
        )
        .unwrap();
        finish(&store, &i2, t + 65, None).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-inter-tap", "at": t + 70, "text": inter_text}),
        );
        assert!(
            !observe(&store, "s-inter", "conv-inter", &path, t + 75, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-inter-term", "at": t + 85, "text": inter_text}),
        );
        assert!(
            !observe(&store, "s-inter", "conv-inter", &path, t + 90, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        assert!(
            load_confirmed(&store, "conv-inter").is_empty(),
            "同摘要多筆待配對紀錄交錯觀察時一律當歧義，兩則都不標"
        );

        // 觀察窗下限保護：超過 10 分鐘以前未確認的同摘要不同來源舊記錄，不得干擾新記錄正常確認。
        let old_text = "继续执行";
        let old_baseline = replies::eof_cursor(&path).unwrap();
        let old_id = begin_raw(
            &store,
            "s-dup",
            Some("conv-dup"),
            None,
            old_text,
            &QueuedOrigin::tapcode(TapCodeKind::Notice),
            Some(old_baseline.clone()),
            t.saturating_sub(PICKUP_WINDOW_MS + 5_000),
        )
        .unwrap();
        finish(
            &store,
            &old_id,
            t.saturating_sub(PICKUP_WINDOW_MS + 4_995),
            None,
        )
        .unwrap();

        let fresh_id = begin_raw(
            &store,
            "s-dup",
            Some("conv-dup"),
            None,
            old_text,
            &QueuedOrigin::user(),
            Some(old_baseline),
            t + 200,
        )
        .unwrap();
        finish(&store, &fresh_id, t + 205, None).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-fresh", "at": t + 220, "text": old_text}),
        );
        assert!(
            observe(&store, "s-dup", "conv-dup", &path, t + 240, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        assert_eq!(
            confirmed_for_key(&store, "conv-dup", "user:u-fresh")
                .unwrap()
                .source,
            OriginSource::User
        );
    }

    #[test]
    fn pending_cache_does_not_lose_new_record_under_concurrent_clear() {
        use std::sync::{
            atomic::{AtomicBool, Ordering},
            Arc,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(dir.path()).unwrap());
        let base_at = now();
        // 先載入快取。
        assert!(!session_has_pending(&store, "s-race", base_at));

        let stop = Arc::new(AtomicBool::new(false));
        let clearer_store = Arc::clone(&store);
        let clearer_stop = Arc::clone(&stop);
        let clearer = std::thread::spawn(move || {
            while !clearer_stop.load(Ordering::Relaxed) {
                maybe_clear_pending(&clearer_store, "s-race", base_at + 10);
            }
        });

        for round in 0..400u64 {
            let id = begin_raw(
                &store,
                "s-race",
                Some("conv-race"),
                None,
                &format!("msg-{round}"),
                &QueuedOrigin::user(),
                None,
                base_at + 10,
            )
            .unwrap();
            assert!(
                session_has_pending(&store, "s-race", base_at + 10),
                "第 {round} 輪 begin_raw 後新記錄不應從待配對快取遺失"
            );
            // 標為失敗讓下一輪清除執行緒能真實清出快取並重複競爭。
            finish(
                &store,
                &id,
                base_at + 11,
                Some(&SendFailure {
                    reason: "sim".into(),
                    partial: false,
                }),
            )
            .unwrap();
        }
        stop.store(true, Ordering::Relaxed);
        clearer.join().unwrap();
    }

    #[test]
    fn load_confirmed_for_keys_queries_only_requested_keys_and_uses_indexes() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let t = now();
        {
            let db = store.0.lock().unwrap();
            let mut stmt = db
                .prepare(
                    "INSERT INTO session_message_origins (
                        id, session_id, conversation_id, source, kind, digest,
                        write_started_at, write_state, confirmed_at, event_at, event_key
                    ) VALUES (?1, 's-idx', 'conv-idx', 'user', NULL, 'd', ?2, 'written', ?2, ?2, ?3)",
                )
                .unwrap();
            for i in 0..260u64 {
                stmt.execute(params![format!("m-{i}"), t + i, format!("user:u-{i}")])
                    .unwrap();
            }
        }

        assert!(load_confirmed_for_keys(&store, "conv-idx", &[]).is_empty());

        // 只查 3 個鍵（不讀整對話 260 列）。
        let few_keys = vec![
            "user:u-0".to_string(),
            "user:u-125".to_string(),
            "user:u-missing".to_string(),
        ];
        let few = load_confirmed_for_keys(&store, "conv-idx", &few_keys);
        assert_eq!(few.len(), 2);
        assert!(few.contains_key("user:u-0") && few.contains_key("user:u-125"));

        // 跨 KEY_QUERY_CHUNK (200) 分塊查詢。
        let many_keys: Vec<String> = (0..225).map(|i| format!("user:u-{i}")).collect();
        let many = load_confirmed_for_keys(&store, "conv-idx", &many_keys);
        assert_eq!(many.len(), 225);

        // 核對關鍵查詢計畫皆走索引定位（SEARCH），不做全表或全未確認索引掃描（SCAN）。
        let explain = |sql: &str| -> String {
            let db = store.0.lock().unwrap();
            let mut stmt = db.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
            let lines: Vec<String> = stmt
                .query_map([], |row| row.get::<_, String>(3))
                .unwrap()
                .map(|r| r.unwrap())
                .collect();
            lines.join(" | ")
        };
        let p_keys = explain(
            "SELECT event_key, source, kind, dispatch_kind, preface_json
             FROM session_message_origins
             WHERE conversation_id IS NOT NULL AND conversation_id='conv-idx'
               AND event_key IS NOT NULL AND event_key IN ('user:u-0','user:u-1')",
        );
        assert!(
            p_keys.contains("SEARCH") && p_keys.contains("idx_message_origins_unique_event"),
            "load_confirmed_for_keys 應走唯一索引定位：{p_keys}"
        );
        let p_sess = explain(
            "SELECT id FROM session_message_origins
             WHERE session_id='s-idx' AND confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at>=100",
        );
        assert!(
            p_sess.contains("SEARCH") && p_sess.contains("idx_message_origins_pending_session"),
            "待配對 session 支路應走部分索引定位：{p_sess}"
        );
        let p_conv = explain(
            "SELECT id FROM session_message_origins
             WHERE conversation_id IS NOT NULL AND conversation_id='conv-idx'
               AND confirmed_at IS NULL
               AND write_state IN ('writing','written','interrupted','partial')
               AND write_started_at>=100",
        );
        assert!(
            p_conv.contains("SEARCH") && p_conv.contains("idx_message_origins_pending_conv"),
            "待配對 conversation 支路應走部分索引定位：{p_conv}"
        );
        let p_recover = explain(
            "UPDATE session_message_origins SET write_state='interrupted' WHERE write_state='writing'",
        );
        assert!(
            p_recover.contains("USING INDEX idx_message_origins_writing"),
            "recover 應走 writing 部分索引而非掃描整張表：{p_recover}"
        );
    }

    #[test]
    fn cleanup_clears_cursors_expired_rows_and_session_deletion() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("cleanup.jsonl");
        std::fs::write(&path, "").unwrap();
        let t = now();

        // 1. 確認後 baseline 與 checkpoint 均清為 NULL。
        let baseline = replies::eof_cursor(&path).unwrap();
        let id = begin_raw(
            &store,
            "s-clean",
            Some("conv-clean"),
            None,
            "需要清理游标的消息",
            &QueuedOrigin::user_with_preface(
                vec![PrefaceKind::Briefing],
                "【Tap-Code 团队说明】秘密说明\n\n以下是用户的消息：".into(),
                "敏感正文内容".into(),
            ),
            Some(baseline),
            t,
        )
        .unwrap();
        finish(&store, &id, t + 5, None).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-clean", "at": t + 10, "text": "需要清理游标的消息"}),
        );
        assert!(
            observe(&store, "s-clean", "conv-clean", &path, t + 20, || Box::new(
                FakeUserParser
            ))
            .unwrap()
        );
        let (bl, cp): (Option<String>, Option<String>) = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT baseline, checkpoint FROM session_message_origins WHERE id=?1",
                [&id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert!(
            bl.is_none() && cp.is_none(),
            "確認後應清空 baseline 與 checkpoint"
        );

        // 2. recover 清理超過觀察窗的未確認列，保留觀察窗內的未確認列與已確認列。
        let stale_id = begin_raw(
            &store,
            "s-stale",
            Some("conv-stale"),
            None,
            "过期的未确认消息",
            &QueuedOrigin::user(),
            None,
            t.saturating_sub(PICKUP_WINDOW_MS + 60_000),
        )
        .unwrap();
        let live_id = begin_raw(
            &store,
            "s-live",
            Some("conv-live"),
            None,
            "仍在窗口内的消息",
            &QueuedOrigin::user(),
            None,
            t,
        )
        .unwrap();
        recover(&store).unwrap();
        assert!(
            row_state(&store, &stale_id).is_none(),
            "過期未確認列應已清理"
        );
        assert_eq!(row_state(&store, &live_id).unwrap().0, "interrupted");
        assert!(row_state(&store, &id).is_some(), "已確認列應保留");

        // 3. 刪除會話時一併清理 session_message_origins（含 preface_json 正文）與快取；
        //    若有取代的新會話共用同一對話，刪除舊會話暫保留，刪除最後一個會話時全清。
        let project = store
            .add_project("清理测试", dir.path().to_str().unwrap())
            .unwrap();
        let mk_session = |sid: &str| crate::storage::SessionInfo {
            id: sid.into(),
            project_id: project.id.clone(),
            title: sid.into(),
            agent: "claude".into(),
            executable: "claude".into(),
            args: vec![],
            created_at: t,
            status: "exited".into(),
            exit_code: Some(0),
            terminal_title: None,
            agent_session_id: Some("conv-clean".into()),
            replaces: None,
            worktree: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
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
        };
        store.save_session(&mk_session("s-clean")).unwrap();
        store.save_session(&mk_session("s-clean-next")).unwrap();
        store.delete_session("s-clean").unwrap();
        assert!(
            confirmed_for_key(&store, "conv-clean", "user:u-clean").is_some(),
            "仍有新會話共用同一個對話時，歷史來源標記應暫保留"
        );
        store.delete_session("s-clean-next").unwrap();
        let remaining: i64 = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM session_message_origins WHERE session_id IN ('s-clean','s-clean-next') OR conversation_id='conv-clean'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            remaining, 0,
            "最後一個共用對話的會話刪除後應清光所有來源與前言正文"
        );
        assert!(!session_has_pending(&store, "s-clean", now()));
    }

    #[test]
    fn first_input_checked_new_conversation_path() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let t = now();

        let first_cursor = attempts::Cursor {
            file: (0, 0),
            offset: 0,
            len: 0,
            skip_first: false,
            absent_path: None,
            first_input_checked: Some(false),
        };

        // 1. 新對話第一筆輸入相符 → 確認成功。
        let path_ok = dir.path().join("first-ok.jsonl");
        std::fs::write(&path_ok, "").unwrap();
        let id_ok = begin_raw(
            &store,
            "s-new-1",
            None,
            None,
            "新对话第一句",
            &QueuedOrigin::user(),
            Some(first_cursor.clone()),
            t,
        )
        .unwrap();
        finish(&store, &id_ok, t + 5, None).unwrap();
        append_line(
            &path_ok,
            &serde_json::json!({"kind": "user", "uuid": "u-first-ok", "at": t + 20, "text": "新对话第一句"}),
        );
        assert!(
            observe(&store, "s-new-1", "conv-new-1", &path_ok, t + 30, || {
                Box::new(FakeUserParser)
            })
            .unwrap()
        );
        assert!(confirmed_for_key(&store, "conv-new-1", "user:u-first-ok").is_some());

        // 2. 新對話第一筆輸入不相符 → 標記 first_input_checked = Some(true)，後續就算出現同文字也不認領。
        let path_miss = dir.path().join("first-miss.jsonl");
        std::fs::write(&path_miss, "").unwrap();
        let id_miss = begin_raw(
            &store,
            "s-new-2",
            None,
            None,
            "目标第一句",
            &QueuedOrigin::user(),
            Some(first_cursor),
            t,
        )
        .unwrap();
        finish(&store, &id_miss, t + 5, None).unwrap();
        append_line(
            &path_miss,
            &serde_json::json!({"kind": "user", "uuid": "u-other-first", "at": t + 10, "text": "别人先打的一句"}),
        );
        append_line(
            &path_miss,
            &serde_json::json!({"kind": "user", "uuid": "u-later-same", "at": t + 20, "text": "目标第一句"}),
        );
        assert!(
            !observe(&store, "s-new-2", "conv-new-2", &path_miss, t + 30, || {
                Box::new(FakeUserParser)
            })
            .unwrap()
        );
        assert!(load_confirmed(&store, "conv-new-2").is_empty());
    }

    #[test]
    fn real_codex_and_agy_parsers_match_and_attach_origins_and_doc_examples() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let t = now();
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

        // 1. Codex 真實解析器（無 uuid，靠行首 byte offset 建鍵），驗證超過 64 KiB 歷史在三種 Tail 視窗下皆對齊。
        let codex_path = dir.path().join("rollout-codex.jsonl");
        let mut f = std::fs::File::create(&codex_path).unwrap();
        let filler = "a".repeat(4_000);
        for i in 0..20u64 {
            writeln!(
                f,
                "{}",
                serde_json::json!({
                    "timestamp": iso(t.saturating_sub(100_000) + i * 100),
                    "type": "event_msg",
                    "payload": {"type": "agent_message", "message": format!("歷史回覆 {i}: {filler}")}
                })
            )
            .unwrap();
        }
        drop(f);

        let codex_msg = "【Tap-Code 团队通知】Codex 真实解析验证";
        let codex_baseline = replies::eof_cursor(&codex_path).unwrap();
        let cid = begin_raw(
            &store,
            "s-real-codex",
            Some("conv-real-codex"),
            Some("q-codex"),
            codex_msg,
            &QueuedOrigin::tapcode(TapCodeKind::Notice),
            Some(codex_baseline),
            t,
        )
        .unwrap();
        finish(&store, &cid, t + 5, None).unwrap();
        append_line(
            &codex_path,
            &serde_json::json!({
                "timestamp": iso(t + 20),
                "type": "event_msg",
                "payload": {"type": "user_message", "message": codex_msg}
            }),
        );
        assert!(observe(
            &store,
            "s-real-codex",
            "conv-real-codex",
            &codex_path,
            t + 40,
            || Box::new(crate::harness::codex::rollout::Parser::new(None))
        )
        .unwrap());

        for window_bytes in [8 * 1024u64, 64 * 1024, 1_500 * 1024] {
            let limits = transcript::Limits {
                window: window_bytes,
                ..transcript::Limits::default()
            };
            let mut page = transcript::read_with(
                &codex_path,
                transcript::Window::Tail,
                &limits,
                crate::harness::codex::rollout::Parser::new(None),
            )
            .unwrap();
            assert_eq!(page.events.len(), page.offsets.len());
            let keys = page_event_keys(&page);
            let confirmed = load_confirmed_for_keys(&store, "conv-real-codex", &keys);
            attach(&confirmed, &mut page);
            let user_origin = page.events.iter().find_map(|ev| match ev {
                Event::User { text, origin, .. } if text == codex_msg => origin.as_ref(),
                _ => None,
            });
            assert_eq!(
                user_origin.map(|o| (o.source, o.kind)),
                Some((OriginSource::Tapcode, Some(TapCodeKind::Notice))),
                "Codex 視窗 window={window_bytes} 應正確附掛 origin"
            );
        }

        // 2. Antigravity 真實解析器（USER_INPUT / USER_EXPLICIT，以 step_index 建鍵 user:step-0）。
        let agy_path = dir.path().join("agy-conv.jsonl");
        std::fs::write(&agy_path, "").unwrap();
        let agy_msg = "[团队任务 T99] 用真实 agy 解析器验证";
        let agy_baseline = replies::eof_cursor(&agy_path).unwrap();
        let aid = begin_raw(
            &store,
            "s-real-agy",
            Some("conv-real-agy"),
            Some("q-agy"),
            agy_msg,
            &QueuedOrigin::dispatch("assign"),
            Some(agy_baseline),
            t,
        )
        .unwrap();
        finish(&store, &aid, t + 5, None).unwrap();
        append_line(
            &agy_path,
            &serde_json::json!({
                "type": "USER_INPUT",
                "source": "USER_EXPLICIT",
                "status": "DONE",
                "step_index": 0,
                "created_at": iso(t + 20),
                "content": format!("<USER_REQUEST>\n{agy_msg}\n</USER_REQUEST>")
            }),
        );
        assert!(observe(
            &store,
            "s-real-agy",
            "conv-real-agy",
            &agy_path,
            t + 40,
            || Box::new(crate::harness::agy::parse::Parser::new(None))
        )
        .unwrap());
        let mut agy_page = transcript::read_with(
            &agy_path,
            transcript::Window::Tail,
            &transcript::Limits::default(),
            crate::harness::agy::parse::Parser::new(None),
        )
        .unwrap();
        let agy_keys = page_event_keys(&agy_page);
        let agy_confirmed = load_confirmed_for_keys(&store, "conv-real-agy", &agy_keys);
        attach(&agy_confirmed, &mut agy_page);
        match &agy_page.events[0] {
            Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("agy origin");
                assert_eq!(origin.source, OriginSource::Tapcode);
                assert_eq!(origin.kind, Some(TapCodeKind::Dispatch));
                assert_eq!(origin.dispatch_kind.as_deref(), Some("assign"));
            }
            other => panic!("unexpected agy event: {other:?}"),
        }

        // 3. 核對前言與正文分界 bodyStart 的精確位元組位移。
        assert_eq!(
            align_body_start_utf16(
                "【Tap-Code 团队说明】...\n\n以下是用户的消息：",
                "【Tap-Code 团队说明】...\n\n以下是用户的消息：\n请修复登录问题"
            ),
            Some(30)
        );
        assert_eq!(
            align_body_start_utf16(
                "【Tap-Code 团队规则】...\n\n【Tap-Code 角色说明】...\n\n以下是本次的消息：",
                "【Tap-Code 团队规则】...\n\n【Tap-Code 角色说明】...\n\n以下是本次的消息：\n[团队任务 T01] 实现登录接口"
            ),
            Some(50)
        );
    }

    #[test]
    fn delete_session_with_many_sessions_and_origins_finishes_quickly() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let project = store
            .add_project("性能测试", dir.path().to_str().unwrap())
            .unwrap();
        let t = now();
        let pad = "x".repeat(1_800);

        // 建立 600 個帶 ~2KB JSON 的會話與 3000 列來源記錄，驗證刪除目標會話不再跑相關子查詢掃表。
        let target_session = "sess-target";
        let target_conv = "conv-target";
        {
            let mut db = store.0.lock().unwrap();
            let tx = db.transaction().unwrap();
            {
                let mut ins_sess = tx
                    .prepare("INSERT INTO sessions (id, data) VALUES (?1, ?2)")
                    .unwrap();
                let mut ins_bind = tx
                    .prepare("INSERT INTO session_bindings (session_id, agent_session_id, at) VALUES (?1, ?2, ?3)")
                    .unwrap();
                for i in 0..600usize {
                    let sid = if i == 0 {
                        target_session.to_string()
                    } else {
                        format!("sess-other-{i}")
                    };
                    let conv = if i == 0 {
                        target_conv.to_string()
                    } else {
                        format!("conv-other-{i}")
                    };
                    let data = serde_json::json!({
                        "id": sid,
                        "projectId": project.id,
                        "title": format!("会话 {i} {pad}"),
                        "agent": "claude",
                        "executable": "claude",
                        "args": [],
                        "createdAt": t,
                        "status": "exited",
                        "agentSessionId": conv,
                    })
                    .to_string();
                    ins_sess.execute(params![sid, data]).unwrap();
                    ins_bind.execute(params![sid, conv, t]).unwrap();
                }
            }
            {
                let mut ins_origin = tx
                    .prepare(
                        "INSERT INTO session_message_origins (
                            id, session_id, conversation_id, source, digest,
                            write_started_at, write_state, confirmed_at, event_at, event_key
                        ) VALUES (?1, ?2, ?3, 'user', 'd', ?4, 'written', ?4, ?4, ?5)",
                    )
                    .unwrap();
                for i in 0..3_000u64 {
                    ins_origin
                        .execute(params![
                            format!("orig-{i}"),
                            target_session,
                            target_conv,
                            t + i,
                            format!("user:u-{i}")
                        ])
                        .unwrap();
                }
            }
            tx.commit().unwrap();
        }

        // 核對刪除用到的關鍵索引計畫。
        let explain = |sql: &str| -> String {
            let db = store.0.lock().unwrap();
            let mut stmt = db.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
            stmt.query_map([], |row| row.get::<_, String>(3))
                .unwrap()
                .map(|r| r.unwrap())
                .collect::<Vec<_>>()
                .join(" | ")
        };
        assert!(
            explain("SELECT 1 FROM session_bindings WHERE agent_session_id='conv-target'")
                .contains("idx_session_bindings_agent")
        );
        assert!(
            explain("DELETE FROM session_message_origins WHERE conversation_id IS NOT NULL AND conversation_id='conv-target'")
                .contains("idx_message_origins_conversation")
        );

        let started = std::time::Instant::now();
        store.delete_session(target_session).unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed < std::time::Duration::from_secs(1),
            "600 會話＋3000 來源列刪除耗時過長：{elapsed:?}"
        );
        let left: i64 = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM session_message_origins WHERE session_id=?1 OR conversation_id=?2",
                params![target_session, target_conv],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(left, 0);
    }

    #[test]
    fn sections_roundtrip_align_utf16_for_combined_standalone_and_user_typing_plain_head() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("sections.jsonl");
        std::fs::write(&path, "").unwrap();

        let utf16_slice = |text: &str, sec: &MessageSection| {
            let units: Vec<u16> = text.encode_utf16().collect();
            String::from_utf16(&units[sec.start..sec.end]).unwrap()
        };

        // 1. 多段合併：briefing + rules + role（含 emoji 代理對）+ 使用者正文。
        let s_brief = "【团队说明】协作指引 🚀";
        let s_rules = "【团队规则】提交前运行测试";
        let s_role = "【角色说明】负责后端接口";
        let user_preface = format!("{s_brief}\n\n{s_rules}\n\n{s_role}\n\n以下是用户的消息：");
        let user_body = "请修复登录问题";
        let user_full = format!("{user_preface}\n{user_body}");
        let meta_user = QueuedOrigin::user().with_preface_and_sections(
            vec![PrefaceKind::Briefing, PrefaceKind::Rules, PrefaceKind::Role],
            user_preface.clone(),
            user_body.to_string(),
            vec![
                StoredSection {
                    kind: TapCodeKind::Briefing,
                    text: s_brief.into(),
                },
                StoredSection {
                    kind: TapCodeKind::Rules,
                    text: s_rules.into(),
                },
                StoredSection {
                    kind: TapCodeKind::Role,
                    text: s_role.into(),
                },
            ],
        );

        // 2. 派工合併：rules + role + dispatch 正文。
        let d_rules = "【团队规则】不要推送远程";
        let d_role = "【角色说明】负责后端";
        let d_preface = format!("{d_rules}\n\n{d_role}\n\n以下是本次的消息：");
        let d_body = "[团队任务 T01] 实现登录接口";
        let d_full = format!("{d_preface}\n{d_body}");
        let meta_dispatch = QueuedOrigin::dispatch("assign").with_preface_and_sections(
            vec![PrefaceKind::Rules, PrefaceKind::Role],
            d_preface.clone(),
            d_body.to_string(),
            vec![
                StoredSection {
                    kind: TapCodeKind::Rules,
                    text: d_rules.into(),
                },
                StoredSection {
                    kind: TapCodeKind::Role,
                    text: d_role.into(),
                },
            ],
        );

        // 3. 單段團隊通知（新標頭）。
        let notice_text =
            "【团队通知】成员有新的进展（自动发送，不是用户的消息）：\n\n1. 任务 T01 已完成";
        let meta_notice = QueuedOrigin::tapcode(TapCodeKind::Notice);

        // 4. 使用者自己打「【团队通知】…」仍標成 user、不帶 kind / sections。
        let user_typed_plain = "【团队通知】请解释这条格式";
        let meta_typed = QueuedOrigin::user();

        let cases = [
            ("u-1", 10_000u64, user_full.as_str(), &meta_user),
            ("u-2", 10_100u64, d_full.as_str(), &meta_dispatch),
            ("u-3", 10_200u64, notice_text, &meta_notice),
            ("u-4", 10_300u64, user_typed_plain, &meta_typed),
        ];
        for (uuid, t, text, meta) in cases {
            let baseline = replies::eof_cursor(&path).unwrap();
            let id = begin_raw(
                &store,
                "s-sec",
                Some("conv-sec"),
                None,
                text,
                meta,
                Some(baseline),
                t,
            )
            .unwrap();
            finish(&store, &id, t + 5, None).unwrap();
            append_line(
                &path,
                &serde_json::json!({"kind": "user", "uuid": uuid, "at": t + 20, "text": text}),
            );
            assert!(
                observe(&store, "s-sec", "conv-sec", &path, t + 40, || Box::new(
                    FakeUserParser
                ))
                .unwrap()
            );
        }

        let confirmed = load_confirmed(&store, "conv-sec");
        let mut page = transcript::read_with(
            &path,
            transcript::Window::Tail,
            &transcript::Limits::default(),
            FakeUserParser,
        )
        .unwrap();
        attach(&confirmed, &mut page);
        assert_eq!(page.events.len(), 4);

        // 檢查 1：user + preface -> sections 僅列前言 3 段，且 UTF-16 切片（含 emoji）精準。
        let Event::User { text, origin, .. } = &page.events[0] else {
            panic!("expected user event");
        };
        let o0 = origin.as_ref().unwrap();
        assert_eq!(o0.source, OriginSource::User);
        assert!(o0.kind.is_none());
        let secs0 = o0.sections.as_ref().unwrap();
        assert_eq!(secs0.len(), 3);
        assert_eq!(secs0[0].kind, TapCodeKind::Briefing);
        assert_eq!(utf16_slice(text, &secs0[0]), s_brief);
        assert_eq!(secs0[1].kind, TapCodeKind::Rules);
        assert_eq!(utf16_slice(text, &secs0[1]), s_rules);
        assert_eq!(secs0[2].kind, TapCodeKind::Role);
        assert_eq!(utf16_slice(text, &secs0[2]), s_role);
        assert!(secs0[0].end < secs0[1].start && secs0[1].end < secs0[2].start);
        assert!(secs0[2].end < o0.preface.as_ref().unwrap().body_start.unwrap());

        // 檢查 2：dispatch + preface -> sections 含 rules, role, dispatch；dispatch.start == bodyStart。
        let Event::User { text, origin, .. } = &page.events[1] else {
            panic!("expected user event");
        };
        let o1 = origin.as_ref().unwrap();
        assert_eq!(o1.source, OriginSource::Tapcode);
        assert_eq!(o1.kind, Some(TapCodeKind::Dispatch));
        let secs1 = o1.sections.as_ref().unwrap();
        assert_eq!(secs1.len(), 3);
        assert_eq!(secs1[0].kind, TapCodeKind::Rules);
        assert_eq!(utf16_slice(text, &secs1[0]), d_rules);
        assert_eq!(secs1[1].kind, TapCodeKind::Role);
        assert_eq!(utf16_slice(text, &secs1[1]), d_role);
        assert_eq!(secs1[2].kind, TapCodeKind::Dispatch);
        assert_eq!(utf16_slice(text, &secs1[2]), d_body);
        assert_eq!(
            secs1[2].start,
            o1.preface.as_ref().unwrap().body_start.unwrap()
        );

        // 檢查 3：單段通知 -> Whole 覆蓋全文。
        let Event::User { text, origin, .. } = &page.events[2] else {
            panic!("expected user event");
        };
        let o2 = origin.as_ref().unwrap();
        assert_eq!(o2.source, OriginSource::Tapcode);
        assert_eq!(o2.kind, Some(TapCodeKind::Notice));
        let secs2 = o2.sections.as_ref().unwrap();
        assert_eq!(secs2.len(), 1);
        assert_eq!(secs2[0].kind, TapCodeKind::Notice);
        assert_eq!(secs2[0].start, 0);
        assert_eq!(secs2[0].end, text.encode_utf16().count());

        // 檢查 4：使用者自行輸入新標頭 -> user，無 kind／preface／sections。
        let Event::User { origin, .. } = &page.events[3] else {
            panic!("expected user event");
        };
        let o3 = origin.as_ref().unwrap();
        assert_eq!(o3.source, OriginSource::User);
        assert!(o3.kind.is_none());
        assert!(o3.preface.is_none());
        assert!(o3.sections.is_none());
    }

    #[test]
    fn detect_preface_kinds_recognizes_both_legacy_and_plain_headers_and_omits_corrupt_sections() {
        // 舊版帶產品名標頭（簡／繁）照舊認得。
        assert_eq!(
            detect_preface_kinds(
                "【Tap-Code 团队说明】...\n【Tap-Code 团队规则】...\n【Tap-Code 角色说明已更新】..."
            ),
            vec![
                PrefaceKind::Briefing,
                PrefaceKind::Rules,
                PrefaceKind::RoleUpdate
            ]
        );
        assert_eq!(
            detect_preface_kinds("【Tap-Code 團隊規則已更新】...\n【Tap-Code 團隊通知】..."),
            vec![PrefaceKind::RulesUpdate, PrefaceKind::Notice]
        );
        // 新版無產品名標頭（簡／繁）也認得。
        assert_eq!(
            detect_preface_kinds(
                "【团队说明】...\n【团队规则】...\n【角色说明】...\n【团队通知】..."
            ),
            vec![
                PrefaceKind::Briefing,
                PrefaceKind::Rules,
                PrefaceKind::Role,
                PrefaceKind::Notice
            ]
        );
        assert_eq!(
            detect_preface_kinds("【團隊規則已更新】...\n【角色說明已更新】..."),
            vec![PrefaceKind::RulesUpdate, PrefaceKind::RoleUpdate]
        );

        // 鄰接段落（拆段續段緊接下段標頭）可精準對齊，不互相覆蓋。
        let adj = "【附加内容（续）】【角色说明】负责后端";
        let aligned = align_sections_utf16(
            OriginSource::Tapcode,
            &StoredSections::Parts(vec![
                StoredSection {
                    kind: TapCodeKind::Continued,
                    text: "【附加内容（续）】".into(),
                },
                StoredSection {
                    kind: TapCodeKind::Role,
                    text: "【角色说明】负责后端".into(),
                },
            ]),
            adj,
        )
        .unwrap();
        assert_eq!(aligned.len(), 2);
        assert_eq!(aligned[0].start, 0);
        assert_eq!(aligned[0].end, "【附加内容（续）】".encode_utf16().count());
        assert_eq!(aligned[1].start, aligned[0].end);
        assert_eq!(aligned[1].end, adj.encode_utf16().count());

        // 若 CLI 大幅改寫文字導致任一段對不齊，保守省略 sections（不回傳部分區間）。
        assert!(align_sections_utf16(
            OriginSource::Tapcode,
            &StoredSections::Parts(vec![
                StoredSection {
                    kind: TapCodeKind::Rules,
                    text: "【团队规则】原文".into(),
                },
                StoredSection {
                    kind: TapCodeKind::Dispatch,
                    text: "[团队任务 T01] 原任务".into(),
                },
            ]),
            "【团队规则】原文\n\n被改写过的任务内容",
        )
        .is_none());
    }

    #[test]
    fn migrate_adds_sections_json_to_legacy_table_and_preserves_existing_rows() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("tap-code.sqlite3");
        {
            // 建立不含 sections_json 欄位的舊版表並插入一筆舊紀錄。
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                 INSERT INTO settings(key, value) VALUES ('message_origin.backfill.v1', '1');
                 CREATE TABLE session_message_origins (
                     id TEXT PRIMARY KEY,
                     session_id TEXT NOT NULL,
                     conversation_id TEXT,
                     queue_id TEXT,
                     source TEXT NOT NULL,
                     kind TEXT,
                     dispatch_kind TEXT,
                     preface_json TEXT,
                     digest TEXT NOT NULL,
                     baseline TEXT,
                     checkpoint TEXT,
                     write_started_at INTEGER NOT NULL,
                     write_finished_at INTEGER,
                     written_at INTEGER,
                     write_state TEXT NOT NULL DEFAULT 'writing',
                     confirmed_at INTEGER,
                     event_at INTEGER,
                     event_key TEXT
                 );
                 INSERT INTO session_message_origins (
                     id, session_id, conversation_id, source, kind, digest,
                     write_started_at, write_state, confirmed_at, event_at, event_key
                 ) VALUES (
                     'legacy-1', 's-old', 'conv-old', 'tapcode', 'notice', 'd',
                     1000, 'written', 1010, 1005, 'user:u-old'
                 );",
            )
            .unwrap();
        }
        let store = Store::open(dir.path()).unwrap();
        let got = confirmed_for_key(&store, "conv-old", "user:u-old").unwrap();
        assert_eq!(got.source, OriginSource::Tapcode);
        assert_eq!(got.kind, Some(TapCodeKind::Notice));
        assert!(got.sections.is_none(), "升級前的舊列不反推 sections");
        let resolved = got.resolve("【Tap-Code 团队通知】旧通知");
        assert!(resolved.sections.is_none());
    }

    #[test]
    fn attach_page_origins_caches_resolved_entries_without_sqlite_and_invalidates_on_observe() {
        use std::sync::atomic::Ordering;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let path = dir.path().join("origin-cache.jsonl");
        std::fs::write(&path, "").unwrap();
        let t0 = now();

        let preface = "【Tap-Code 团队说明】统筹说明\n\n以下是用户的消息：";
        let body = "请检查缓存命中";
        let combined = format!("{preface}\n{body}");

        let baseline = replies::eof_cursor(&path).unwrap();
        let send1 = begin_raw(
            &store,
            "s-cache",
            Some("conv-cache"),
            None,
            &combined,
            &QueuedOrigin::user_with_preface(
                vec![PrefaceKind::Briefing],
                preface.into(),
                body.into(),
            ),
            Some(baseline),
            t0,
        )
        .unwrap();
        finish(&store, &send1, t0 + 5, None).unwrap();

        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u1", "at": t0 + 20, "text": combined}),
        );
        // 同頁同時包含終端手打（無 origin 列）的訊息，確認 missing 非空時重複讀取同樣零次查庫。
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u-term", "at": t0 + 30, "text": "终端直接输入"}),
        );

        let read_raw_page = || {
            transcript::read_with(
                &path,
                transcript::Window::Tail,
                &transcript::Limits::default(),
                FakeUserParser,
            )
            .unwrap()
        };

        // 首次讀取：自動觸發 observe 配對 u1 並寫入已解析 LRU 快取。
        let observed_to = std::cell::Cell::new(None);
        let mut page1 = read_raw_page();
        attach_page_origins(
            &store,
            "s-cache",
            "conv-cache",
            &path,
            &observed_to,
            &mut page1,
            || Box::new(FakeUserParser),
        );
        match &page1.events[0] {
            Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("u1 origin");
                assert_eq!(origin.source, OriginSource::User);
                assert_eq!(origin.preface.as_ref().unwrap().body, body);
                assert!(origin.preface.as_ref().unwrap().body_start.is_some());
            }
            other => panic!("unexpected: {other:?}"),
        }
        match &page1.events[1] {
            Event::User { origin, .. } => assert!(origin.is_none()),
            other => panic!("unexpected: {other:?}"),
        }

        let queries_after_first = store.9.db_queries.load(Ordering::Relaxed);
        let hits_after_first = store.9.cache_hits.load(Ordering::Relaxed);

        // 重複 Window::Tail 讀取（包含跨請求新的 observed_to Cell）：直接命中 LRU，SQLite 查詢次數維持 0 新增。
        for _ in 0..3 {
            let fresh_observed = std::cell::Cell::new(None);
            let mut cached_page = read_raw_page();
            attach_page_origins(
                &store,
                "s-cache",
                "conv-cache",
                &path,
                &fresh_observed,
                &mut cached_page,
                || Box::new(FakeUserParser),
            );
            assert_eq!(cached_page.events, page1.events);
        }
        assert_eq!(
            store.9.db_queries.load(Ordering::Relaxed),
            queries_after_first,
            "重複讀取未變動的頁面不應再查詢 SQLite"
        );
        assert_eq!(
            store.9.cache_hits.load(Ordering::Relaxed),
            hits_after_first + 3
        );

        // 模擬外部／背景 observe 新確認一筆來源（修訂號遞增）：即使頁面鍵集合相同，下次讀取亦立即看到新確認結果、零舊快取殘留。
        let notice_text = "【团队通知】后台自动通知";
        let baseline2 = replies::eof_cursor(&path).unwrap();
        append_line(
            &path,
            &serde_json::json!({"kind": "user", "uuid": "u2", "at": t0 + 120, "text": notice_text}),
        );
        // 先在尚未 begin_raw 前讀一次含 u2 的頁面，讓 (rev_old, [u1, u-term, u2]) 進入快取（此時 u2 為無來源）。
        let mut before_observe_page = read_raw_page();
        attach_page_origins(
            &store,
            "s-cache",
            "conv-cache",
            &path,
            &std::cell::Cell::new(None),
            &mut before_observe_page,
            || Box::new(FakeUserParser),
        );
        match &before_observe_page.events[2] {
            Event::User { origin, .. } => assert!(origin.is_none()),
            other => panic!("unexpected: {other:?}"),
        }

        // 接著由外部流程登記並執行 observe 確認 u2。
        let rev_before = revision(&store);
        let send2 = begin_raw(
            &store,
            "s-cache",
            Some("conv-cache"),
            None,
            notice_text,
            &QueuedOrigin::tapcode(TapCodeKind::Notice),
            Some(baseline2),
            t0 + 100,
        )
        .unwrap();
        finish(&store, &send2, t0 + 105, None).unwrap();
        assert!(
            observe(&store, "s-cache", "conv-cache", &path, t0 + 150, || {
                Box::new(FakeUserParser)
            })
            .unwrap()
        );
        assert!(revision(&store) > rev_before);

        let mut after_observe_page = read_raw_page();
        attach_page_origins(
            &store,
            "s-cache",
            "conv-cache",
            &path,
            &std::cell::Cell::new(None),
            &mut after_observe_page,
            || Box::new(FakeUserParser),
        );
        match &after_observe_page.events[2] {
            Event::User { origin, .. } => {
                let origin = origin.as_ref().expect("u2 newly confirmed origin");
                assert_eq!(origin.source, OriginSource::Tapcode);
                assert_eq!(origin.kind, Some(TapCodeKind::Notice));
            }
            other => panic!("unexpected: {other:?}"),
        }
    }
}
