use crate::review::Review;
use anyhow::{bail, Context, Result};
use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    path::Path,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::{SystemTime, UNIX_EPOCH},
};
use subtle::ConstantTimeEq;
use uuid::Uuid;

/// 項目名稱：去掉頭尾空白，1–100 字。
fn project_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 100 {
        bail!("请输入 1–100 字的项目名称");
    }
    Ok(name.to_string())
}

/// 通知渠道變動修訂號（新增、編輯、刪除與更新最近一次發送結果）：事件連線按需推送。
static CHANNELS_REVISION: AtomicU64 = AtomicU64::new(0);

pub fn channels_revision() -> u64 {
    CHANNELS_REVISION.load(Ordering::Relaxed)
}

fn bump_channels() {
    CHANNELS_REVISION.fetch_add(1, Ordering::Relaxed);
    crate::events::notify();
}

const CRED_CACHE_TTL: std::time::Duration = std::time::Duration::from_secs(2);

struct CredSnapshot {
    generation: u64,
    data_version: i64,
    checked_at: std::time::Instant,
    entries: std::collections::HashMap<String, Option<u64>>,
    negative: std::collections::HashSet<String>,
}

#[derive(Default)]
struct CredCache {
    generation: AtomicU64,
    map: std::sync::RwLock<Option<CredSnapshot>>,
}

/// 資料庫，加上加密訪問凭据的值用的鑰匙（存在資料目錄的 credential.key），與項目清單改過幾次
/// （新增、改名、移除；事件通道看到變了就把新的清單推給頁面）。
pub struct Store(
    pub Mutex<Connection>,
    [u8; 32],
    AtomicU64,
    AtomicU64,
    AtomicU64,
    pub(crate) AtomicU64,
    pub(crate) Mutex<Option<std::collections::HashSet<String>>>,
    CredCache,
    AtomicU64,
    pub(crate) crate::message_origin::OriginCache,
    pub(crate) crate::teams::flow::DiagramCache,
);

const MEMORY_GUARD_KEY: &str = "memory_guard.v1";
const MEMORY_GUARD_AGE: u64 = 30 * 24 * 60 * 60 * 1000;
const RELAY_ADMIN_KEY: &str = "allow_relay_admin";

pub(crate) struct GuardWrite {
    pub inserted: bool,
    pub changed: Option<crate::memory_guard::incidents::Incident>,
    pub new_signaled: bool,
}

/// 驗證通過的憑據：直接用訪問凭据（token），或用它登入後換到的裝置憑據。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Credential {
    /// 這把憑據的 ID（裝置或 token 的）：推送訂閱、連線中途的撤銷檢查都綁在它上面。
    pub id: String,
    /// 它來自哪個 token（直接用 token 時就是它自己）。
    pub token_id: String,
    /// 裝置憑據（不是 token 本身）。
    pub device: bool,
}

/// 裝置名稱最多幾個字。
const DEVICE_NAME_LIMIT: usize = 60;
/// 記下的瀏覽器（User-Agent）最多幾個字。
const AGENT_LIMIT: usize = 300;

/// 32 個隨機位元組的十六進位（token 與裝置憑據都是 64 個字元）。
fn random_secret() -> String {
    let mut random = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut random);
    random.iter().map(|b| format!("{b:02x}")).collect()
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Project {
    pub id: String,
    pub name: String,
    pub path: String,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub agent: String,
    pub executable: String,
    pub args: Vec<String>,
    pub created_at: u64,
    pub status: String,
    pub exit_code: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_title: Option<String>,
    /// 原生 CLI 的對話 ID（目前只有 Claude Code）；舊資料沒有這個欄位。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    /// 由「恢復」從哪個會話接續而來；清單只顯示最新的那一個。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replaces: Option<String>,
    /// 在自己的 git worktree 裡工作（見 `worktree`）；舊資料與一般會話沒有這個欄位。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<crate::worktree::Worktree>,
    /// 會話另選的工作目錄；未指定時沿用 worktree 或專案目錄，不更改同專案的其他會話。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<String>,
    /// 附屬終端所屬的主會話（右側欄「终端」分頁開的 shell）；一般會話與舊資料沒有這個欄位。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    /// 「多個方案比較」的一組（同一句話在幾個 worktree 各做一份，見新會話頁的方案數）：哪一組、
    /// 第幾個方案、一共幾個。恢復時沿用；一般會話與舊資料沒有這個欄位。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compare: Option<Compare>,
    /// 用設定 → Agent 的哪一組配置啟動的（終端與舊資料沒有）。恢復、分叉、重新連接沿用。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    /// 後端重啟時還在跑、被標成中斷的那一次啟動的時間（見 `booted_at`）：頁面照它認出「這次重啟
    /// 停掉的」，一鍵恢復。舊資料與不是重啟停掉的沒有。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interrupted_at: Option<u64>,
    /// 派工：從哪個會話派出來的（在那個會話的輸入卡把一件事交給新的會話做，自己留在原處）。頁面把
    /// 它掛在派它的會話底下；恢復時沿用。一般會話沒有。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
    /// 交叉審查：審查哪個會話的改動（在那個會話的目錄裡唯讀地看）。頁面把它的意見變成那個會話
    /// 「改动」裡的行內評論；恢復時沿用。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review_of: Option<String>,
    /// 定時任務：哪一個定時任務開的（見 automations.rs），收件匣照它列出；恢復時沿用。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub automation: Option<String>,
    /// 順便問：從 `origin` 分叉出來、唯讀地問一件事的會話。頁面把它的回答寫在派它的會話的輸入卡上方；
    /// 恢復時沿用，一般會話與舊資料沒有。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub aside: bool,
    /// 為節省記憶體而休眠結束的會話（頁面顯示已休眠，可隨時恢復對話）；一般結束與舊資料為 false。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub hibernated: bool,
    /// 所屬未歸檔團隊 ID；非團隊會話、已移出團隊的成員會話與已歸檔團隊的會話不帶。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub team_id: Option<String>,
    /// 所屬未歸檔團隊名稱。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub team_name: Option<String>,
    /// 在所屬團隊中的成員顯示名稱。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub member_name: Option<String>,
    /// 遠端副本會話所屬的來源擁有端內核標識（`A.backendId`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_backend_id: Option<String>,
    /// 遠端副本會話對應的來源擁有端本地項目 ID（`A.projectId`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_project_id: Option<String>,
    /// 遠端副本會話對應的共享資料夾 ID（`A.shareId`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pool_share_id: Option<String>,
    /// 遠端副本會話所在的執行端副本 ID（`B.replicaId`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pool_replica_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Compare {
    /// 這一組的 ID（同一組的會話一樣）。
    pub id: String,
    /// A、B、C；統籌的那一個是空字串。
    pub plan: String,
    /// 一共幾個方案（2 或 3）。
    pub plans: u8,
    /// 統籌各方案的會話（會話欄裡在方案上面那一列）：各方案做完後比較它們的改動，吸收各自的長處，
    /// 在自己的 worktree 裡做出最終版本。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub lead: bool,
    /// 統籌會話等各方案都做完第一輪才送出的那段話（見 queue.rs 的 `release_briefs`）；排進佇列後清掉。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brief: Option<String>,
}

/// 統籌會話等著送出的那段話最多幾個字（跟排隊的訊息一樣）。
const BRIEF_LIMIT: usize = 8000;

impl Compare {
    /// 從請求來的要照規矩：ID 只有英數與 -（最多 64 個字），一共 2～3 個方案，方案在其中；統籌的
    /// 不寫方案，等著送出的那段話只有統籌的有、不能是空的。
    pub fn valid(&self) -> bool {
        let id = !self.id.is_empty()
            && self.id.len() <= 64
            && self
                .id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-');
        let plan = if self.lead {
            self.plan.is_empty()
        } else {
            match self.plan.as_bytes() {
                [letter @ b'A'..=b'C'] => letter - b'A' < self.plans,
                _ => false,
            }
        };
        let brief = self.brief.as_deref().is_none_or(|text| {
            self.lead && !text.trim().is_empty() && text.chars().count() <= BRIEF_LIMIT
        });
        id && (2..=3).contains(&self.plans) && plan && brief
    }
}

/// 一台裝置的推送訂閱（瀏覽器 `PushSubscription` 的收件地址與金鑰）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PushSubscription {
    /// 推送服務給這台裝置的收件地址；本身就是憑據，不寫進日誌。
    pub endpoint: String,
    /// 裝置的 P-256 公鑰（base64url，未壓縮的 65 位元組）。
    pub p256dh: String,
    /// 裝置的驗證密鑰（base64url，16 位元組）。
    pub auth: String,
    /// 訂閱時的網頁來源（公開的 https 網址）；沒有另外設定聯絡方式時當作 VAPID 的 `sub`。
    pub origin: Option<String>,
}

/// 一個通知渠道存著的樣子（channels.rs 照它還原）：`secret` 已解密。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoredChannel {
    pub id: String,
    pub data: String,
    pub secret: String,
    pub last: Option<String>,
}

/// 本機 CLI 官方帳號中繼資料（不含任何登入包或憑據原文）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentAccountRow {
    pub id: String,
    pub cli: String,
    pub name: String,
    pub identity_key: Option<String>,
    pub format_version: u32,
    pub status: String,
    /// `default`（原生預設目錄）| `profile`（獨立設定檔目錄）| `legacy`（舊版 login.pack 待重登）
    pub storage_mode: String,
    pub created_at: u64,
    pub last_seen_at: u64,
    pub updated_at: u64,
}

/// 每個 CLI 原生登入槽目前記錄的狀態與世代。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentAccountSlotRow {
    pub cli: String,
    pub active_account_id: Option<String>,
    pub generation: u64,
    pub last_fingerprint: Option<String>,
    pub updated_at: u64,
}

/// 帳號切換交易的 write-ahead journal（只存 ID、階段、指紋與備份參照，不存憑據原文）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentAccountJournalRow {
    pub id: String,
    pub cli: String,
    pub slot_key: String,
    pub stage: String,
    pub from_account_id: Option<String>,
    pub to_account_id: String,
    pub expected_from_fp: Option<String>,
    pub expected_to_fp: String,
    pub from_identity_key: Option<String>,
    pub to_identity_key: Option<String>,
    pub backup_id: Option<String>,
    pub scope_backup_id: Option<String>,
    /// 若切換前原 active 帳號已在外部登出，記下其 ID，提交時標成 `logged_out`。
    pub logged_out_account_id: Option<String>,
    /// `from_account_id` 是否為本次交易首次自動收錄而建立（早期回滾時應刪除，避免孤兒列）。
    pub from_is_new: bool,
    pub note: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

/// 每個憑據最多保留幾份推送訂閱。
const PUSH_PER_TOKEN: i64 = 5;

/// 現在還能用的憑據（訪問凭据與用它登入的裝置）的 id，`?1` 是現在的時間（毫秒）：和
/// `authenticate`、`credential_exists` 同一個有效期判斷，推送的訂閱照這個篩。
macro_rules! live_credentials {
    () => {
        "SELECT id FROM tokens WHERE expires_at IS NULL OR expires_at>?1 UNION ALL SELECT d.id FROM devices d JOIN tokens t ON t.id=d.token_id WHERE t.expires_at IS NULL OR t.expires_at>?1"
    };
}

fn push_subscription_row(row: &rusqlite::Row) -> rusqlite::Result<PushSubscription> {
    Ok(PushSubscription {
        endpoint: row.get(0)?,
        p256dh: row.get(1)?,
        auth: row.get(2)?,
        origin: row.get(3)?,
    })
}

/// 加密訪問凭据的值用的鑰匙：資料目錄的 credential.key（0600，Windows 只給目前使用者的 ACL），第一次用時產生。只拿到資料庫
/// （例如備份外流）解不開；伺服器本身被拿走則兩者都在，所以值得照密碼一樣保護資料目錄。
fn credential_key(directory: &Path) -> Result<[u8; 32]> {
    use std::io::Write;
    let path = directory.join("credential.key");
    for _ in 0..2 {
        if let Ok(bytes) = std::fs::read(&path) {
            if let Ok(key) = <[u8; 32]>::try_from(bytes.as_slice()) {
                return Ok(key);
            }
            bail!("credential.key 损坏，无法解开已保存的访问凭据");
        }
        let mut key = [0u8; 32];
        rand::rngs::OsRng.fill_bytes(&mut key);
        match crate::system::access::private_file(&path) {
            Ok(mut file) => {
                file.write_all(&key)?;
                file.sync_all()?;
                return Ok(key);
            }
            // 同時有另一個在建：讀它建好的。
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error.into()),
        }
    }
    bail!("无法建立 credential.key")
}

/// 這次後端啟動的時間（毫秒，啟動時標成中斷的會話記著它）：頁面拿它跟會話的 `interrupted_at`
/// 比，認出這次重啟停掉的會話。第一次問的時候定下來（啟動時 `recover` 會先問）。
pub fn booted_at() -> u64 {
    static BOOTED: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    *BOOTED.get_or_init(now)
}

pub fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

const WATCHDOG_DELIVERY_TABLES: &str = "
    CREATE TABLE IF NOT EXISTS team_watchdog_incidents (
        id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL,
        kind TEXT NOT NULL, since INTEGER NOT NULL, resolved_at INTEGER, data TEXT NOT NULL,
        episode INTEGER NOT NULL DEFAULT 1, UNIQUE(team_id,task_id,attempt_id,kind,episode)
    );
    CREATE TABLE IF NOT EXISTS team_watchdog_outbox (
        incident_id TEXT NOT NULL REFERENCES team_watchdog_incidents(id) ON DELETE CASCADE,
        team_id TEXT NOT NULL, created_at INTEGER NOT NULL, phase TEXT NOT NULL,
        queue_id TEXT, leader_id TEXT, queued_at INTEGER, started_at INTEGER, finished_at INTEGER,
        written_at INTEGER, acknowledged_at INTEGER, conversation_id TEXT, checkpoint TEXT,
        anchored INTEGER NOT NULL DEFAULT 0, digest TEXT, event_key TEXT,
        block_reason TEXT, eligible_at INTEGER, user_notified_at INTEGER,
        delivery_no INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(incident_id,delivery_no)
    );";

fn migrate_watchdog_outbox(conn: &Connection) -> Result<()> {
    let columns = conn
        .prepare("PRAGMA table_info(team_watchdog_incidents)")?
        .query_map([], |row| row.get::<_, String>(1))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let tx = conn.unchecked_transaction()?;
    let upgrade = !columns.is_empty() && !columns.iter().any(|name| name == "episode");
    let has_outbox: bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='team_watchdog_outbox')",[],|row|row.get(0))?;
    if upgrade {
        // 舊事故及其在途佇列編號一併保留。先移子表，最後也先刪子表，外鍵始終有效。
        if has_outbox {
            tx.execute_batch("ALTER TABLE team_watchdog_outbox RENAME TO watchdog_outbox_v1;")?;
        }
        tx.execute_batch("ALTER TABLE team_watchdog_incidents RENAME TO watchdog_incidents_v1;")?;
    }
    tx.execute_batch(WATCHDOG_DELIVERY_TABLES)?;
    if upgrade {
        tx.execute_batch(
            "INSERT INTO team_watchdog_incidents SELECT old.*,1 FROM watchdog_incidents_v1 old;",
        )?;
        if has_outbox {
            tx.execute_batch(
                "INSERT INTO team_watchdog_outbox SELECT old.*,0 FROM watchdog_outbox_v1 old;
            DROP TABLE watchdog_outbox_v1;",
            )?;
        }
        tx.execute_batch("DROP TABLE watchdog_incidents_v1;")?;
    }
    tx.execute_batch("CREATE INDEX IF NOT EXISTS team_watchdog_open ON team_watchdog_incidents(team_id,task_id) WHERE resolved_at IS NULL;
        CREATE UNIQUE INDEX IF NOT EXISTS team_watchdog_active_episode ON team_watchdog_incidents(team_id,task_id,attempt_id,kind) WHERE resolved_at IS NULL;
        CREATE INDEX IF NOT EXISTS team_watchdog_outbox_team ON team_watchdog_outbox(team_id,phase);
        CREATE INDEX IF NOT EXISTS team_watchdog_outbox_queue ON team_watchdog_outbox(queue_id);
        CREATE INDEX IF NOT EXISTS team_watchdog_outbox_leader ON team_watchdog_outbox(leader_id,phase);")?;
    tx.commit()?;
    Ok(())
}

pub(crate) const MEMBER_COLOR_COUNT: usize = 8;

/// 挑選成員固定顏色編號（0–7）：優先取目前無人使用的最小號；8 個都用到時取使用人數最少、號碼最小的。
pub(crate) fn pick_member_color_index(counts: &[usize; MEMBER_COLOR_COUNT]) -> u8 {
    (0..MEMBER_COLOR_COUNT)
        .min_by_key(|&idx| (counts[idx], idx))
        .unwrap_or(0) as u8
}

/// 依團隊現有成員（排除統籌與臨時統籌）的使用人數挑選下一位成員的固定顏色編號。
pub(crate) fn next_team_member_color_index(conn: &Connection, team_id: &str) -> Result<u8> {
    let mut counts = [0usize; MEMBER_COLOR_COUNT];
    let mut stmt = conn.prepare(
        "SELECT color_index FROM team_members
         WHERE team_id = ?1 AND role NOT IN ('leader', 'acting_leader') AND color_index IS NOT NULL",
    )?;
    for row in stmt.query_map([team_id], |row| row.get::<_, i64>(0))? {
        let idx = row?;
        if (0..MEMBER_COLOR_COUNT as i64).contains(&idx) {
            counts[idx as usize] += 1;
        }
    }
    Ok(pick_member_color_index(&counts))
}

/// 升級舊資料庫時按 `sort_order`、加入時間為缺少顏色編號的成員補號；統籌與臨時統籌維持 NULL，重複開啟不改已有編號。
fn backfill_team_member_colors(conn: &Connection) -> Result<()> {
    let tx = conn.unchecked_transaction()?;
    tx.execute(
        "UPDATE team_members SET color_index = NULL
         WHERE role IN ('leader', 'acting_leader')
            OR (color_index IS NOT NULL AND (color_index < 0 OR color_index >= ?1))",
        [MEMBER_COLOR_COUNT as i64],
    )?;
    let teams: Vec<String> = tx
        .prepare(
            "SELECT DISTINCT team_id FROM team_members
             WHERE role NOT IN ('leader', 'acting_leader') AND color_index IS NULL
             ORDER BY team_id ASC",
        )?
        .query_map([], |row| row.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if !teams.is_empty() {
        let mut used_stmt = tx.prepare(
            "SELECT color_index FROM team_members
             WHERE team_id = ?1 AND role NOT IN ('leader', 'acting_leader') AND color_index IS NOT NULL",
        )?;
        let mut missing_stmt = tx.prepare(
            "SELECT rowid FROM team_members
             WHERE team_id = ?1 AND role NOT IN ('leader', 'acting_leader') AND color_index IS NULL
             ORDER BY sort_order ASC, COALESCE(joined_at, 0) ASC, rowid ASC",
        )?;
        let mut update_stmt =
            tx.prepare("UPDATE team_members SET color_index = ?1 WHERE rowid = ?2")?;
        for team_id in teams {
            let mut counts = [0usize; MEMBER_COLOR_COUNT];
            for row in used_stmt.query_map([&team_id], |row| row.get::<_, i64>(0))? {
                let idx = row?;
                if (0..MEMBER_COLOR_COUNT as i64).contains(&idx) {
                    counts[idx as usize] += 1;
                }
            }
            let rowids: Vec<i64> = missing_stmt
                .query_map([&team_id], |row| row.get(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for rowid in rowids {
                let next = pick_member_color_index(&counts);
                counts[next as usize] += 1;
                update_stmt.execute(params![next as i64, rowid])?;
            }
        }
    }
    tx.commit()?;
    Ok(())
}

impl Store {
    pub fn open(directory: &Path) -> Result<Self> {
        std::fs::create_dir_all(directory)?;
        crate::system::access::set_mode(directory, 0o700)?;
        let database = directory.join("tap-code.sqlite3");
        let conn = Connection::open(&database)?;
        crate::system::access::set_mode(&database, 0o600)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.execute_batch("PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA temp_store=MEMORY;
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS memory_guard_events (
                event_id TEXT PRIMARY KEY, incident_id TEXT NOT NULL, at INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS memory_guard_incidents (
                incident_id TEXT PRIMARY KEY, session_id TEXT, updated_at INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS memory_guard_notices (
                incident_id TEXT PRIMARY KEY, outcome TEXT NOT NULL, at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS tokens (id TEXT PRIMARY KEY, label TEXT NOT NULL, hash BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS projects (id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL UNIQUE);
            CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS session_queues (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TRIGGER IF NOT EXISTS session_queue_ended AFTER UPDATE OF data ON sessions
                WHEN json_extract(NEW.data,'$.status') != 'running' BEGIN
                DELETE FROM session_queues WHERE id=NEW.id; END;
            CREATE TRIGGER IF NOT EXISTS session_queue_deleted AFTER DELETE ON sessions BEGIN
                DELETE FROM session_queues WHERE id=OLD.id; END;
            CREATE TABLE IF NOT EXISTS session_names (id TEXT PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS session_topics (id TEXT PRIMARY KEY, topic TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS session_pins (id TEXT PRIMARY KEY, at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS session_hidden (id TEXT PRIMARY KEY, at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS session_reviews (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS automations (id TEXT PRIMARY KEY, data TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS session_bindings (session_id TEXT NOT NULL, agent_session_id TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (session_id, agent_session_id));
            CREATE INDEX IF NOT EXISTS idx_session_bindings_agent ON session_bindings(agent_session_id);
            CREATE TABLE IF NOT EXISTS push_subscriptions (endpoint TEXT PRIMARY KEY, p256dh TEXT NOT NULL, auth TEXT NOT NULL, token_id TEXT NOT NULL, origin TEXT, at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, token_id TEXT NOT NULL, name TEXT NOT NULL, hash BLOB NOT NULL, agent TEXT, created_at INTEGER NOT NULL, seen_at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS servers (id TEXT PRIMARY KEY, data TEXT NOT NULL, secret BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS notify_channels (id TEXT PRIMARY KEY, data TEXT NOT NULL, secret BLOB NOT NULL, last TEXT);
            CREATE TABLE IF NOT EXISTS teams (id TEXT PRIMARY KEY, name TEXT NOT NULL, project_id TEXT NOT NULL, auto_worktree INTEGER NOT NULL DEFAULT 1, status TEXT NOT NULL DEFAULT 'active', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, idle_sleep_minutes INTEGER NOT NULL DEFAULT 10, notify_leader INTEGER NOT NULL DEFAULT 1, require_plan_approval INTEGER NOT NULL DEFAULT 0, rework_limit INTEGER NOT NULL DEFAULT 3);
            CREATE TABLE IF NOT EXISTS team_members (team_id TEXT NOT NULL, session_id TEXT NOT NULL, display_name TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'member', use_worktree INTEGER NOT NULL DEFAULT 1, sort_order INTEGER NOT NULL DEFAULT 0, agent TEXT NOT NULL DEFAULT 'claude', args_json TEXT NOT NULL DEFAULT '[]', profile TEXT, sleeping_at INTEGER, briefed_at INTEGER, color_index INTEGER, context_window INTEGER, PRIMARY KEY (team_id, session_id));
            CREATE TABLE IF NOT EXISTS team_leader_terms (
                term_id TEXT PRIMARY KEY, team_id TEXT NOT NULL, primary_session_id TEXT NOT NULL,
                deputy_session_id TEXT, phase TEXT NOT NULL, effective_holder_id TEXT, epoch INTEGER NOT NULL,
                until_ms INTEGER, manual_note TEXT NOT NULL DEFAULT '', return_note TEXT NOT NULL DEFAULT '',
                start_request_id TEXT NOT NULL, return_request_id TEXT, checkpoint_seq INTEGER NOT NULL DEFAULT 0,
                error_code TEXT, created_at INTEGER NOT NULL, started_at INTEGER, ended_at INTEGER,
                revision INTEGER NOT NULL DEFAULT 1, handoff_revision INTEGER NOT NULL DEFAULT 0
            );
            CREATE UNIQUE INDEX IF NOT EXISTS team_leader_one_open_term ON team_leader_terms(team_id) WHERE ended_at IS NULL;
            CREATE INDEX IF NOT EXISTS team_leader_term_epoch ON team_leader_terms(team_id,epoch DESC);
            CREATE TABLE IF NOT EXISTS team_leader_requests (
                team_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                term_id TEXT NOT NULL REFERENCES team_leader_terms(term_id), PRIMARY KEY (team_id,request_id)
            );
            CREATE TABLE IF NOT EXISTS team_leader_transfers (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, term_id TEXT NOT NULL, direction TEXT NOT NULL,
                source_session_id TEXT NOT NULL, epoch INTEGER NOT NULL, revision INTEGER NOT NULL, checkpoint_seq INTEGER NOT NULL,
                request_id TEXT NOT NULL, fingerprint TEXT NOT NULL, state TEXT NOT NULL, handoff_revision INTEGER NOT NULL,
                UNIQUE(team_id,request_id)
            );
            CREATE UNIQUE INDEX IF NOT EXISTS team_leader_transfer_open ON team_leader_transfers(team_id) WHERE state='frozen';
            CREATE UNIQUE INDEX IF NOT EXISTS team_leader_frozen_session ON team_leader_transfers(source_session_id) WHERE state='frozen';
            CREATE TABLE IF NOT EXISTS team_leader_transfer_items (
                team_id TEXT NOT NULL, term_id TEXT NOT NULL, direction TEXT NOT NULL, message_id TEXT NOT NULL,
                segment INTEGER NOT NULL, operation_id TEXT NOT NULL, ordinal INTEGER NOT NULL,
                queue_id TEXT NOT NULL, data TEXT NOT NULL, state TEXT NOT NULL, destination_session_id TEXT, original INTEGER NOT NULL,
                PRIMARY KEY(term_id,direction,message_id,segment)
            );
            CREATE INDEX IF NOT EXISTS team_leader_transfer_order ON team_leader_transfer_items(operation_id,state,ordinal);
            CREATE TABLE IF NOT EXISTS team_leader_notice_buffer (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, at INTEGER NOT NULL, data TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS team_leader_notice_buffer_team ON team_leader_notice_buffer(team_id);

            CREATE TABLE IF NOT EXISTS team_leader_handoffs (
                term_id TEXT NOT NULL, direction TEXT NOT NULL, revision INTEGER NOT NULL,
                team_id TEXT NOT NULL, as_of_seq INTEGER NOT NULL,
                source_session_id TEXT NOT NULL, target_session_id TEXT NOT NULL,
                note TEXT NOT NULL DEFAULT '', summary_json TEXT NOT NULL,
                snapshot_json TEXT NOT NULL, segments_json TEXT NOT NULL,
                last_segment_delivered_at INTEGER, last_segment_queue_id TEXT,
                accepted_at INTEGER, accepted_by TEXT, created_at INTEGER NOT NULL,
                PRIMARY KEY (term_id, direction, revision)
            );
            CREATE INDEX IF NOT EXISTS idx_team_leader_handoffs_team
                ON team_leader_handoffs(team_id, term_id, direction, revision DESC);
            CREATE TABLE IF NOT EXISTS team_leader_handoff_drafts (
                draft_id TEXT PRIMARY KEY, team_id TEXT NOT NULL, direction TEXT NOT NULL,
                term_id TEXT, author_session_id TEXT NOT NULL, epoch INTEGER NOT NULL,
                state TEXT NOT NULL, revision INTEGER NOT NULL, text TEXT NOT NULL DEFAULT '',
                error TEXT, prompt_queue_id TEXT, request_id TEXT, request_fingerprint TEXT,
                delivered_at INTEGER, expires_at INTEGER, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_team_leader_draft_current
                ON team_leader_handoff_drafts(team_id, direction);
            CREATE TABLE IF NOT EXISTS team_leader_handoff_draft_requests (
                team_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                response_json TEXT NOT NULL, created_at INTEGER NOT NULL,
                PRIMARY KEY (team_id, request_id)
            );
            CREATE TABLE IF NOT EXISTS team_leader_leave_work (
                operation_id TEXT PRIMARY KEY, team_id TEXT NOT NULL, launch_json TEXT, target_session_id TEXT,
                started_at INTEGER NOT NULL, queued_at INTEGER, last_queue_id TEXT, cleanup_session_id TEXT,
                segments INTEGER NOT NULL DEFAULT 0, delivered_segments INTEGER NOT NULL DEFAULT 0, writing_queue_id TEXT,
                target_owned INTEGER NOT NULL DEFAULT 0, last_progress_at INTEGER
            );
            CREATE TABLE IF NOT EXISTS team_leader_leave_results (
                team_id TEXT NOT NULL, term_id TEXT NOT NULL, at INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(team_id,term_id)
            );
            CREATE TABLE IF NOT EXISTS team_leader_return_due (
                team_id TEXT NOT NULL, term_id TEXT NOT NULL, until_ms INTEGER NOT NULL, PRIMARY KEY(term_id,until_ms)
            );
            CREATE TABLE IF NOT EXISTS team_leader_leave_receipts (
                team_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL, response_json TEXT NOT NULL, PRIMARY KEY(team_id,request_id)
            );
            CREATE TABLE IF NOT EXISTS team_tasks (id TEXT PRIMARY KEY, team_id TEXT NOT NULL, code TEXT NOT NULL, assignee_session_id TEXT, title TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', worktree_branch TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, requirement_id TEXT, batch_id TEXT, rework_of TEXT, next_hint TEXT, assigned_model TEXT, notify_progress INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS team_requirements (
                team_id TEXT NOT NULL, id TEXT NOT NULL, title TEXT NOT NULL, quote TEXT,
                status TEXT NOT NULL DEFAULT 'open', created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL, finished_at INTEGER,
                plan_required INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_batches (
                team_id TEXT NOT NULL, id TEXT NOT NULL, requirement_id TEXT, title TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'running', merged_commit TEXT,
                started_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, ended_at INTEGER,
                integrating_at INTEGER, integration_round INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_task_reviews (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL,
                reviewer_session_id TEXT, must_count INTEGER NOT NULL, should_count INTEGER NOT NULL,
                optional_count INTEGER NOT NULL, verdict TEXT NOT NULL, report_path TEXT,
                reason TEXT, created_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_team_task_reviews_task ON team_task_reviews(team_id, task_id);
            -- 統筹記下的計畫步驟與明確依賴（teams/flow_records.rs）：只供流程頁投影，排程不讀。
            CREATE TABLE IF NOT EXISTS team_flow_steps (
                team_id TEXT NOT NULL, id TEXT NOT NULL, requirement_id TEXT NOT NULL, stage TEXT NOT NULL,
                name TEXT, state TEXT NOT NULL DEFAULT 'planned', task_code TEXT,
                created_by TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_dependencies (
                team_id TEXT NOT NULL, id TEXT NOT NULL, before_ref TEXT NOT NULL, after_ref TEXT NOT NULL,
                kind TEXT NOT NULL DEFAULT 'requires', when_cond TEXT NOT NULL DEFAULT 'done',
                created_by TEXT, created_at INTEGER NOT NULL, removed_at INTEGER, removed_by TEXT,
                PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_waits (
                team_id TEXT NOT NULL, id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'decision',
                question TEXT NOT NULL, detail TEXT, options_json TEXT NOT NULL,
                source_session_id TEXT, source_seq INTEGER, state TEXT NOT NULL DEFAULT 'open',
                resolution_json TEXT, revision INTEGER NOT NULL DEFAULT 1,
                created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                resolved_at INTEGER, resolved_by TEXT, gate_json TEXT,
                PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_wait_targets (
                team_id TEXT NOT NULL, wait_id TEXT NOT NULL, target_ref TEXT NOT NULL,
                PRIMARY KEY (team_id, wait_id, target_ref)
            );
            CREATE TABLE IF NOT EXISTS team_wait_requests (
                team_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                response TEXT NOT NULL, created_at INTEGER NOT NULL,
                PRIMARY KEY (team_id, request_id)
            );
            -- 統筹記下的交付記錄（teams/flow_deliveries.rs）：只供流程頁投影，不改需求、批次與任務的狀態。
            CREATE TABLE IF NOT EXISTS team_deliveries (
                team_id TEXT NOT NULL, id TEXT NOT NULL, requirement_id TEXT NOT NULL, batch_id TEXT,
                kind TEXT NOT NULL, ref TEXT NOT NULL, note TEXT,
                created_by TEXT, created_at INTEGER NOT NULL,
                PRIMARY KEY (team_id, id)
            );
            CREATE TABLE IF NOT EXISTS team_task_attempts (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, task_id TEXT NOT NULL, session_id TEXT NOT NULL,
                queue_id TEXT NOT NULL, parent_attempt_id TEXT, kind TEXT NOT NULL, digest TEXT NOT NULL,
                queued_at INTEGER NOT NULL, write_started_at INTEGER, write_finished_at INTEGER, written_at INTEGER,
                write_state TEXT NOT NULL DEFAULT 'queued', conversation_id TEXT, baseline TEXT, checkpoint TEXT,
                confirmed_at INTEGER, event_at INTEGER, event_key TEXT, corroborated INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS team_attempt_task ON team_task_attempts(team_id,task_id);
            CREATE INDEX IF NOT EXISTS team_attempt_queue ON team_task_attempts(queue_id);
            CREATE INDEX IF NOT EXISTS team_attempt_observe ON team_task_attempts(session_id,write_state)
                WHERE confirmed_at IS NULL;
            CREATE INDEX IF NOT EXISTS team_attempt_digest ON team_task_attempts(session_id,digest);
            CREATE TABLE IF NOT EXISTS team_watchdog_wake (
                team_id TEXT PRIMARY KEY, leader_id TEXT NOT NULL, sleeping_at INTEGER NOT NULL,
                leadership_epoch INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS team_notice_round_receipts (
                team_id TEXT NOT NULL, task_id TEXT NOT NULL, cycle_id TEXT NOT NULL, conclusion_key TEXT NOT NULL,
                queue_id TEXT NOT NULL, delivered_at INTEGER NOT NULL, PRIMARY KEY(team_id,task_id,cycle_id,conclusion_key),
                UNIQUE(team_id,task_id,cycle_id,queue_id)
            );
            CREATE TABLE IF NOT EXISTS team_watchdog_work (
                attempt_id TEXT PRIMARY KEY, team_id TEXT NOT NULL, progress_at INTEGER, turn_open INTEGER NOT NULL DEFAULT 0,
                reply_key TEXT, report_kind TEXT, conclusion_key TEXT, inherits_input INTEGER NOT NULL DEFAULT 0, concluded_at INTEGER
            );
            CREATE TABLE IF NOT EXISTS team_watchdog_requests (
                team_id TEXT NOT NULL, request_id TEXT NOT NULL, fingerprint TEXT NOT NULL,
                response TEXT NOT NULL, PRIMARY KEY(team_id,request_id)
            );
            CREATE TABLE IF NOT EXISTS team_watchdog_reminders (
                team_id TEXT NOT NULL, attempt_id TEXT PRIMARY KEY, queue_id TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS team_watchdog_cycles (
                team_id TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL, cycle_id TEXT NOT NULL,
                PRIMARY KEY(team_id,task_id)
            );
            CREATE TABLE IF NOT EXISTS team_events (seq INTEGER PRIMARY KEY AUTOINCREMENT, team_id TEXT NOT NULL, kind TEXT NOT NULL, session_id TEXT, task_id TEXT, payload_json TEXT NOT NULL, created_at INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS team_reviews (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, member_session_id TEXT NOT NULL,
                reviewer_session_id TEXT NOT NULL, score INTEGER NOT NULL CHECK(score BETWEEN 0 AND 100),
                comment TEXT NOT NULL, created_at INTEGER NOT NULL, request_id TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_team_reviews_member ON team_reviews(team_id, member_session_id);
            CREATE TABLE IF NOT EXISTS team_review_requests (
                team_id TEXT NOT NULL, member_session_id TEXT NOT NULL, request_id TEXT NOT NULL,
                created_at INTEGER NOT NULL, PRIMARY KEY(team_id, member_session_id)
            );
            CREATE TABLE IF NOT EXISTS team_leader_review_requests (
                team_id TEXT NOT NULL, reviewer_session_id TEXT NOT NULL, target_session_id TEXT NOT NULL,
                target_role TEXT NOT NULL, term_id TEXT, request_id TEXT NOT NULL, created_at INTEGER NOT NULL,
                PRIMARY KEY(team_id, reviewer_session_id, target_session_id)
            );
            CREATE TABLE IF NOT EXISTS team_review_session_aliases (
                team_id TEXT NOT NULL, previous_id TEXT NOT NULL, current_id TEXT NOT NULL,
                PRIMARY KEY(team_id,previous_id)
            );
            CREATE INDEX IF NOT EXISTS idx_review_alias_current ON team_review_session_aliases(team_id,current_id);
            CREATE TABLE IF NOT EXISTS team_review_interviews (
                id TEXT PRIMARY KEY, team_id TEXT NOT NULL, target_session_id TEXT NOT NULL,
                target_role TEXT NOT NULL, review_ids_json TEXT NOT NULL, question TEXT, status TEXT NOT NULL,
                reply_text TEXT, created_at INTEGER NOT NULL, replied_at INTEGER
            );
            CREATE INDEX IF NOT EXISTS idx_team_review_interviews_target ON team_review_interviews(team_id,target_session_id);
            CREATE TABLE IF NOT EXISTS team_verify (id TEXT PRIMARY KEY, team TEXT NOT NULL, name TEXT NOT NULL, tree TEXT NOT NULL, resource TEXT NOT NULL, status TEXT NOT NULL, finished INTEGER, data TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS verify_cache ON team_verify(team,name,tree,status);
            CREATE INDEX IF NOT EXISTS verify_schedule ON team_verify(status,resource);
            CREATE INDEX IF NOT EXISTS idx_team_events_team_seq ON team_events(team_id, seq);
            CREATE INDEX IF NOT EXISTS idx_team_events_team_at ON team_events(team_id, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_events_team_kind_at ON team_events(team_id, kind, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_events_task_seq ON team_events(team_id, task_id, seq) WHERE task_id IS NOT NULL;
            CREATE TABLE IF NOT EXISTS agent_accounts (
                id TEXT PRIMARY KEY,
                cli TEXT NOT NULL,
                name TEXT NOT NULL,
                identity_key TEXT,
                format_version INTEGER NOT NULL,
                status TEXT NOT NULL,
                storage_mode TEXT NOT NULL DEFAULT 'legacy',
                created_at INTEGER NOT NULL,
                last_seen_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_agent_accounts_cli ON agent_accounts(cli);
            CREATE TABLE IF NOT EXISTS agent_account_slots (
                cli TEXT PRIMARY KEY,
                active_account_id TEXT,
                generation INTEGER NOT NULL DEFAULT 0,
                last_fingerprint TEXT,
                updated_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS agent_account_journals (
                id TEXT PRIMARY KEY,
                cli TEXT NOT NULL,
                slot_key TEXT NOT NULL,
                stage TEXT NOT NULL,
                from_account_id TEXT,
                to_account_id TEXT NOT NULL,
                expected_from_fp TEXT,
                expected_to_fp TEXT NOT NULL,
                from_identity_key TEXT,
                to_identity_key TEXT,
                backup_id TEXT,
                scope_backup_id TEXT,
                logged_out_account_id TEXT,
                from_is_new INTEGER NOT NULL DEFAULT 0,
                note TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_agent_account_journals_cli ON agent_account_journals(cli);
            CREATE TABLE IF NOT EXISTS pool_shares (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                path TEXT NOT NULL,
                root_dev INTEGER NOT NULL,
                root_ino INTEGER NOT NULL,
                root_ino_hi INTEGER NOT NULL DEFAULT 0,
                excludes TEXT NOT NULL DEFAULT '[]',
                use_gitignore INTEGER NOT NULL DEFAULT 0,
                state TEXT NOT NULL DEFAULT 'active',
                epoch INTEGER NOT NULL DEFAULT 1,
                head TEXT,
                applied_commit TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pool_share_branches (
                share_id TEXT NOT NULL REFERENCES pool_shares(id) ON DELETE CASCADE,
                epoch INTEGER NOT NULL,
                branch TEXT NOT NULL,
                tip TEXT NOT NULL,
                source_head TEXT,
                snapshot_at INTEGER NOT NULL,
                PRIMARY KEY (share_id, epoch, branch)
            );
            CREATE TABLE IF NOT EXISTS pool_peers (
                backend_id TEXT PRIMARY KEY,
                device_id TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL,
                version TEXT NOT NULL DEFAULT '',
                registered_at INTEGER NOT NULL,
                seen_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pool_grants (
                share_id TEXT NOT NULL,
                backend_id TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                PRIMARY KEY (share_id, backend_id)
            );
            CREATE TABLE IF NOT EXISTS pool_transactions (
                id TEXT PRIMARY KEY,
                share_id TEXT NOT NULL,
                state TEXT NOT NULL,
                resolution TEXT,
                old TEXT,
                new TEXT,
                backend_id TEXT,
                device_id TEXT,
                session TEXT,
                stream TEXT,
                items TEXT NOT NULL DEFAULT '[]',
                message TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_pool_transactions_share
                ON pool_transactions(share_id, created_at DESC, id DESC);
            CREATE INDEX IF NOT EXISTS idx_pool_transactions_stream
                ON pool_transactions(share_id, stream);
            CREATE TABLE IF NOT EXISTS pool_replicas (
                id TEXT PRIMARY KEY,
                server_id TEXT NOT NULL,
                folder_id TEXT NOT NULL,
                name TEXT NOT NULL,
                path TEXT NOT NULL,
                state TEXT NOT NULL DEFAULT 'not_cloned',
                epoch INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                cloned_at INTEGER,
                checked_at INTEGER
            );
            CREATE TABLE IF NOT EXISTS pool_pushes (
                stream TEXT PRIMARY KEY,
                replica_id TEXT NOT NULL,
                session TEXT,
                tx TEXT,
                state TEXT NOT NULL,
                message TEXT,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS pool_queued_pushes (
                replica_id TEXT PRIMARY KEY,
                commit_oid TEXT NOT NULL,
                branch TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                error TEXT
            );
            CREATE TABLE IF NOT EXISTS pool_owners (
                owner_backend_id TEXT PRIMARY KEY,
                public_key BLOB NOT NULL,
                device_id TEXT NOT NULL,
                name TEXT NOT NULL,
                version TEXT NOT NULL DEFAULT '',
                registered_at INTEGER NOT NULL,
                seen_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS session_launch_requests (
                scope TEXT NOT NULL,
                idempotency_key TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                session_id TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                PRIMARY KEY (scope, idempotency_key)
            );
            CREATE TABLE IF NOT EXISTS pool_executions (
                idempotency_key TEXT PRIMARY KEY,
                fingerprint TEXT NOT NULL,
                server_id TEXT NOT NULL,
                share_id TEXT NOT NULL,
                replica_id TEXT NOT NULL,
                remote_project_id TEXT NOT NULL,
                response_json TEXT NOT NULL,
                created_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS worktree_setup_trust (
                project_path TEXT PRIMARY KEY,
                commands_hash TEXT NOT NULL,
                approved_at INTEGER NOT NULL
            );")?;
        // 副本的畫面摘要與既有的 pool_shares 欄位擴充；既有共享保持 use_gitignore = 0（關閉）。
        for (table, columns) in [
            (
                "pool_shares",
                &[
                    ("branch", "TEXT"),
                    ("versioned", "INTEGER"),
                    ("format", "INTEGER NOT NULL DEFAULT 0"),
                    ("use_gitignore", "INTEGER NOT NULL DEFAULT 0"),
                    ("root_ino_hi", "INTEGER NOT NULL DEFAULT 0"),
                ][..],
            ),
            (
                "pool_replicas",
                &[
                    ("source_name", "TEXT NOT NULL DEFAULT ''"),
                    ("source_branch", "TEXT"),
                    ("source_versioned", "INTEGER"),
                    ("source_paused", "INTEGER"),
                    ("source_state", "TEXT"),
                    ("source_backend", "TEXT"),
                    ("source_device", "TEXT"),
                    ("source_epoch", "INTEGER"),
                    ("remote_head", "TEXT"),
                    ("branch", "TEXT"),
                    ("head", "TEXT"),
                    ("has_update", "INTEGER NOT NULL DEFAULT 0"),
                    ("error", "TEXT"),
                    ("needs_confirmation", "INTEGER NOT NULL DEFAULT 0"),
                    // 背景檢查問到來源有尚未快照的改動。
                    ("source_changed", "INTEGER NOT NULL DEFAULT 0"),
                ][..],
            ),
            ("pool_transactions", &[("branch", "TEXT")][..]),
            (
                "pool_pushes",
                &[
                    ("branch", "TEXT"),
                    ("commit_oid", "TEXT"),
                    ("items", "INTEGER"),
                    ("resolution", "TEXT"),
                ][..],
            ),
        ] {
            let existing = conn
                .prepare(&format!("PRAGMA table_info({table})"))?
                .query_map([], |row| row.get::<_, String>(1))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for (name, ty) in columns {
                if !existing.iter().any(|column| column == name) {
                    conn.execute(&format!("ALTER TABLE {table} ADD COLUMN {name} {ty}"), [])?;
                }
            }
        }
        conn.execute_batch("CREATE INDEX IF NOT EXISTS idx_pool_pushes_replica ON pool_pushes(replica_id,created_at DESC,stream DESC);")?;
        {
            let mut seen = std::collections::HashSet::new();
            let mut dup_ids = Vec::new();
            let mut stmt = conn.prepare(
                "SELECT id, source_backend, folder_id FROM pool_replicas
                 WHERE source_backend IS NOT NULL
                 ORDER BY CASE WHEN cloned_at IS NOT NULL THEN 0 ELSE 1 END, created_at ASC, rowid ASC",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })?;
            for (id, owner, folder) in rows.flatten() {
                if !seen.insert((owner, folder)) {
                    dup_ids.push(id);
                }
            }
            drop(stmt);
            for id in dup_ids {
                conn.execute("DELETE FROM pool_replicas WHERE id = ?1", [id])?;
            }
        }
        conn.execute_batch(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_pool_replicas_owner_share
                 ON pool_replicas(source_backend, folder_id)
                 WHERE source_backend IS NOT NULL;",
        )?;
        // 清理舊版 Windows 新增項目時由 canonicalize 寫入的 `\\?\` 擴展前綴，避免 cmd.exe 將工作目錄當成 UNC 退回 C:\Windows。
        {
            let mut stmt =
                conn.prepare("SELECT id, path FROM projects WHERE path LIKE '\\\\?\\%'")?;
            let updates: Vec<(String, String)> = stmt
                .query_map([], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                })?
                .filter_map(|row| row.ok())
                .filter_map(|(id, path)| {
                    let clean = crate::winpath::strip_verbatim(&path);
                    (clean.as_ref() != path).then(|| (id, clean.into_owned()))
                })
                .collect();
            drop(stmt);
            for (id, clean) in updates {
                conn.execute(
                    "UPDATE projects SET path=?2 WHERE id=?1",
                    params![id, clean],
                )?;
            }
        }
        let account_cols = conn
            .prepare("PRAGMA table_info(agent_accounts)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !account_cols.iter().any(|name| name == "storage_mode") {
            conn.execute(
                "ALTER TABLE agent_accounts ADD COLUMN storage_mode TEXT NOT NULL DEFAULT 'legacy'",
                [],
            )?;
        }
        let journal_cols = conn
            .prepare("PRAGMA table_info(agent_account_journals)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (column, kind) in [
            ("logged_out_account_id", "TEXT"),
            ("from_is_new", "INTEGER NOT NULL DEFAULT 0"),
        ] {
            if !journal_cols.iter().any(|name| name == column) {
                conn.execute(
                    &format!("ALTER TABLE agent_account_journals ADD COLUMN {column} {kind}"),
                    [],
                )?;
            }
        }
        // 舊資料庫的 tokens 沒有建立、使用時間與最近的瀏覽器：補上欄位（舊的列留空）。
        let columns = conn
            .prepare("PRAGMA table_info(tokens)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        // expires_at：有效到什麼時候（空的是永久）；secret：加密後的值（能在設定裡再看、再複製，
        // 早期建的沒有）。
        for (column, kind) in [
            ("created_at", "INTEGER"),
            ("used_at", "INTEGER"),
            ("agent", "TEXT"),
            ("expires_at", "INTEGER"),
            ("secret", "BLOB"),
            ("kind", "TEXT NOT NULL DEFAULT 'token'"),
        ] {
            if !columns.iter().any(|name| name == column) {
                conn.execute(
                    &format!("ALTER TABLE tokens ADD COLUMN {column} {kind}"),
                    [],
                )?;
            }
        }
        // 舊資料庫補齊團隊與成員設定；briefed_at 記錄首次說明，角色版本記錄哪次修改已排入佇列。
        // 恢復原對話保留版本，新對話清除首次說明標記，避免遺漏更新或重複附送。
        let team_cols = conn
            .prepare("PRAGMA table_info(teams)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        // notify_leader：成員做完一輪後自動通知統籌（teams.rs 的 `queue_notice`），舊的團隊預設打開。
        for (column, kind) in [
            ("idle_sleep_minutes", "INTEGER NOT NULL DEFAULT 10"),
            ("notify_leader", "INTEGER NOT NULL DEFAULT 1"),
            ("watchdog_profile", "TEXT NOT NULL DEFAULT 'standard'"),
            ("verify_request_revision", "INTEGER NOT NULL DEFAULT 0"),
            // 團隊規則（teams/rules.rs）：空的是舊團隊、照規則上線前的行為；版本每次修改加一。
            ("rules_json", "TEXT"),
            ("rules_version", "INTEGER NOT NULL DEFAULT 0"),
            ("require_plan_approval", "INTEGER NOT NULL DEFAULT 0"),
            ("rework_limit", "INTEGER NOT NULL DEFAULT 3"),
        ] {
            if !team_cols.iter().any(|name| name == column) {
                conn.execute(&format!("ALTER TABLE teams ADD COLUMN {column} {kind}"), [])?;
            }
        }
        let review_columns = conn
            .prepare("PRAGMA table_info(team_reviews)")?
            .query_map([], |r| r.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for column in ["reviewer_name", "target_role", "term_id"] {
            if !review_columns.iter().any(|c| c == column) {
                conn.execute(
                    &format!("ALTER TABLE team_reviews ADD COLUMN {column} TEXT"),
                    [],
                )?;
            }
        }
        migrate_watchdog_outbox(&conn)?;
        let work_cols = conn
            .prepare("PRAGMA table_info(team_watchdog_work)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !work_cols.iter().any(|name| name == "inherits_input") {
            conn.execute("ALTER TABLE team_watchdog_work ADD COLUMN inherits_input INTEGER NOT NULL DEFAULT 0",[])?;
            conn.execute(
                "UPDATE team_watchdog_work SET inherits_input=1 WHERE turn_open=1",
                [],
            )?;
        }
        if !work_cols.iter().any(|name| name == "concluded_at") {
            conn.execute(
                "ALTER TABLE team_watchdog_work ADD COLUMN concluded_at INTEGER",
                [],
            )?;
            conn.execute("UPDATE team_watchdog_work SET concluded_at=progress_at WHERE conclusion_key IS NOT NULL", [])?;
        }
        let member_cols = conn
            .prepare("PRAGMA table_info(team_members)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (column, kind) in [
            ("sort_order", "INTEGER NOT NULL DEFAULT 0"),
            ("private_review_turns", "INTEGER NOT NULL DEFAULT 0"),
            ("agent", "TEXT NOT NULL DEFAULT 'claude'"),
            ("args_json", "TEXT NOT NULL DEFAULT '[]'"),
            ("profile", "TEXT"),
            ("sleeping_at", "INTEGER"),
            ("briefed_at", "INTEGER"),
            ("joined_at", "INTEGER"),
            ("last_reply_key", "TEXT"),
            ("watchdog_progress_at", "INTEGER"),
            ("role_prompt", "TEXT"),
            ("role_prompt_version", "INTEGER NOT NULL DEFAULT 0"),
            ("role_prompt_sent_version", "INTEGER NOT NULL DEFAULT 0"),
            ("vacation_since", "INTEGER"),
            ("vacation_until", "INTEGER"),
            // 已送進成員 CLI 的團隊規則版本，落後 teams.rules_version 時下一次送任務或訊息重送。
            ("rules_sent_version", "INTEGER NOT NULL DEFAULT 0"),
            ("color_index", "INTEGER"),
            ("context_window", "INTEGER"),
        ] {
            if !member_cols.iter().any(|name| name == column) {
                conn.execute(
                    &format!("ALTER TABLE team_members ADD COLUMN {column} {kind}"),
                    [],
                )?;
            }
        }
        // 任務先排隊，成功送入 CLI 才記送達順序；舊的 running 任務仍以建立時間作為相容排序。
        conn.execute(
            "UPDATE team_members SET joined_at=?1 WHERE joined_at IS NULL",
            [now()],
        )?;
        backfill_team_member_colors(&conn)?;
        conn.execute(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_team_reply_key ON team_events(team_id, session_id, json_extract(payload_json,'$.key')) WHERE kind='reply'",
            [],
        )?;
        // 部分索引定義若與目前不一致（如舊版缺 json_valid 保護，或未將 kind／提醒標記放入等值前綴而遭
        // idx_team_events_team_kind_at 搶走查詢計畫），自動重建為最新定義；一致時保留原索引不重建。
        for (index_name, expected_sql) in [
            (
                "idx_team_task_progress",
                "CREATE INDEX idx_team_task_progress ON team_events(team_id, kind, seq) WHERE kind='task_progress' AND task_id IS NOT NULL",
            ),
            (
                "idx_team_conclusion_key",
                "CREATE UNIQUE INDEX idx_team_conclusion_key ON team_events(team_id, session_id, json_extract(payload_json,'$.replyKey')) WHERE kind='member_update' AND json_valid(payload_json) AND json_extract(payload_json,'$.replyKey') IS NOT NULL",
            ),
            (
                "idx_team_heartbeat_reminder",
                "CREATE INDEX idx_team_heartbeat_reminder ON team_events(team_id, kind, json_extract(payload_json,'$.heartbeatReminder'), task_id, json_extract(payload_json,'$.attemptId')) WHERE kind='system' AND json_valid(payload_json) AND json_extract(payload_json,'$.heartbeatReminder')=1",
            ),
        ] {
            let existing_sql: Option<String> = conn
                .query_row(
                    "SELECT sql FROM sqlite_master WHERE type='index' AND name=?1",
                    [index_name],
                    |row| row.get(0),
                )
                .optional()?;
            if existing_sql.as_deref() != Some(expected_sql) {
                if existing_sql.is_some() {
                    conn.execute(&format!("DROP INDEX {index_name}"), [])?;
                }
                conn.execute(expected_sql, [])?;
            }
        }
        let task_cols = conn
            .prepare("PRAGMA table_info(team_tasks)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (column, kind) in [
            ("queue_id", "TEXT"),
            ("delivered_at", "INTEGER"),
            ("finished_at", "INTEGER"),
            ("prompt", "TEXT"),
            ("requirement_id", "TEXT"),
            ("batch_id", "TEXT"),
            ("rework_of", "TEXT"),
            // 喚醒前檢查不通過、任務留在佇列時的原因（teams/admission.rs）。
            ("wait_reason", "TEXT"),
            // 統筹記下的階段與原名（teams/flow_records.rs）：只供流程頁投影，排程不讀。
            ("stage", "TEXT"),
            ("stage_name", "TEXT"),
            // 審查任務的審查對象（被審任務編號）：只供流程頁投影，排程不讀。
            ("review_of", "TEXT"),
            // 需求流程圖的下一步短提示與派工當下的成員模型快照。
            ("next_hint", "TEXT"),
            ("assigned_model", "TEXT"),
            // 統籌單獨開啟該任務的中途進度通知（預設 0 靜默）。
            ("notify_progress", "INTEGER NOT NULL DEFAULT 0"),
        ] {
            if !task_cols.iter().any(|name| name == column) {
                conn.execute(
                    &format!("ALTER TABLE team_tasks ADD COLUMN {column} {kind}"),
                    [],
                )?;
            }
        }
        let review_cols = conn
            .prepare("PRAGMA table_info(team_task_reviews)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !review_cols.iter().any(|col| col == "reason") {
            conn.execute("ALTER TABLE team_task_reviews ADD COLUMN reason TEXT", [])?;
        }
        let wait_cols = conn
            .prepare("PRAGMA table_info(team_waits)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !wait_cols.iter().any(|col| col == "gate_json") {
            conn.execute("ALTER TABLE team_waits ADD COLUMN gate_json TEXT", [])?;
        }
        let req_cols = conn
            .prepare("PRAGMA table_info(team_requirements)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !req_cols.iter().any(|col| col == "plan_required") {
            conn.execute(
                "ALTER TABLE team_requirements ADD COLUMN plan_required INTEGER NOT NULL DEFAULT 0",
                [],
            )?;
        }
        let attempt_cols = conn
            .prepare("PRAGMA table_info(team_task_attempts)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !attempt_cols.iter().any(|col| col == "body") {
            conn.execute("ALTER TABLE team_task_attempts ADD COLUMN body TEXT", [])?;
        }
        let wake_cols = conn
            .prepare("PRAGMA table_info(team_watchdog_wake)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !wake_cols.iter().any(|col| col == "leadership_epoch") {
            conn.execute("ALTER TABLE team_watchdog_wake ADD COLUMN leadership_epoch INTEGER NOT NULL DEFAULT 0", [])?;
        }
        // 批次最近一次改成整合中的時刻（頁面照它認出這批的驗證）；舊的批次沒有，留空。
        let batch_cols = conn
            .prepare("PRAGMA table_info(team_batches)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !batch_cols.iter().any(|col| col == "integrating_at") {
            conn.execute(
                "ALTER TABLE team_batches ADD COLUMN integrating_at INTEGER",
                [],
            )?;
        }
        // 批次第幾次轉入整合中（驗證照它認出本輪）；舊的批次之前整合過幾次沒有記錄，從 0 開始、不回填。
        if !batch_cols.iter().any(|col| col == "integration_round") {
            conn.execute(
                "ALTER TABLE team_batches ADD COLUMN integration_round INTEGER NOT NULL DEFAULT 0",
                [],
            )?;
        }
        let draft_cols = conn
            .prepare("PRAGMA table_info(team_leader_handoff_drafts)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !draft_cols.iter().any(|col| col == "delivered_at") {
            conn.execute(
                "ALTER TABLE team_leader_handoff_drafts ADD COLUMN delivered_at INTEGER",
                [],
            )?;
        }
        let work_cols = conn
            .prepare("PRAGMA table_info(team_leader_leave_work)")?
            .query_map([], |row| row.get::<_, String>(1))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if !work_cols.iter().any(|col| col == "last_progress_at") {
            conn.execute(
                "ALTER TABLE team_leader_leave_work ADD COLUMN last_progress_at INTEGER",
                [],
            )?;
            // 舊版只保留送達段數，無法還原最後一段的時間；給仍在等待下一段的組別一個完整期限。
            conn.execute("UPDATE team_leader_leave_work SET last_progress_at=?1 WHERE delivered_segments>0 AND delivered_segments<segments",[now()])?;
        }
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_team_tasks_queue ON team_tasks(queue_id)",
            [],
        )?;
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS team_watchdog_active_tasks ON team_tasks(team_id,status)
            WHERE status IN ('pending','running','waiting_approval','blocked');
            CREATE INDEX IF NOT EXISTS idx_team_tasks_team ON team_tasks(team_id, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_tasks_batch ON team_tasks(team_id, batch_id, status);
            CREATE INDEX IF NOT EXISTS idx_team_tasks_code ON team_tasks(team_id, code COLLATE NOCASE, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_tasks_member ON team_tasks(team_id, assignee_session_id, COALESCE(delivered_at, created_at), created_at)
            WHERE status<>'pending';
            CREATE INDEX IF NOT EXISTS idx_team_events_team_seq ON team_events(team_id, seq);
            CREATE INDEX IF NOT EXISTS idx_team_events_team_at ON team_events(team_id, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_events_team_kind_at ON team_events(team_id, kind, created_at);
            CREATE INDEX IF NOT EXISTS idx_team_events_task_seq ON team_events(team_id, task_id, seq) WHERE task_id IS NOT NULL;",
        )?;
        conn.execute(
            "INSERT OR IGNORE INTO settings VALUES ('backendId', ?1)",
            [Uuid::new_v4().to_string()],
        )?;
        // 舊版驗證失敗紀錄尚未寫入 data.failedTests 時，從本機驗證日誌一次回填失敗測試名稱。
        let _ = crate::teams::verify::backfill_failed_tests(&conn);
        crate::message_origin::migrate(&conn)?;
        let key = credential_key(directory)?;
        let store = Self(
            Mutex::new(conn),
            key,
            AtomicU64::new(0),
            AtomicU64::new(0),
            AtomicU64::new(0),
            AtomicU64::new(0),
            Mutex::new(None),
            CredCache::default(),
            AtomicU64::new(0),
            crate::message_origin::OriginCache::default(),
            crate::teams::flow::DiagramCache::default(),
        );
        if let Err(error) = crate::teams::migrate_session_teams(&store) {
            crate::log_warn!("回填会话所属团队字段失败：{error:#}");
        }
        Ok(store)
    }

    /// 把 WAL 的內容寫回主資料庫並截斷 WAL（正常停止時呼叫）。其他連線仍在讀寫而無法全部寫回時回錯誤。
    pub fn checkpoint(&self) -> Result<()> {
        let conn = self
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let busy: i64 = conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| row.get(0))?;
        if busy != 0 {
            bail!("数据库正被其他连接使用");
        }
        Ok(())
    }

    /// 以 HKDF-SHA256 從服務的 credential.key 衍生專用子金鑰（依 `info` 做用途隔離）。
    pub fn derive_key(&self, info: &[u8]) -> [u8; 32] {
        let hk = hkdf::Hkdf::<Sha256>::new(None, &self.1);
        let mut out = [0u8; 32];
        hk.expand(info, &mut out)
            .expect("32-byte HKDF-SHA256 output is always valid");
        out
    }

    pub fn backend_id(&self) -> Result<String> {
        Ok(self.0.lock().unwrap().query_row(
            "SELECT value FROM settings WHERE key='backendId'",
            [],
            |row| row.get(0),
        )?)
    }

    pub fn setting(&self, key: &str) -> Result<Option<String>> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .query_row("SELECT value FROM settings WHERE key=?1", [key], |row| {
                row.get(0)
            })
            .optional()?)
    }

    /// 寫入設定；`None` 刪除該項。
    pub fn set_setting(&self, key: &str, value: Option<&str>) -> Result<()> {
        let conn = self.0.lock().unwrap();
        match value {
            Some(value) => conn.execute(
                "INSERT INTO settings VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                params![key, value],
            )?,
            None => conn.execute("DELETE FROM settings WHERE key=?1", [key])?,
        };
        Ok(())
    }

    pub fn guidance_settings(&self) -> Result<crate::discovery::settings::Settings> {
        Self::read_guidance_settings(&self.0.lock().unwrap())
    }

    fn read_guidance_settings(conn: &Connection) -> Result<crate::discovery::settings::Settings> {
        let json: Option<String> = conn
            .query_row(
                "SELECT value FROM settings WHERE key=?1",
                [crate::discovery::settings::KEY],
                |row| row.get(0),
            )
            .optional()?;
        Ok(json
            .as_deref()
            .map(serde_json::from_str)
            .transpose()?
            .unwrap_or_default())
    }

    /// 相同的意圖不增加 revision；明示輪替或重選即使產生相同欄位仍算一次操作。
    pub fn cas_guidance_settings(
        &self,
        expected: u64,
        mut next: crate::discovery::settings::Settings,
        force: bool,
    ) -> Result<Option<crate::discovery::settings::Settings>> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let old = Self::read_guidance_settings(&tx)?;
        if old.revision != expected {
            return Ok(None);
        }
        next.revision = expected;
        if old == next && !force {
            return Ok(Some(old));
        }
        next.revision = expected.checked_add(1).context("连接设置版本已达上限")?;
        tx.execute("INSERT INTO settings VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", params![crate::discovery::settings::KEY, serde_json::to_string(&next)?])?;
        tx.commit()?;
        Ok(Some(next))
    }

    pub(crate) fn relay_admin_enabled(&self) -> bool {
        let conn = self.0.lock().unwrap();
        conn.query_row(
            "SELECT value FROM settings WHERE key=?1",
            [RELAY_ADMIN_KEY],
            |row| row.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
        .is_some_and(|raw| matches!(raw.trim(), "1" | "true"))
    }

    pub(crate) fn set_relay_admin_enabled(&self, enabled: bool) -> Result<()> {
        let conn = self.0.lock().unwrap();
        conn.execute(
            "INSERT INTO settings VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![RELAY_ADMIN_KEY, if enabled { "true" } else { "false" }],
        )?;
        Ok(())
    }

    pub(crate) fn memory_guard_settings(&self) -> Result<crate::memory_guard::api::Settings> {
        Self::read_memory_guard_settings(&self.0.lock().unwrap())
    }

    fn read_memory_guard_settings(conn: &Connection) -> Result<crate::memory_guard::api::Settings> {
        let value: Option<String> = conn
            .query_row(
                "SELECT value FROM settings WHERE key=?1",
                [MEMORY_GUARD_KEY],
                |row| row.get(0),
            )
            .optional()?;
        let settings: crate::memory_guard::api::Settings = value
            .as_deref()
            .map(serde_json::from_str)
            .transpose()?
            .unwrap_or_default();
        anyhow::ensure!(settings.validate(), "保存的内存保护阈值有误");
        Ok(settings)
    }

    pub(crate) fn save_memory_guard_settings(
        &self,
        request: crate::memory_guard::api::Settings,
    ) -> Result<Option<crate::memory_guard::api::Settings>> {
        anyhow::ensure!(request.validate(), "内存保护阈值有误");
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if Self::read_memory_guard_settings(&tx)?.revision() != request.revision() {
            return Ok(None);
        }
        let Some(next) = request.next() else {
            return Ok(None);
        };
        tx.execute("INSERT INTO settings VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", params![MEMORY_GUARD_KEY, serde_json::to_string(&next)?])?;
        tx.commit()?;
        Ok(Some(next))
    }

    pub(crate) fn prune_memory_guard(&self, at: u64) -> Result<()> {
        Self::prune_guard_rows(&self.0.lock().unwrap(), at)
    }

    fn prune_guard_rows(conn: &Connection, at: u64) -> Result<()> {
        let cutoff = at.saturating_sub(MEMORY_GUARD_AGE);
        conn.execute("DELETE FROM memory_guard_events WHERE at < ?1", [cutoff])?;
        conn.execute(
            "DELETE FROM memory_guard_incidents WHERE updated_at < ?1",
            [cutoff],
        )?;
        conn.execute("DELETE FROM memory_guard_notices WHERE at < ?1", [cutoff])?;
        conn.execute_batch(
            "DELETE FROM memory_guard_events WHERE event_id IN (
                SELECT event_id FROM memory_guard_events ORDER BY at DESC, event_id DESC LIMIT -1 OFFSET 200
             );
             DELETE FROM memory_guard_incidents WHERE incident_id IN (
                SELECT incident_id FROM memory_guard_incidents ORDER BY updated_at DESC, incident_id DESC LIMIT -1 OFFSET 200
             );
             DELETE FROM memory_guard_notices WHERE incident_id IN (
                SELECT incident_id FROM memory_guard_notices ORDER BY at DESC, incident_id DESC LIMIT -1 OFFSET 200
             );",
        )?;
        Ok(())
    }

    pub(crate) fn memory_guard_incidents(
        &self,
        session: Option<&str>,
        at: u64,
        limit: u32,
    ) -> Result<Vec<crate::memory_guard::incidents::Incident>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT data FROM memory_guard_incidents WHERE updated_at >= ?1 AND (?2 IS NULL OR session_id=?2) ORDER BY updated_at DESC, incident_id DESC LIMIT ?3")?;
        let rows = statement.query_map(
            params![at.saturating_sub(MEMORY_GUARD_AGE), session, limit.min(200)],
            |row| row.get::<_, String>(0),
        )?;
        rows.map(|row| Ok(serde_json::from_str(&row?)?)).collect()
    }

    pub(crate) fn record_memory_guard_event(
        &self,
        event: &crate::memory_guard::protocol::EventRecord,
        title: Option<String>,
        now: u64,
    ) -> Result<GuardWrite> {
        use crate::memory_guard::{incidents::Incident, protocol::sanitize_process_name};
        let empty = GuardWrite {
            inserted: false,
            changed: None,
            new_signaled: false,
        };
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if event.at_unix_ms < now.saturating_sub(MEMORY_GUARD_AGE) {
            // 已過保留期的未確認事件可 ACK，但不重新投影或通知。
            Self::prune_guard_rows(&tx, now)?;
            tx.commit()?;
            return Ok(empty);
        }
        let mut safe = event.clone();
        safe.detail = None;
        safe.process_name = safe.process_name.as_deref().map(sanitize_process_name);
        if tx.execute(
            "INSERT OR IGNORE INTO memory_guard_events VALUES (?1,?2,?3,?4)",
            params![
                event.event_id,
                event.incident_id,
                event.at_unix_ms,
                serde_json::to_string(&safe)?
            ],
        )? == 0
        {
            return Ok(empty);
        }
        let at = tx.query_row(
            "SELECT MIN(at) FROM memory_guard_events WHERE incident_id=?1",
            [&event.incident_id],
            |row| row.get(0),
        )?;
        let previous: Option<String> = tx
            .query_row(
                "SELECT data FROM memory_guard_incidents WHERE incident_id=?1",
                [&event.incident_id],
                |row| row.get(0),
            )
            .optional()?;
        let previous: Option<Incident> =
            previous.as_deref().map(serde_json::from_str).transpose()?;
        let changed = Incident::merge(event, previous.as_ref(), at, title)
            .filter(|item| Some(item) != previous.as_ref());
        if let Some(item) = &changed {
            tx.execute("INSERT INTO memory_guard_incidents VALUES (?1,?2,?3,?4) ON CONFLICT(incident_id) DO UPDATE SET session_id=excluded.session_id, updated_at=excluded.updated_at, data=excluded.data",
                params![item.incident_id, item.session_id, item.updated_at, serde_json::to_string(item)?])?;
        }
        Self::prune_guard_rows(&tx, now)?;
        let retained = changed.is_some()
            && tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM memory_guard_incidents WHERE incident_id=?1)",
                [&event.incident_id],
                |row| row.get::<_, bool>(0),
            )?;
        tx.commit()?;
        let new_signaled = changed.as_ref().is_some_and(|incident| {
            incident.outcome == crate::memory_guard::incidents::Outcome::Signaled
        }) && previous.as_ref().is_none_or(|incident| {
            incident.outcome != crate::memory_guard::incidents::Outcome::Signaled
        });
        Ok(GuardWrite {
            inserted: true,
            changed: changed.filter(|_| retained),
            new_signaled,
        })
    }

    /// 一次取得通知資格及最新卡片，避免延後的通知蓋過已寫入的終態。
    pub(crate) fn claim_memory_guard_notice(
        &self,
        expected: &crate::memory_guard::incidents::Incident,
        at: u64,
    ) -> Result<Option<crate::memory_guard::incidents::Incident>> {
        use crate::memory_guard::incidents::{Incident, Outcome};
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let Some(data): Option<String> = tx
            .query_row(
                "SELECT data FROM memory_guard_incidents WHERE incident_id=?1",
                [&expected.incident_id],
                |row| row.get(0),
            )
            .optional()?
        else {
            return Ok(None);
        };
        let current: Incident = serde_json::from_str(&data)?;
        if current.outcome != expected.outcome
            || current.action_id != expected.action_id
            || (current.outcome != Outcome::Signaled && current.updated_at != expected.updated_at)
        {
            return Ok(None);
        }
        let outcome = match current.outcome {
            Outcome::NoCandidate => "no_candidate",
            Outcome::Killed => "killed",
            _ => "reported",
        };
        let updated = tx.execute(
            "INSERT INTO memory_guard_notices VALUES (?1,?2,?3)
            ON CONFLICT(incident_id) DO UPDATE SET outcome=excluded.outcome, at=excluded.at
            WHERE memory_guard_notices.outcome='no_candidate' AND excluded.outcome='killed'",
            params![current.incident_id, outcome, at],
        )?;
        tx.commit()?;
        Ok((updated != 0).then_some(current))
    }

    /// 加密存著的設定（裡面可能有 API Key，例如 CLI 的環境變數）：跟訪問凭据的值一樣用
    /// credential.key 加密，只拿到資料庫解不開。
    pub fn secret_setting(&self, key: &str) -> Result<Option<String>> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let Some(text) = self.setting(key)? else {
            return Ok(None);
        };
        let sealed = STANDARD
            .decode(text)
            .map_err(|_| anyhow::anyhow!("保存的设置已损坏"))?;
        self.unseal(&sealed).map(Some)
    }

    /// 寫入加密的設定；`None` 刪除該項。
    pub fn set_secret_setting(&self, key: &str, value: Option<&str>) -> Result<()> {
        use base64::{engine::general_purpose::STANDARD, Engine};
        let sealed = value
            .map(|value| self.seal(value).map(|sealed| STANDARD.encode(sealed)))
            .transpose()?;
        self.set_setting(key, sealed.as_deref())
    }

    /// 連上的其他伺服器（設定的「服务器」，見 servers.rs）：資料是 JSON，照加入的順序。那台發給本機的
    /// 憑據跟訪問凭据的值一樣用 credential.key 加密，只拿到資料庫解不開。
    pub fn servers(&self) -> Result<Vec<String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT data FROM servers ORDER BY rowid")?;
        let rows = statement.query_map([], |row| row.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// 那台伺服器發給本機的憑據（解密後）。
    pub fn server_secret(&self, id: &str) -> Result<Option<String>> {
        let sealed: Option<Vec<u8>> = self
            .0
            .lock()
            .unwrap()
            .query_row("SELECT secret FROM servers WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .optional()?;
        sealed.map(|sealed| self.unseal(&sealed)).transpose()
    }

    /// 存一台伺服器與它發的憑據；同一個 ID 的（重新連接）整筆換掉。
    pub fn put_server(&self, id: &str, data: &str, secret: &str) -> Result<()> {
        let sealed = self.seal(secret)?;
        self.0.lock().unwrap().execute(
            "INSERT INTO servers VALUES (?1,?2,?3) ON CONFLICT(id) DO UPDATE SET data=excluded.data, secret=excluded.secret",
            params![id, data, sealed],
        )?;
        Ok(())
    }

    /// 換掉一台的資料與憑據（訪問凭据換成裝置憑據時）；這一台已經移除時不重新加回，傳回 false。
    pub fn replace_server(&self, id: &str, data: &str, secret: &str) -> Result<bool> {
        let sealed = self.seal(secret)?;
        Ok(self.0.lock().unwrap().execute(
            "UPDATE servers SET data=?2, secret=?3 WHERE id=?1",
            params![id, data, sealed],
        )? > 0)
    }

    /// 只換資料（名稱），憑據不動；傳回有沒有這一台。
    pub fn update_server(&self, id: &str, data: &str) -> Result<bool> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .execute("UPDATE servers SET data=?2 WHERE id=?1", params![id, data])?
            > 0)
    }

    pub fn remove_server(&self, id: &str) -> Result<bool> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM servers WHERE id=?1", [id])?
            > 0)
    }

    /// 通知渠道（設定 → 通知，見 channels.rs），照加入的順序。網址與密鑰（`secret`，JSON）跟訪問凭据的值一樣
    /// 用 credential.key 加密，只拿到資料庫解不開；`last` 是最近一次送出的結果（JSON）。
    pub fn notify_channels(&self) -> Result<Vec<StoredChannel>> {
        let rows = {
            let conn = self.0.lock().unwrap();
            let mut statement =
                conn.prepare("SELECT id,data,secret,last FROM notify_channels ORDER BY rowid")?;
            let rows = statement.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Vec<u8>>(2)?,
                    row.get::<_, Option<String>>(3)?,
                ))
            })?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        rows.into_iter()
            .map(|(id, data, sealed, last)| {
                Ok(StoredChannel {
                    id,
                    data,
                    secret: self.unseal(&sealed)?,
                    last,
                })
            })
            .collect()
    }

    /// 存一個通知渠道；同一個 ID 的只換資料與網址、密鑰，最近一次的結果留著。
    pub fn put_notify_channel(&self, id: &str, data: &str, secret: &str) -> Result<()> {
        let sealed = self.seal(secret)?;
        self.0.lock().unwrap().execute(
            "INSERT INTO notify_channels (id,data,secret) VALUES (?1,?2,?3) ON CONFLICT(id) DO UPDATE SET data=excluded.data, secret=excluded.secret",
            params![id, data, sealed],
        )?;
        bump_channels();
        Ok(())
    }

    /// 記下最近一次送出的結果；傳回有沒有這個渠道（送的時候被刪了就沒有）。
    pub fn set_notify_channel_last(&self, id: &str, last: &str) -> Result<bool> {
        let updated = self.0.lock().unwrap().execute(
            "UPDATE notify_channels SET last=?2 WHERE id=?1",
            params![id, last],
        )? > 0;
        if updated {
            bump_channels();
        }
        Ok(updated)
    }

    pub fn remove_notify_channel(&self, id: &str) -> Result<bool> {
        let removed = self
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM notify_channels WHERE id=?1", [id])?
            > 0;
        if removed {
            bump_channels();
        }
        Ok(removed)
    }

    pub fn create_token(&self, label: &str) -> Result<serde_json::Value> {
        self.create_token_with(label, None)
    }

    /// 部署時只交付一次；連已過期的憑據也算存在，不在查庫出錯時另發。
    pub fn bootstrap_token(&self) -> Result<Option<String>> {
        const KEY: &str = "install.initial_credential_issued.v1";
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let occupied: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM tokens) OR EXISTS(SELECT 1 FROM devices)
             OR EXISTS(SELECT 1 FROM settings WHERE key=?1)",
            [KEY],
            |row| row.get(0),
        )?;
        if occupied {
            return Ok(None);
        }
        let token = random_secret();
        let hash = Sha256::digest(token.as_bytes());
        tx.execute(
            "INSERT INTO tokens (id,label,hash,created_at,secret) VALUES (?1,?2,?3,?4,?5)",
            params![
                Uuid::new_v4().to_string(),
                "初始访问凭据",
                hash.as_slice(),
                now() as i64,
                self.seal(&token)?
            ],
        )?;
        tx.execute("INSERT INTO settings (key,value) VALUES (?1,'1')", [KEY])?;
        tx.commit()?;
        self.invalidate_credentials();
        Ok(Some(token))
    }

    /// 新建訪問凭据：`expires_at`（毫秒）之後不能再用，None 是永久。值加密後存著，之後還能在
    /// 設定裡再看、再複製；資料庫裡比對用的照舊只有雜湊。
    pub fn create_token_with(
        &self,
        label: &str,
        expires_at: Option<u64>,
    ) -> Result<serde_json::Value> {
        let label = label.trim();
        if label.is_empty() || label.len() > 100 {
            bail!("凭据名称需为 1–100 个字节");
        }
        let token = random_secret();
        let id = Uuid::new_v4().to_string();
        let hash = Sha256::digest(token.as_bytes());
        let sealed = self.seal(&token)?;
        {
            let conn = self.0.lock().unwrap();
            conn.execute(
                "INSERT INTO tokens (id,label,hash,created_at,expires_at,secret,kind) VALUES (?1,?2,?3,?4,?5,?6,'token')",
                params![
                    id,
                    label,
                    hash.as_slice(),
                    now() as i64,
                    expires_at.map(|at| at as i64),
                    sealed
                ],
            )?;
            self.invalidate_credentials();
        }
        Ok(serde_json::json!({"id":id, "label":label, "token":token, "expiresAt":expires_at}))
    }

    /// 掃碼配對或跨伺服器配對核准時建立的內部底座憑據：`kind = 'pairing'` 且不保存可再次查看的明文密文（`secret = NULL`）。
    pub fn create_pairing_token(
        &self,
        label: &str,
        expires_at: Option<u64>,
    ) -> Result<serde_json::Value> {
        let label = label.trim();
        if label.is_empty() || label.len() > 100 {
            bail!("凭据名称需为 1–100 个字节");
        }
        let token = random_secret();
        let id = Uuid::new_v4().to_string();
        let hash = Sha256::digest(token.as_bytes());
        {
            let conn = self.0.lock().unwrap();
            conn.execute(
                "INSERT INTO tokens (id,label,hash,created_at,expires_at,secret,kind) VALUES (?1,?2,?3,?4,?5,NULL,'pairing')",
                params![
                    id,
                    label,
                    hash.as_slice(),
                    now() as i64,
                    expires_at.map(|at| at as i64)
                ],
            )?;
            self.invalidate_credentials();
        }
        Ok(
            serde_json::json!({"id":id, "label":label, "expiresAt":expires_at, "kind":"pairing", "pairing":true}),
        )
    }

    /// 輪換既有可重用訪問憑據（`kind = 'token'`）的值：產生新的 64 字元十六進位密鑰並更新雜湊與加密副本。
    pub fn rotate_token(&self, id: &str) -> Result<Option<serde_json::Value>> {
        let token = random_secret();
        let hash = Sha256::digest(token.as_bytes());
        let sealed = self.seal(&token)?;
        let conn = self.0.lock().unwrap();
        let updated = conn.execute(
            "UPDATE tokens SET hash=?2, secret=?3 WHERE id=?1 AND kind='token'",
            params![id, hash.as_slice(), sealed],
        )? > 0;
        if !updated {
            return Ok(None);
        }
        self.4.fetch_add(1, Ordering::Release);
        self.invalidate_credentials();
        Ok(Some(serde_json::json!({"id": id, "token": token})))
    }

    /// 訪問凭据的值（設定裡「查看」）：早期建的沒有存，傳回 None。
    pub fn token_secret(&self, id: &str) -> Result<Option<String>> {
        let sealed: Option<Vec<u8>> = self
            .0
            .lock()
            .unwrap()
            .query_row("SELECT secret FROM tokens WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .optional()?
            .flatten();
        sealed.map(|sealed| self.unseal(&sealed)).transpose()
    }

    /// AES-256-GCM：隨機的 12 位元組 nonce 接著密文。
    fn seal(&self, text: &str) -> Result<Vec<u8>> {
        use aes_gcm::aead::{Aead, KeyInit};
        let cipher = aes_gcm::Aes256Gcm::new(&self.1.into());
        let mut nonce = [0u8; 12];
        rand::rngs::OsRng.fill_bytes(&mut nonce);
        let mut sealed = nonce.to_vec();
        sealed.extend(
            cipher
                .encrypt(&nonce.into(), text.as_bytes())
                .map_err(|_| anyhow::anyhow!("加密失败"))?,
        );
        Ok(sealed)
    }

    fn unseal(&self, sealed: &[u8]) -> Result<String> {
        use aes_gcm::aead::{Aead, KeyInit};
        if sealed.len() < 12 {
            bail!("保存的凭据不完整");
        }
        let cipher = aes_gcm::Aes256Gcm::new(&self.1.into());
        let (nonce, body) = sealed.split_at(12);
        let plain = cipher
            .decrypt(nonce.into(), body)
            .map_err(|_| anyhow::anyhow!("无法解开保存的凭据（credential.key 换过了？）"))?;
        Ok(String::from_utf8(plain)?)
    }

    /// 認得出來的憑據：訪問凭据（token）或用它登入的裝置憑據。每一列都用固定時間比較，
    /// 不因為比到第幾個位元組才不同而洩漏時間差。
    pub fn authenticate(&self, secret: &str) -> Option<Credential> {
        self.authenticate_versioned(secret).map(|(c, _, _)| c)
    }
    pub(crate) fn credential_epoch(&self) -> u64 {
        self.4.load(Ordering::Acquire)
    }
    // 期限與世代必須在同一次資料庫鎖內取出，不能把舊查詢結果標成新世代。
    pub(crate) fn authenticate_versioned(
        &self,
        secret: &str,
    ) -> Option<(Credential, Option<u64>, u64)> {
        if secret.len() != 64 {
            return None;
        }
        let hash = Sha256::digest(secret.as_bytes());
        let conn = self.0.lock().ok()?;
        let mut found = None;
        let at = now() as i64;
        let mut statement = conn
            .prepare(
                "SELECT id,hash,expires_at FROM tokens WHERE expires_at IS NULL OR expires_at>?1",
            )
            .ok()?;
        let rows = statement
            .query_map([at], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, Vec<u8>>(1)?,
                    row.get::<_, Option<i64>>(2)?.map(|t| t.max(0) as u64),
                ))
            })
            .ok()?;
        for (id, stored, expiry) in rows.flatten() {
            if bool::from(hash.as_slice().ct_eq(&stored)) {
                found = Some((
                    Credential {
                        token_id: id.clone(),
                        id,
                        device: false,
                    },
                    expiry,
                    self.credential_epoch(),
                ));
            }
        }
        // 裝置憑據跟著它的訪問凭据過期。
        let mut statement = conn
            .prepare("SELECT d.id,d.token_id,d.hash,t.expires_at FROM devices d JOIN tokens t ON t.id=d.token_id WHERE t.expires_at IS NULL OR t.expires_at>?1")
            .ok()?;
        let rows = statement
            .query_map([at], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, Vec<u8>>(2)?,
                    row.get::<_, Option<i64>>(3)?.map(|t| t.max(0) as u64),
                ))
            })
            .ok()?;
        for (id, token_id, stored, expiry) in rows.flatten() {
            if bool::from(hash.as_slice().ct_eq(&stored)) {
                found = Some((
                    Credential {
                        id,
                        token_id,
                        device: true,
                    },
                    expiry,
                    self.credential_epoch(),
                ));
            }
        }
        if let Some((ref cred, _, _)) = found {
            let missing_in_cache = self
                .7
                .map
                .read()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .as_ref()
                .is_some_and(|snap| !snap.entries.contains_key(&cred.id));
            if missing_in_cache {
                self.invalidate_credentials();
            }
        }
        found
    }

    /// 記下憑據最近一次的使用時間與瀏覽器；一分鐘內、瀏覽器也沒變的就不寫（每個請求都會經過這裡）。
    pub fn touch(&self, credential: &Credential, agent: Option<&str>) {
        let at = now() as i64;
        let agent = agent.map(|agent| agent.chars().take(AGENT_LIMIT).collect::<String>());
        let sql = if credential.device {
            "UPDATE devices SET seen_at=?2, agent=COALESCE(?3,agent) WHERE id=?1 AND (seen_at<?2-60000 OR agent IS NOT COALESCE(?3,agent))"
        } else {
            "UPDATE tokens SET used_at=?2, agent=COALESCE(?3,agent) WHERE id=?1 AND (used_at IS NULL OR used_at<?2-60000 OR agent IS NOT COALESCE(?3,agent))"
        };
        if let Ok(conn) = self.0.lock() {
            let _ = conn.execute(sql, params![credential.id, at, agent]);
        }
    }

    /// 憑據的名稱：裝置是登入時取的名字，token 是它的名稱（會話的「设备」列出誰連著用）。
    pub fn credential_name(&self, credential: &Credential) -> Option<String> {
        let sql = if credential.device {
            "SELECT name FROM devices WHERE id=?1"
        } else {
            "SELECT label FROM tokens WHERE id=?1"
        };
        self.0
            .lock()
            .ok()?
            .query_row(sql, [&credential.id], |row| row.get(0))
            .ok()
    }

    fn invalidate_credentials(&self) {
        self.7.generation.fetch_add(1, Ordering::AcqRel);
        *self
            .7
            .map
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
    }

    fn load_credential_map(
        conn: &Connection,
    ) -> rusqlite::Result<std::collections::HashMap<String, Option<u64>>> {
        let mut map: std::collections::HashMap<String, Option<u64>> =
            std::collections::HashMap::new();
        let mut merge = |id: String, exp: Option<u64>| {
            map.entry(id)
                .and_modify(|prev| {
                    *prev = match (*prev, exp) {
                        (None, _) | (_, None) => None,
                        (Some(a), Some(b)) => Some(a.max(b)),
                    };
                })
                .or_insert(exp);
        };
        let mut tokens = conn.prepare("SELECT id, expires_at FROM tokens")?;
        for row in tokens.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<i64>>(1)?.map(|t| t.max(0) as u64),
            ))
        })? {
            let (id, exp) = row?;
            merge(id, exp);
        }
        let mut devices = conn.prepare(
            "SELECT d.id, t.expires_at FROM devices d JOIN tokens t ON t.id = d.token_id",
        )?;
        for row in devices.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<i64>>(1)?.map(|t| t.max(0) as u64),
            ))
        })? {
            let (id, exp) = row?;
            merge(id, exp);
        }
        Ok(map)
    }

    /// 憑據（token 或裝置）還在：連線中途被撤銷就斷開。
    /// 記憶體快取保存憑據 ID 與到期時刻，按鍵與心跳不必鎖定 SQLite；增刪或修改憑據時立即遞增世代並清空快取，
    /// 並定期以非阻塞 `PRAGMA data_version` 探測獨立外部程序（如 CLI `token revoke`）的資料庫寫入。
    pub fn credential_exists(&self, id: &str) -> bool {
        self.credential_exists_with_ttl(id, CRED_CACHE_TTL)
    }

    fn credential_exists_with_ttl(&self, id: &str, ttl: std::time::Duration) -> bool {
        let current = self.7.generation.load(Ordering::Acquire);
        let mut stale_dv = None;
        {
            let guard = self
                .7
                .map
                .read()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if let Some(snap) = guard.as_ref() {
                if snap.generation == current {
                    if snap.checked_at.elapsed() < ttl {
                        if let Some(exp) = snap.entries.get(id) {
                            let at = now();
                            return exp.is_none_or(|t| t > at);
                        }
                        if snap.negative.contains(id) {
                            return false;
                        }
                    }
                    stale_dv = Some(snap.data_version);
                }
            }
        }
        if let Some(prev_dv) = stale_dv {
            match self.0.try_lock() {
                Err(std::sync::TryLockError::WouldBlock) => {
                    let guard = self
                        .7
                        .map
                        .read()
                        .unwrap_or_else(|poisoned| poisoned.into_inner());
                    if let Some(snap) = guard.as_ref().filter(|s| s.generation == current) {
                        let at = now();
                        return snap
                            .entries
                            .get(id)
                            .is_some_and(|exp| exp.is_none_or(|t| t > at));
                    }
                }
                Ok(conn) => {
                    return self.refresh_cred_cache_locked(&conn, id, Some(prev_dv));
                }
                Err(std::sync::TryLockError::Poisoned(poisoned)) => {
                    let conn = poisoned.into_inner();
                    return self.refresh_cred_cache_locked(&conn, id, Some(prev_dv));
                }
            }
        }
        let conn = self
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        self.refresh_cred_cache_locked(&conn, id, None)
    }

    fn refresh_cred_cache_locked(
        &self,
        conn: &Connection,
        id: &str,
        unchanged_dv: Option<i64>,
    ) -> bool {
        let g = self.7.generation.load(Ordering::Acquire);
        let dv = conn
            .query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0))
            .unwrap_or(0);
        if unchanged_dv == Some(dv) {
            let mut guard = self
                .7
                .map
                .write()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if let Some(snap) = guard.as_mut().filter(|s| s.generation == g) {
                snap.checked_at = std::time::Instant::now();
                if let Some(exp) = snap.entries.get(id) {
                    let at = now();
                    return exp.is_none_or(|t| t > at);
                }
                if snap.negative.len() < 128 {
                    snap.negative.insert(id.to_string());
                }
                return false;
            }
        }
        let Ok(entries) = Self::load_credential_map(conn) else {
            return false;
        };
        let at = now();
        let exists = entries
            .get(id)
            .is_some_and(|exp| exp.is_none_or(|t| t > at));
        let mut negative = std::collections::HashSet::new();
        if !entries.contains_key(id) {
            negative.insert(id.to_string());
        }
        let mut guard = self
            .7
            .map
            .write()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.7.generation.load(Ordering::Acquire) == g {
            *guard = Some(CredSnapshot {
                generation: g,
                data_version: dv,
                checked_at: std::time::Instant::now(),
                entries,
                negative,
            });
        }
        exists
    }

    /// 撤銷 token：用它登入的裝置一起登出，這些憑據訂閱的推送一併刪除（那些裝置不再收到通知）。
    pub fn revoke(&self, id: &str) -> Result<bool> {
        let mut conn = self.0.lock().unwrap();
        let transaction = conn.transaction()?;
        transaction.execute(
            "DELETE FROM push_subscriptions WHERE token_id=?1 OR token_id IN (SELECT id FROM devices WHERE token_id=?1)",
            [id],
        )?;
        transaction.execute("DELETE FROM devices WHERE token_id=?1", [id])?;
        let revoked = transaction.execute("DELETE FROM tokens WHERE id=?1", [id])? > 0;
        transaction.commit()?;
        self.invalidate_credentials();
        if revoked {
            self.4.fetch_add(1, Ordering::Release);
        }
        Ok(revoked)
    }

    /// 改訪問凭据的有效期：`expires_at`（毫秒）之後不能再用，None 是永久。過期的也能延長，
    /// 延長後它與它底下的裝置憑據又能用。找不到這把凭据時回傳 false。
    pub fn set_token_expiry(&self, id: &str, expires_at: Option<u64>) -> Result<bool> {
        let conn = self.0.lock().unwrap();
        let changed = conn.execute(
            "UPDATE tokens SET expires_at=?2 WHERE id=?1",
            params![id, expires_at.map(|at| at as i64)],
        )? > 0;
        if changed {
            self.4.fetch_add(1, Ordering::Release);
            self.invalidate_credentials();
        }
        Ok(changed)
    }

    pub fn rename_token(&self, id: &str, label: &str) -> Result<bool> {
        let label = label.trim();
        if label.is_empty() || label.len() > 100 {
            bail!("凭据名称需为 1–100 个字节");
        }
        Ok(self
            .0
            .lock()
            .unwrap()
            .execute("UPDATE tokens SET label=?2 WHERE id=?1", params![id, label])?
            > 0)
    }

    /// 用 token 登入一台裝置：發一把只屬於它的憑據（只回傳這一次），之後這台裝置用它連線，
    /// 可以單獨登出，不影響用同一個 token 的其他裝置。
    pub fn create_device(
        &self,
        token_id: &str,
        name: &str,
        agent: Option<&str>,
    ) -> Result<serde_json::Value> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > DEVICE_NAME_LIMIT {
            bail!("设备名称需为 1–{DEVICE_NAME_LIMIT} 个字");
        }
        let secret = random_secret();
        let id = Uuid::new_v4().to_string();
        let hash = Sha256::digest(secret.as_bytes());
        let agent = agent.map(|agent| agent.chars().take(AGENT_LIMIT).collect::<String>());
        let at = now() as i64;
        let conn = self.0.lock().unwrap();
        let token: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM tokens WHERE id=?1)",
            [token_id],
            |row| row.get(0),
        )?;
        if !token {
            bail!("访问凭据已被撤销");
        }
        conn.execute(
            "INSERT INTO devices (id,token_id,name,hash,agent,created_at,seen_at) VALUES (?1,?2,?3,?4,?5,?6,?6)",
            params![id, token_id, name, hash.as_slice(), agent, at],
        )?;
        self.invalidate_credentials();
        Ok(serde_json::json!({"id":id, "name":name, "secret":secret}))
    }

    /// 已登入的裝置（最近用過的在前），附上它們用的 token 名稱。
    pub fn devices(&self) -> Result<Vec<serde_json::Value>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT d.id,d.token_id,t.label,d.name,d.agent,d.created_at,d.seen_at FROM devices d JOIN tokens t ON t.id=d.token_id ORDER BY d.seen_at DESC",
        )?;
        let rows = statement.query_map([], |r| {
            Ok(serde_json::json!({
                "id": r.get::<_, String>(0)?,
                "tokenId": r.get::<_, String>(1)?,
                "tokenLabel": r.get::<_, String>(2)?,
                "name": r.get::<_, String>(3)?,
                "agent": r.get::<_, Option<String>>(4)?,
                "createdAt": r.get::<_, i64>(5)?,
                "seenAt": r.get::<_, i64>(6)?,
            }))
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn rename_device(&self, id: &str, name: &str) -> Result<bool> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > DEVICE_NAME_LIMIT {
            bail!("设备名称需为 1–{DEVICE_NAME_LIMIT} 个字");
        }
        Ok(self
            .0
            .lock()
            .unwrap()
            .execute("UPDATE devices SET name=?2 WHERE id=?1", params![id, name])?
            > 0)
    }

    /// 讓一台裝置登出：它的憑據失效，訂閱的推送一併刪除；若其所屬為掃碼配對專用底座憑據且已無其他裝置，一併清除。
    pub fn revoke_device(&self, id: &str) -> Result<bool> {
        let mut conn = self.0.lock().unwrap();
        let transaction = conn.transaction()?;
        let token_id: Option<String> = transaction
            .query_row("SELECT token_id FROM devices WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .optional()?;
        transaction.execute("DELETE FROM push_subscriptions WHERE token_id=?1", [id])?;
        let revoked = transaction.execute("DELETE FROM devices WHERE id=?1", [id])? > 0;
        if let (true, Some(token_id)) = (revoked, token_id.as_deref()) {
            let orphan_pairing: bool = transaction.query_row(
                "SELECT EXISTS(SELECT 1 FROM tokens WHERE id=?1 AND kind='pairing') AND NOT EXISTS(SELECT 1 FROM devices WHERE token_id=?1)",
                [token_id],
                |row| row.get(0),
            )?;
            if orphan_pairing {
                transaction.execute(
                    "DELETE FROM push_subscriptions WHERE token_id=?1",
                    [token_id],
                )?;
                transaction.execute(
                    "DELETE FROM tokens WHERE id=?1 AND kind='pairing'",
                    [token_id],
                )?;
            }
        }
        transaction.commit()?;
        if revoked {
            self.4.fetch_add(1, Ordering::Release);
            self.invalidate_credentials();
        }
        Ok(revoked)
    }

    /// 保存（或更新）一台裝置的推送訂閱，綁在訂閱時用的憑據上；每個憑據只留最近的幾份
    /// （瀏覽器換了訂閱、舊的又沒回報失效時，不會越積越多）。
    pub fn save_push_subscription(
        &self,
        subscription: &PushSubscription,
        token_id: &str,
    ) -> Result<()> {
        let mut conn = self.0.lock().unwrap();
        let transaction = conn.transaction()?;
        transaction.execute(
            "INSERT INTO push_subscriptions VALUES (?1,?2,?3,?4,?5,?6) ON CONFLICT(endpoint) DO UPDATE SET p256dh=excluded.p256dh, auth=excluded.auth, token_id=excluded.token_id, origin=excluded.origin, at=excluded.at",
            params![
                subscription.endpoint,
                subscription.p256dh,
                subscription.auth,
                token_id,
                subscription.origin,
                now()
            ],
        )?;
        transaction.execute(
            "DELETE FROM push_subscriptions WHERE token_id=?1 AND endpoint NOT IN (SELECT endpoint FROM push_subscriptions WHERE token_id=?1 ORDER BY at DESC, rowid DESC LIMIT ?2)",
            params![token_id, PUSH_PER_TOKEN],
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// 要推送的裝置：只取憑據仍然有效的訂閱（和登入一樣看有效期：裝置跟著它的訪問凭据過期）。
    /// 憑據過期或不在了的訂閱順便刪掉；之後延長了有效期，那台裝置下次打開時會再交一次訂閱。
    pub fn push_subscriptions(&self) -> Result<Vec<PushSubscription>> {
        let conn = self.0.lock().unwrap();
        let at = now() as i64;
        conn.execute(
            concat!(
                "DELETE FROM push_subscriptions WHERE token_id NOT IN (",
                live_credentials!(),
                ")"
            ),
            [at],
        )?;
        let mut statement = conn.prepare(concat!(
            "SELECT s.endpoint,s.p256dh,s.auth,s.origin FROM push_subscriptions s WHERE s.token_id IN (",
            live_credentials!(),
            ") ORDER BY s.at, s.rowid"
        ))?;
        let rows = statement.query_map([at], push_subscription_row)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn push_subscription(&self, endpoint: &str) -> Result<Option<PushSubscription>> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .query_row(
                concat!(
                    "SELECT s.endpoint,s.p256dh,s.auth,s.origin FROM push_subscriptions s WHERE s.endpoint=?2 AND s.token_id IN (",
                    live_credentials!(),
                    ")"
                ),
                params![now() as i64, endpoint],
                push_subscription_row,
            )
            .optional()?)
    }

    pub fn delete_push_subscription(&self, endpoint: &str) -> Result<bool> {
        Ok(self.0.lock().unwrap().execute(
            "DELETE FROM push_subscriptions WHERE endpoint=?1",
            [endpoint],
        )? > 0)
    }

    /// 訪問凭据（token）：名稱、建立與最近直接使用的時間、最近的瀏覽器、用它登入的裝置數。
    /// 不含 token 本身（只存雜湊）。
    pub fn tokens(&self) -> Result<serde_json::Value> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT t.id,t.label,t.created_at,t.used_at,t.agent,(SELECT COUNT(*) FROM devices d WHERE d.token_id=t.id),t.expires_at,t.secret IS NOT NULL,t.kind FROM tokens t ORDER BY t.created_at IS NULL DESC, t.created_at",
        )?;
        let rows = statement.query_map([], |r| {
            let kind = r.get::<_, String>(8)?;
            let pairing = kind == "pairing";
            Ok(serde_json::json!({
                "id": r.get::<_, String>(0)?,
                "label": r.get::<_, String>(1)?,
                "createdAt": r.get::<_, Option<i64>>(2)?,
                "usedAt": r.get::<_, Option<i64>>(3)?,
                "agent": r.get::<_, Option<String>>(4)?,
                "devices": r.get::<_, i64>(5)?,
                "expiresAt": r.get::<_, Option<i64>>(6)?,
                "viewable": r.get::<_, bool>(7)?,
                "kind": kind,
                "pairing": pairing,
            }))
        })?;
        Ok(serde_json::Value::Array(
            rows.collect::<rusqlite::Result<Vec<_>>>()?,
        ))
    }

    pub fn projects(&self) -> Result<Vec<Project>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,name,path FROM projects ORDER BY name")?;
        let rows = statement.query_map([], |r| {
            Ok(Project {
                id: r.get(0)?,
                name: r.get(1)?,
                path: r.get(2)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// 項目清單改過幾次（新增、改名、移除）。
    pub fn projects_revision(&self) -> u64 {
        self.2.load(Ordering::Relaxed)
    }

    /// 定時任務（見 automations.rs），照建立的先後。存成一份 JSON，加欄位不必升級資料表。
    pub fn automations(&self) -> Result<Vec<crate::automations::Automation>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT data FROM automations")?;
        let rows = statement.query_map([], |row| row.get::<_, String>(0))?;
        let mut list = rows
            .filter_map(|row| serde_json::from_str(&row.ok()?).ok())
            .collect::<Vec<crate::automations::Automation>>();
        list.sort_by_key(|item| item.created_at);
        Ok(list)
    }

    pub fn save_automation(&self, automation: &crate::automations::Automation) -> Result<()> {
        self.0.lock().unwrap().execute(
            "INSERT INTO automations (id, data) VALUES (?1, ?2) ON CONFLICT(id) DO UPDATE SET data=excluded.data",
            params![automation.id, serde_json::to_string(automation)?],
        )?;
        self.3.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
        Ok(())
    }

    pub fn delete_automation(&self, id: &str) -> Result<bool> {
        let deleted = self
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM automations WHERE id=?1", params![id])?;
        self.3.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
        Ok(deleted > 0)
    }

    /// 定時任務改過幾次（新增、修改、刪除、跑了一次）：事件連線照它推新的清單。
    pub fn automations_revision(&self) -> u64 {
        self.3.load(Ordering::Relaxed)
    }

    pub fn add_project(&self, name: &str, path: &str) -> Result<Project> {
        let name = project_name(name)?;
        let path = crate::winpath::strip_verbatim_path(std::fs::canonicalize(path)?);
        if !path.is_dir() {
            bail!("项目路径必须是已存在的文件夹");
        }
        let project = Project {
            id: Uuid::new_v4().to_string(),
            name,
            path: path.to_string_lossy().into_owned(),
        };
        self.0.lock().unwrap().execute(
            "INSERT INTO projects VALUES (?1,?2,?3)",
            params![project.id, project.name, project.path],
        )?;
        self.2.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
        Ok(project)
    }

    /// 項目改名（會話欄資料夾的名稱）；路徑不變。沒有這個項目時是 None。
    pub fn rename_project(&self, id: &str, name: &str) -> Result<Option<Project>> {
        let name = project_name(name)?;
        let conn = self.0.lock().unwrap();
        if conn.execute("UPDATE projects SET name=?2 WHERE id=?1", params![id, name])? == 0 {
            return Ok(None);
        }
        self.2.fetch_add(1, Ordering::Relaxed);
        crate::events::notify();
        Ok(conn
            .query_row("SELECT id,name,path FROM projects WHERE id=?1", [id], |r| {
                Ok(Project {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    path: r.get(2)?,
                })
            })
            .optional()?)
    }

    /// 這個項目的全部會話（含已隱藏的、被恢復取代的舊紀錄）。
    /// 以 `json_valid(data)` 保護全表查詢，避免其他損壞紀錄導致 SQLite 中止整次查詢。
    pub fn project_sessions(&self, id: &str) -> Result<Vec<String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT id FROM sessions \
             WHERE CASE WHEN json_valid(data) THEN json_extract(data,'$.projectId') END = ?1 \
             ORDER BY rowid",
        )?;
        let rows = statement.query_map([id], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// 移除項目（只是 Tap-Code 的紀錄，硬碟上的資料夾不動）。它的會話要先刪掉（見
    /// `Manager::remove_project`）；還有會話時不移除。傳回有沒有這個項目。
    pub fn delete_project(&self, id: &str) -> Result<bool> {
        let left = self.project_sessions(id)?.len();
        if left > 0 {
            bail!("项目里还有 {left} 个会话");
        }
        let deleted = self
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM projects WHERE id=?1", [id])?
            > 0;
        if deleted {
            self.2.fetch_add(1, Ordering::Relaxed);
            crate::events::notify();
        }
        Ok(deleted)
    }

    pub(crate) fn session_queue(&self, id: &str) -> Result<Vec<crate::queue::Queued>> {
        self.session_queue_with_legacy_origin(id)
            .map(|(items, _)| items)
    }

    /// 回傳是否補齊舊來源，交由接回會話的路徑與傳送狀態一起保存。
    pub(crate) fn session_queue_with_legacy_origin(
        &self,
        id: &str,
    ) -> Result<(Vec<crate::queue::Queued>, bool)> {
        use crate::queue::{QueueOrigin, Queued, TeamKind};
        let db = self.0.lock().unwrap();
        let data: Option<String> = db
            .query_row("SELECT data FROM session_queues WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .optional()?;
        let mut items: Vec<Queued> = data
            .map(|json| serde_json::from_str(&json))
            .transpose()?
            .unwrap_or_default();
        let inferred = items.iter().any(|item| item.origin.is_none());
        if !inferred {
            return Ok((items, false));
        }
        let mut linked = Vec::with_capacity(items.len());
        for item in &items {
            let origin = if let Some(origin) = item.origin {
                Some(origin)
            } else if let Some(notice) = &item.team_notice {
                // 附在使用者訊息上的角色更新仍算使用者輸入。
                Some(if notice.payload["withMessage"] == true {QueueOrigin::User} else {QueueOrigin::Team {kind:TeamKind::Notice}})
            } else if db.query_row("SELECT EXISTS(SELECT 1 FROM team_tasks WHERE queue_id=?1 AND assignee_session_id=?2)
                OR EXISTS(SELECT 1 FROM team_task_attempts WHERE queue_id=?1 AND session_id=?2)", params![item.id, id], |row|row.get::<_,bool>(0))? {
                Some(QueueOrigin::Team {kind:TeamKind::Task})
            } else if db.query_row("SELECT EXISTS(SELECT 1 FROM team_watchdog_reminders WHERE queue_id=?1)", [&item.id], |row|row.get::<_,bool>(0))? {
                Some(QueueOrigin::Team {kind:TeamKind::Notice})
            } else {
                None
            };
            linked.push(origin);
        }
        // 舊說明和正文共用入列時間：前段沿用相鄰正文的來源，普通使用者正文也算證據。
        // 單獨的角色或團隊說明可能附在使用者訊息上；只有確定的驗證標頭才補為自動通知。
        let mut next = None;
        for (item, known) in items.iter_mut().zip(linked).rev() {
            let origin = known.unwrap_or_else(|| {
                if crate::teams::headers::starts_with_auto_head(&item.text) {
                    if let Some((_, origin)) = next.filter(|(at, _)| *at == item.at) {
                        return origin;
                    }
                    if item
                        .text
                        .lines()
                        .any(crate::teams::headers::starts_with_verify_head)
                    {
                        return QueueOrigin::Team {
                            kind: TeamKind::Notice,
                        };
                    }
                }
                QueueOrigin::User
            });
            if item.origin.is_none() {
                item.origin = Some(origin);
            }
            next = Some((item.at, origin));
        }
        Ok((items, true))
    }

    pub(crate) fn archive_queue(&self, id: &str) -> Result<()> {
        self.0.lock().unwrap().execute(
            "UPDATE session_queues SET id=?2 WHERE id=?1",
            params![id, format!("{id}:unreadable:{}", Uuid::new_v4())],
        )?;
        Ok(())
    }

    pub(crate) fn leadership_seat(&self, id: &str) -> Result<bool> {
        Ok(self.0.lock().unwrap().query_row("SELECT EXISTS(SELECT 1 FROM team_members WHERE session_id=?1 AND role IN ('leader','acting_leader'))",[id],|r|r.get(0))?)
    }

    pub(crate) fn leader_input_frozen(&self, id: &str) -> Result<bool> {
        crate::teams::leadership::handover::session_frozen(&self.0.lock().unwrap(), id)
    }

    pub(crate) fn save_queue(&self, id: &str, items: &[crate::queue::Queued]) -> Result<()> {
        Self::write_queue(&self.0.lock().unwrap(), id, items)
    }

    pub(crate) fn write_queue(
        conn: &Connection,
        id: &str,
        items: &[crate::queue::Queued],
    ) -> Result<()> {
        if items.is_empty() {
            conn.execute("DELETE FROM session_queues WHERE id=?1", [id])?;
        } else if conn.execute(
            "INSERT OR REPLACE INTO session_queues SELECT id,?2 FROM sessions
             WHERE id=?1 AND json_extract(data,'$.status')='running'",
            params![id, serde_json::to_string(items)?],
        )? == 0
        {
            anyhow::bail!("会话已结束");
        }
        Ok(())
    }

    /// 會話目錄資料表（`sessions`、`session_names`、`session_topics`、`session_pins`、
    /// `session_hidden`、`session_reviews`）的變動修訂號。
    pub fn sessions_catalog_revision(&self) -> u64 {
        self.8.load(Ordering::Acquire)
    }

    pub(crate) fn bump_sessions_catalog(&self) {
        self.8.fetch_add(1, Ordering::AcqRel);
    }

    /// 讀取 SQLite 的 `PRAGMA data_version`（偵測其他程序或獨立連線對同一資料庫檔的提交）。
    pub(crate) fn external_data_version(&self) -> i64 {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0))
            .unwrap_or(0)
    }

    /// 保存會話。有原生對話綁定時一併記下（同一段對話只記第一次的時間），
    /// 使用者在 CLI 裡 `/clear` 換了對話之後，之前的對話仍查得到（見 `session_bindings`）。
    pub fn save_session(&self, session: &SessionInfo) -> Result<()> {
        let data = serde_json::to_string(session)?;
        let mut conn = self.0.lock().unwrap();
        let transaction = conn.transaction()?;
        transaction.execute(
            "INSERT INTO sessions VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET data=excluded.data",
            params![session.id, data],
        )?;
        if let Some(agent_session_id) = &session.agent_session_id {
            transaction.execute(
                "INSERT OR IGNORE INTO session_bindings VALUES (?1,?2,?3)",
                params![session.id, agent_session_id, now()],
            )?;
        }
        transaction.commit()?;
        self.bump_sessions_catalog();
        Ok(())
    }

    /// 更新已存在的會話；紀錄已被刪除時什麼都不做並傳回 `false`。
    /// 執行中的會話在背景更新狀態（標題、退出碼、綁定）用這個，才不會把剛刪掉的會話寫回來。
    pub fn update_session(&self, session: &SessionInfo) -> Result<bool> {
        let data = serde_json::to_string(session)?;
        let mut conn = self.0.lock().unwrap();
        let transaction = conn.transaction()?;
        let updated = transaction.execute(
            "UPDATE sessions SET data=?2 WHERE id=?1",
            params![session.id, data],
        )? > 0;
        if updated {
            if let Some(agent_session_id) = &session.agent_session_id {
                transaction.execute(
                    "INSERT OR IGNORE INTO session_bindings VALUES (?1,?2,?3)",
                    params![session.id, agent_session_id, now()],
                )?;
            }
        }
        transaction.commit()?;
        if updated {
            self.bump_sessions_catalog();
        }
        Ok(updated)
    }

    /// 會話綁定過的原生對話 ID，依第一次綁定的先後排列（同時綁定的依 ID）。
    /// 這張表加入之前建立的會話沒有紀錄，呼叫端要再併上目前的綁定。
    pub fn session_bindings(&self, id: &str) -> Result<Vec<String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT agent_session_id FROM session_bindings WHERE session_id=?1 ORDER BY at, agent_session_id",
        )?;
        let rows = statement.query_map([id], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn sessions(&self) -> Result<Vec<SessionInfo>> {
        let conn = self.0.lock().unwrap();
        let mut statement =
            conn.prepare("SELECT data FROM sessions ORDER BY rowid DESC LIMIT 1000")?;
        let rows = statement.query_map([], |r| r.get::<_, String>(0))?;
        let mut sessions = Vec::new();
        for row in rows {
            sessions.push(serde_json::from_str(&row?)?);
        }
        Ok(sessions)
    }

    pub fn session(&self, id: &str) -> Result<SessionInfo> {
        let data: String = self.0.lock().unwrap().query_row(
            "SELECT data FROM sessions WHERE id=?1",
            [id],
            |r| r.get(0),
        )?;
        Ok(serde_json::from_str(&data)?)
    }

    /// 檢查會話紀錄是否存在於 `sessions` 表（不依賴完整反序列化，供刪除與競態確認使用）。
    pub fn has_session(&self, id: &str) -> Result<bool> {
        let exists: i64 = self.0.lock().unwrap().query_row(
            "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1)",
            [id],
            |r| r.get(0),
        )?;
        Ok(exists != 0)
    }

    /// 檢查會話紀錄是否帶有任一團隊歸屬欄位（主鍵點查，供刪除前判斷是否需要同步團隊血緣）。
    pub fn session_has_team(&self, id: &str) -> Result<bool> {
        let has: i64 = self.0.lock().unwrap().query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM sessions
                 WHERE id = ?1
                   AND json_valid(data) = 1
                   AND (json_type(data, '$.teamId') IS NOT NULL
                        OR json_type(data, '$.teamName') IS NOT NULL
                        OR json_type(data, '$.memberName') IS NOT NULL)
             )",
            [id],
            |r| r.get(0),
        )?;
        Ok(has != 0)
    }

    /// 累計執行會話所屬團隊全量同步掃描的次數（供測試斷言按需與批次合併同步行為）。
    pub fn team_sync_scans(&self) -> u64 {
        self.5.load(Ordering::Relaxed)
    }

    /// 讀取會話顯示標題（優先取自訂名稱，其次取 JSON 內 `title`；舊紀錄缺其他欄位時仍可讀出）。
    pub fn session_label(&self, id: &str) -> Option<String> {
        let conn = self.0.lock().unwrap();
        if let Ok(Some(name)) = conn
            .query_row("SELECT name FROM session_names WHERE id=?1", [id], |r| {
                r.get::<_, String>(0)
            })
            .optional()
        {
            let trimmed = name.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
        conn.query_row(
            "SELECT CASE WHEN json_valid(data) THEN json_extract(data,'$.title') END \
             FROM sessions WHERE id=?1",
            [id],
            |r| r.get::<_, Option<String>>(0),
        )
        .ok()
        .flatten()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    }

    /// 某個主會話底下的全部附屬終端 ID（不依賴反序列化，移除時可一併清除損壞舊紀錄）。
    pub fn companion_ids(&self, parent: &str) -> Result<Vec<String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT id FROM sessions \
             WHERE CASE WHEN json_valid(data) THEN json_extract(data,'$.parent') END = ?1 \
             ORDER BY rowid",
        )?;
        let rows = statement.query_map([parent], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// 附屬終端：某個會話底下的（給主會話 ID），或全部的（`None`），依建立的先後。
    pub fn companions(&self, parent: Option<&str>) -> Result<Vec<SessionInfo>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare(
            "SELECT data FROM sessions \
             WHERE CASE WHEN json_valid(data) THEN json_extract(data,'$.parent') END IS NOT NULL \
             AND (?1 IS NULL OR CASE WHEN json_valid(data) THEN json_extract(data,'$.parent') END = ?1) \
             ORDER BY rowid",
        )?;
        let rows = statement.query_map([parent], |r| r.get::<_, String>(0))?;
        let mut sessions = Vec::new();
        for row in rows {
            sessions.push(serde_json::from_str(&row?)?);
        }
        Ok(sessions)
    }

    /// 使用者自訂的會話名稱（與會話資料分開存，CLI 的標題變化不會蓋掉它）。
    pub fn session_names(&self) -> Result<std::collections::HashMap<String, String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,name FROM session_names")?;
        let rows =
            statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn session_name(&self, id: &str) -> Option<String> {
        self.0
            .lock()
            .ok()?
            .query_row("SELECT name FROM session_names WHERE id=?1", [id], |r| {
                r.get(0)
            })
            .ok()
    }

    /// 會話的對話主題（CLI 給對話取的標題，或你的第一句話），由背景工作更新。
    pub fn session_topics(&self) -> Result<std::collections::HashMap<String, String>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,topic FROM session_topics")?;
        let rows =
            statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn session_topic(&self, id: &str) -> Option<String> {
        let conn = self.0.lock().unwrap();
        conn.query_row("SELECT topic FROM session_topics WHERE id=?1", [id], |r| {
            r.get(0)
        })
        .ok()
    }

    pub fn set_session_topic(&self, id: &str, topic: Option<&str>) -> Result<()> {
        let conn = self.0.lock().unwrap();
        match topic {
            Some(topic) => conn.execute(
                "INSERT INTO session_topics VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET topic=excluded.topic",
                params![id, topic],
            )?,
            None => conn.execute("DELETE FROM session_topics WHERE id=?1", [id])?,
        };
        self.bump_sessions_catalog();
        Ok(())
    }

    /// 會話的目標與驗收（見 review.rs）；讀不懂的列略過。
    pub fn session_reviews(&self) -> Result<std::collections::HashMap<String, Review>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,data FROM session_reviews")?;
        let rows =
            statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        Ok(rows
            .flatten()
            .filter_map(|(id, data)| Some((id, serde_json::from_str(&data).ok()?)))
            .collect())
    }

    pub fn session_review(&self, id: &str) -> Option<Review> {
        let conn = self.0.lock().unwrap();
        let data: String = conn
            .query_row("SELECT data FROM session_reviews WHERE id=?1", [id], |r| {
                r.get(0)
            })
            .ok()?;
        serde_json::from_str(&data).ok()
    }

    /// 存一個會話的目標與驗收；沒有內容時刪掉那一列。
    pub fn set_session_review(&self, id: &str, review: &Review) -> Result<()> {
        let conn = self.0.lock().unwrap();
        if review.is_empty() {
            conn.execute("DELETE FROM session_reviews WHERE id=?1", [id])?;
        } else {
            conn.execute(
                "INSERT INTO session_reviews VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET data=excluded.data",
                params![id, serde_json::to_string(review)?],
            )?;
        }
        self.bump_sessions_catalog();
        Ok(())
    }

    /// 置頂的會話與置頂的時間（毫秒）；各裝置共用。
    pub fn session_pins(&self) -> Result<std::collections::HashMap<String, u64>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,at FROM session_pins")?;
        let rows =
            statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, u64>(1)?)))?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn session_pin(&self, id: &str) -> Option<u64> {
        let conn = self.0.lock().unwrap();
        conn.query_row("SELECT at FROM session_pins WHERE id=?1", [id], |r| {
            r.get(0)
        })
        .ok()
    }

    pub fn set_session_pin(&self, id: &str, at: Option<u64>) -> Result<()> {
        let conn = self.0.lock().unwrap();
        match at {
            Some(at) => conn.execute(
                "INSERT INTO session_pins VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET at=excluded.at",
                params![id, at],
            )?,
            None => conn.execute("DELETE FROM session_pins WHERE id=?1", [id])?,
        };
        self.bump_sessions_catalog();
        Ok(())
    }

    /// 隱藏的會話與隱藏的時間（毫秒）；各裝置共用。隱藏只是不在 Tap-Code 裡顯示，
    /// 會話紀錄、名稱、置頂與輸出回放都留著，取消隱藏就回到原處。
    pub fn session_hidden(&self) -> Result<std::collections::HashMap<String, u64>> {
        let conn = self.0.lock().unwrap();
        let mut statement = conn.prepare("SELECT id,at FROM session_hidden")?;
        let rows =
            statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, u64>(1)?)))?;
        Ok(rows.collect::<std::result::Result<_, _>>()?)
    }

    pub fn session_hidden_at(&self, id: &str) -> Option<u64> {
        let conn = self.0.lock().unwrap();
        conn.query_row("SELECT at FROM session_hidden WHERE id=?1", [id], |r| {
            r.get(0)
        })
        .ok()
    }

    pub fn set_session_hidden(&self, id: &str, at: Option<u64>) -> Result<()> {
        let conn = self.0.lock().unwrap();
        match at {
            Some(at) => conn.execute(
                "INSERT INTO session_hidden VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET at=excluded.at",
                params![id, at],
            )?,
            None => conn.execute("DELETE FROM session_hidden WHERE id=?1", [id])?,
        };
        self.bump_sessions_catalog();
        Ok(())
    }

    pub fn set_session_name(&self, id: &str, name: Option<&str>) -> Result<()> {
        let conn = self.0.lock().unwrap();
        match name {
            Some(name) => conn.execute(
                "INSERT INTO session_names VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET name=excluded.name",
                params![id, name],
            )?,
            None => conn.execute("DELETE FROM session_names WHERE id=?1", [id])?,
        };
        self.bump_sessions_catalog();
        Ok(())
    }

    /// 刪除會話與它的名稱、綁定、主題、置頂、隱藏與訊息來源記錄；同一個交易，一次批次刪很多個也只各寫一次。
    pub fn delete_session(&self, id: &str) -> Result<()> {
        {
            let mut conn = self.0.lock().unwrap();
            let transaction = conn.transaction()?;
            // 收集該會話曾關聯的對話 ID，刪除後若已無其他會話共用該對話，一併清掉其來源與前言正文。
            let mut conversations = std::collections::HashSet::new();
            {
                let mut stmt = transaction
                    .prepare("SELECT agent_session_id FROM session_bindings WHERE session_id=?1")?;
                for row in stmt.query_map([id], |row| row.get::<_, String>(0))? {
                    if let Ok(conv) = row {
                        if !conv.is_empty() {
                            conversations.insert(conv);
                        }
                    }
                }
            }
            if let Ok(Some(conv)) = transaction
                .query_row(
                    "SELECT CASE WHEN json_valid(data) THEN json_extract(data,'$.agentSessionId') END
                     FROM sessions WHERE id=?1",
                    [id],
                    |row| row.get::<_, Option<String>>(0),
                )
                .optional()
            {
                if let Some(conv) = conv.filter(|c| !c.is_empty()) {
                    conversations.insert(conv);
                }
            }
            {
                let mut stmt = transaction.prepare(
                    "SELECT DISTINCT conversation_id FROM session_message_origins
                     WHERE session_id=?1 AND conversation_id IS NOT NULL",
                )?;
                for row in stmt.query_map([id], |row| row.get::<_, String>(0))? {
                    if let Ok(conv) = row {
                        if !conv.is_empty() {
                            conversations.insert(conv);
                        }
                    }
                }
            }
            transaction.execute("DELETE FROM sessions WHERE id=?1", [id])?;
            transaction.execute("DELETE FROM session_names WHERE id=?1", [id])?;
            transaction.execute("DELETE FROM session_bindings WHERE session_id=?1", [id])?;
            transaction.execute("DELETE FROM session_topics WHERE id=?1", [id])?;
            transaction.execute("DELETE FROM session_pins WHERE id=?1", [id])?;
            transaction.execute("DELETE FROM session_hidden WHERE id=?1", [id])?;
            transaction.execute("DELETE FROM session_reviews WHERE id=?1", [id])?;
            // 先清除該會話尚未綁定對話的來源記錄；已綁定對話的記錄統一在下方依每個對話只查一次是否仍有其他會話使用，
            // 避免對每一列來源執行相關子查詢掃描整張 sessions 表。
            let mut deleted_origins = transaction.execute(
                "DELETE FROM session_message_origins
                  WHERE session_id=?1 AND conversation_id IS NULL",
                [id],
            )?;
            for conv in conversations {
                let still_used: bool = transaction.query_row(
                    "SELECT EXISTS(SELECT 1 FROM session_bindings WHERE agent_session_id=?1)
                         OR EXISTS(SELECT 1 FROM sessions WHERE json_valid(data) AND json_extract(data,'$.agentSessionId')=?1)",
                    [&conv],
                    |row| row.get(0),
                )?;
                if !still_used {
                    deleted_origins += transaction.execute(
                        "DELETE FROM session_message_origins WHERE conversation_id IS NOT NULL AND conversation_id=?1",
                        [&conv],
                    )?;
                }
            }
            transaction.commit()?;
            if deleted_origins > 0 {
                crate::message_origin::bump_revision(self);
            }
            self.bump_sessions_catalog();
        }
        // 放開資料庫鎖後再以 `store.6 -> store.0` 順序同步清理待配對快取，避免死鎖。
        crate::message_origin::maybe_clear_pending(self, id, now());
        Ok(())
    }

    /// 後端剛啟動：上一次還在跑的會話，程序已經跟著舊的後端結束了，標成中斷，記下是這次啟動
    /// 停掉的（頁面提示一鍵恢復）。
    pub fn recover(&self) -> Result<()> {
        self.recover_except(&[])
    }

    /// 同上，`kept` 是保管程序還拿著、已經接回來的（照樣執行中，見 holder.rs）。
    pub fn recover_except(&self, kept: &[String]) -> Result<()> {
        let at = booted_at();
        for mut session in self.sessions()? {
            if session.status == "running" && !kept.contains(&session.id) {
                session.status = "interrupted".into();
                session.interrupted_at = Some(at);
                self.save_session(&session)?;
            }
        }
        Ok(())
    }

    // ───── 本機 CLI 帳號與切換交易資料表 ─────

    pub fn list_agent_accounts(&self, cli: &str) -> Result<Vec<AgentAccountRow>> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id,cli,name,identity_key,format_version,status,storage_mode,created_at,last_seen_at,updated_at
             FROM agent_accounts WHERE cli=?1 ORDER BY created_at ASC, rowid ASC",
        )?;
        let rows = stmt.query_map([cli], |row| {
            Ok(AgentAccountRow {
                id: row.get(0)?,
                cli: row.get(1)?,
                name: row.get(2)?,
                identity_key: row.get(3)?,
                format_version: row.get::<_, i64>(4)? as u32,
                status: row.get(5)?,
                storage_mode: row.get(6)?,
                created_at: row.get::<_, i64>(7)? as u64,
                last_seen_at: row.get::<_, i64>(8)? as u64,
                updated_at: row.get::<_, i64>(9)? as u64,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn agent_account(&self, cli: &str, id: &str) -> Result<Option<AgentAccountRow>> {
        let conn = self.0.lock().unwrap();
        Ok(conn
            .query_row(
                "SELECT id,cli,name,identity_key,format_version,status,storage_mode,created_at,last_seen_at,updated_at
                 FROM agent_accounts WHERE cli=?1 AND id=?2",
                params![cli, id],
                |row| {
                    Ok(AgentAccountRow {
                        id: row.get(0)?,
                        cli: row.get(1)?,
                        name: row.get(2)?,
                        identity_key: row.get(3)?,
                        format_version: row.get::<_, i64>(4)? as u32,
                        status: row.get(5)?,
                        storage_mode: row.get(6)?,
                        created_at: row.get::<_, i64>(7)? as u64,
                        last_seen_at: row.get::<_, i64>(8)? as u64,
                        updated_at: row.get::<_, i64>(9)? as u64,
                    })
                },
            )
            .optional()?)
    }

    pub fn find_agent_account_by_identity(
        &self,
        cli: &str,
        identity_key: &str,
    ) -> Result<Option<AgentAccountRow>> {
        let conn = self.0.lock().unwrap();
        Ok(conn
            .query_row(
                "SELECT id,cli,name,identity_key,format_version,status,storage_mode,created_at,last_seen_at,updated_at
                 FROM agent_accounts WHERE cli=?1 AND identity_key=?2 ORDER BY created_at ASC LIMIT 1",
                params![cli, identity_key],
                |row| {
                    Ok(AgentAccountRow {
                        id: row.get(0)?,
                        cli: row.get(1)?,
                        name: row.get(2)?,
                        identity_key: row.get(3)?,
                        format_version: row.get::<_, i64>(4)? as u32,
                        status: row.get(5)?,
                        storage_mode: row.get(6)?,
                        created_at: row.get::<_, i64>(7)? as u64,
                        last_seen_at: row.get::<_, i64>(8)? as u64,
                        updated_at: row.get::<_, i64>(9)? as u64,
                    })
                },
            )
            .optional()?)
    }

    pub fn insert_agent_account(&self, row: &AgentAccountRow) -> Result<()> {
        let mode = if row.storage_mode.is_empty() {
            "legacy"
        } else {
            row.storage_mode.as_str()
        };
        self.0.lock().unwrap().execute(
            "INSERT INTO agent_accounts
             (id,cli,name,identity_key,format_version,status,storage_mode,created_at,last_seen_at,updated_at)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
            params![
                row.id,
                row.cli,
                row.name,
                row.identity_key,
                row.format_version as i64,
                row.status,
                mode,
                row.created_at as i64,
                row.last_seen_at as i64,
                row.updated_at as i64,
            ],
        )?;
        Ok(())
    }

    pub fn update_agent_account_name(&self, cli: &str, id: &str, name: &str) -> Result<bool> {
        Ok(self.0.lock().unwrap().execute(
            "UPDATE agent_accounts SET name=?3, updated_at=?4 WHERE cli=?1 AND id=?2",
            params![cli, id, name, now() as i64],
        )? > 0)
    }

    pub fn update_agent_account_status(&self, cli: &str, id: &str, status: &str) -> Result<bool> {
        Ok(self.0.lock().unwrap().execute(
            "UPDATE agent_accounts SET status=?3, updated_at=?4 WHERE cli=?1 AND id=?2",
            params![cli, id, status, now() as i64],
        )? > 0)
    }

    pub fn update_agent_account_mode_and_status(
        &self,
        cli: &str,
        id: &str,
        storage_mode: &str,
        status: &str,
    ) -> Result<bool> {
        let at = now() as i64;
        Ok(self.0.lock().unwrap().execute(
            "UPDATE agent_accounts
             SET storage_mode=?3, status=?4, last_seen_at=?5, updated_at=?5
             WHERE cli=?1 AND id=?2",
            params![cli, id, storage_mode, status, at],
        )? > 0)
    }

    pub fn delete_agent_account_journals_for_cli(&self, cli: &str) -> Result<()> {
        self.0.lock().unwrap().execute(
            "DELETE FROM agent_account_journals WHERE cli=?1",
            params![cli],
        )?;
        Ok(())
    }

    /// 獨立設定檔目錄模式的原子切換交易：將先前 active 帳號退回 `previous_status`，
    /// 將 `to_id` 設為 active 並遞增世代。不碰任何令牌檔案。
    pub fn switch_profile_account(
        &self,
        cli: &str,
        to_id: &str,
        previous_status: &str,
    ) -> Result<u64> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction()?;
        let at = now() as i64;
        tx.execute(
            "UPDATE agent_accounts
             SET status=?2, updated_at=?3
             WHERE cli=?1 AND status='active' AND id<>?4",
            params![cli, previous_status, at, to_id],
        )?;
        let updated = tx.execute(
            "UPDATE agent_accounts
             SET status='active', last_seen_at=?3, updated_at=?3
             WHERE cli=?1 AND id=?2",
            params![cli, to_id, at],
        )?;
        if updated == 0 {
            anyhow::bail!("账号不存在");
        }
        let prev_gen: i64 = tx
            .query_row(
                "SELECT generation FROM agent_account_slots WHERE cli=?1",
                params![cli],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let next_gen = prev_gen.saturating_add(1);
        tx.execute(
            "INSERT INTO agent_account_slots (cli,active_account_id,generation,last_fingerprint,updated_at)
             VALUES (?1,?2,?3,NULL,?4)
             ON CONFLICT(cli) DO UPDATE SET
                active_account_id=excluded.active_account_id,
                generation=excluded.generation,
                last_fingerprint=NULL,
                updated_at=excluded.updated_at",
            params![cli, to_id, next_gen, at],
        )?;
        tx.commit()?;
        Ok(next_gen as u64)
    }

    pub fn touch_agent_account(
        &self,
        cli: &str,
        id: &str,
        format_version: u32,
        identity_key: Option<&str>,
    ) -> Result<()> {
        let at = now() as i64;
        self.0.lock().unwrap().execute(
            "UPDATE agent_accounts
             SET format_version=?3,
                 identity_key=COALESCE(?4, identity_key),
                 last_seen_at=?5,
                 updated_at=?5
             WHERE cli=?1 AND id=?2",
            params![cli, id, format_version as i64, identity_key, at],
        )?;
        Ok(())
    }

    pub fn delete_agent_account(&self, cli: &str, id: &str) -> Result<bool> {
        Ok(self.0.lock().unwrap().execute(
            "DELETE FROM agent_accounts WHERE cli=?1 AND id=?2",
            params![cli, id],
        )? > 0)
    }

    pub fn agent_account_slot(&self, cli: &str) -> Result<Option<AgentAccountSlotRow>> {
        let conn = self.0.lock().unwrap();
        Ok(conn
            .query_row(
                "SELECT cli,active_account_id,generation,last_fingerprint,updated_at
                 FROM agent_account_slots WHERE cli=?1",
                [cli],
                |row| {
                    Ok(AgentAccountSlotRow {
                        cli: row.get(0)?,
                        active_account_id: row.get(1)?,
                        generation: row.get::<_, i64>(2)? as u64,
                        last_fingerprint: row.get(3)?,
                        updated_at: row.get::<_, i64>(4)? as u64,
                    })
                },
            )
            .optional()?)
    }

    pub fn upsert_agent_account_slot(&self, slot: &AgentAccountSlotRow) -> Result<()> {
        self.0.lock().unwrap().execute(
            "INSERT INTO agent_account_slots (cli,active_account_id,generation,last_fingerprint,updated_at)
             VALUES (?1,?2,?3,?4,?5)
             ON CONFLICT(cli) DO UPDATE SET
                active_account_id=excluded.active_account_id,
                generation=excluded.generation,
                last_fingerprint=excluded.last_fingerprint,
                updated_at=excluded.updated_at",
            params![
                slot.cli,
                slot.active_account_id,
                slot.generation as i64,
                slot.last_fingerprint,
                slot.updated_at as i64,
            ],
        )?;
        Ok(())
    }

    pub fn list_agent_account_journals(&self) -> Result<Vec<AgentAccountJournalRow>> {
        let conn = self.0.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id,cli,slot_key,stage,from_account_id,to_account_id,expected_from_fp,expected_to_fp,
                    from_identity_key,to_identity_key,backup_id,scope_backup_id,logged_out_account_id,
                    from_is_new,note,created_at,updated_at
             FROM agent_account_journals ORDER BY created_at ASC, rowid ASC",
        )?;
        let rows = stmt.query_map([], Self::journal_row)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn agent_account_journal_for_cli(
        &self,
        cli: &str,
    ) -> Result<Option<AgentAccountJournalRow>> {
        let conn = self.0.lock().unwrap();
        Ok(conn
            .query_row(
                "SELECT id,cli,slot_key,stage,from_account_id,to_account_id,expected_from_fp,expected_to_fp,
                        from_identity_key,to_identity_key,backup_id,scope_backup_id,logged_out_account_id,
                        from_is_new,note,created_at,updated_at
                 FROM agent_account_journals WHERE cli=?1 ORDER BY created_at ASC LIMIT 1",
                [cli],
                Self::journal_row,
            )
            .optional()?)
    }

    fn journal_row(row: &rusqlite::Row) -> rusqlite::Result<AgentAccountJournalRow> {
        Ok(AgentAccountJournalRow {
            id: row.get(0)?,
            cli: row.get(1)?,
            slot_key: row.get(2)?,
            stage: row.get(3)?,
            from_account_id: row.get(4)?,
            to_account_id: row.get(5)?,
            expected_from_fp: row.get(6)?,
            expected_to_fp: row.get(7)?,
            from_identity_key: row.get(8)?,
            to_identity_key: row.get(9)?,
            backup_id: row.get(10)?,
            scope_backup_id: row.get(11)?,
            logged_out_account_id: row.get(12)?,
            from_is_new: row.get::<_, i64>(13)? != 0,
            note: row.get(14)?,
            created_at: row.get::<_, i64>(15)? as u64,
            updated_at: row.get::<_, i64>(16)? as u64,
        })
    }

    pub fn upsert_agent_account_journal(&self, journal: &AgentAccountJournalRow) -> Result<()> {
        self.0.lock().unwrap().execute(
            "INSERT INTO agent_account_journals
             (id,cli,slot_key,stage,from_account_id,to_account_id,expected_from_fp,expected_to_fp,
              from_identity_key,to_identity_key,backup_id,scope_backup_id,logged_out_account_id,
              from_is_new,note,created_at,updated_at)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17)
             ON CONFLICT(id) DO UPDATE SET
                stage=excluded.stage,
                from_account_id=excluded.from_account_id,
                expected_from_fp=excluded.expected_from_fp,
                expected_to_fp=excluded.expected_to_fp,
                from_identity_key=excluded.from_identity_key,
                to_identity_key=excluded.to_identity_key,
                backup_id=excluded.backup_id,
                scope_backup_id=excluded.scope_backup_id,
                logged_out_account_id=excluded.logged_out_account_id,
                from_is_new=excluded.from_is_new,
                note=excluded.note,
                updated_at=excluded.updated_at",
            params![
                journal.id,
                journal.cli,
                journal.slot_key,
                journal.stage,
                journal.from_account_id,
                journal.to_account_id,
                journal.expected_from_fp,
                journal.expected_to_fp,
                journal.from_identity_key,
                journal.to_identity_key,
                journal.backup_id,
                journal.scope_backup_id,
                journal.logged_out_account_id,
                if journal.from_is_new { 1i64 } else { 0i64 },
                journal.note,
                journal.created_at as i64,
                journal.updated_at as i64,
            ],
        )?;
        Ok(())
    }

    pub fn delete_agent_account_journal(&self, id: &str) -> Result<()> {
        self.0
            .lock()
            .unwrap()
            .execute("DELETE FROM agent_account_journals WHERE id=?1", [id])?;
        Ok(())
    }

    /// 偵測到本機 live 槽已在外部登出時，將原使用中帳號改為 `logged_out` 並清空槽位綁定。
    pub fn mark_agent_account_logged_out(&self, cli: &str, account_id: &str) -> Result<()> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction()?;
        let at = now() as i64;
        tx.execute(
            "UPDATE agent_accounts SET status='logged_out', updated_at=?3
             WHERE cli=?1 AND id=?2 AND status='active'",
            params![cli, account_id, at],
        )?;
        tx.execute(
            "UPDATE agent_account_slots
             SET active_account_id=NULL, last_fingerprint=NULL, updated_at=?2
             WHERE cli=?1 AND active_account_id=?3",
            params![cli, at, account_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// 單一 SQLite 交易內提交切換結果：來源帳號改為停放、外部已登出原帳號改為 `logged_out`、
    /// 目標帳號改為使用中、槽位世代遞增、journal 推進至 `db_committed`。回傳新的世代值。
    pub fn commit_account_switch(
        &self,
        journal_id: &str,
        cli: &str,
        from_account_id: Option<&str>,
        logged_out_account_id: Option<&str>,
        to_account_id: &str,
        fingerprint: &str,
    ) -> Result<u64> {
        let mut conn = self.0.lock().unwrap();
        let tx = conn.transaction()?;
        let at = now() as i64;
        if let Some(from) = from_account_id {
            if from != to_account_id {
                tx.execute(
                    "UPDATE agent_accounts SET status='parked', updated_at=?3 WHERE cli=?1 AND id=?2",
                    params![cli, from, at],
                )?;
            }
        }
        if let Some(logged_out) = logged_out_account_id {
            if logged_out != to_account_id && Some(logged_out) != from_account_id {
                tx.execute(
                    "UPDATE agent_accounts SET status='logged_out', updated_at=?3 WHERE cli=?1 AND id=?2",
                    params![cli, logged_out, at],
                )?;
            }
        }
        // 防呆：同一 CLI 同時只能有一個 active 帳號。
        tx.execute(
            "UPDATE agent_accounts SET status='logged_out', updated_at=?3
             WHERE cli=?1 AND id!=?2 AND status='active'",
            params![cli, to_account_id, at],
        )?;
        tx.execute(
            "UPDATE agent_accounts SET status='active', last_seen_at=?3, updated_at=?3 WHERE cli=?1 AND id=?2",
            params![cli, to_account_id, at],
        )?;
        let current_gen: i64 = tx
            .query_row(
                "SELECT generation FROM agent_account_slots WHERE cli=?1",
                [cli],
                |row| row.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let next_gen = current_gen + 1;
        tx.execute(
            "INSERT INTO agent_account_slots (cli,active_account_id,generation,last_fingerprint,updated_at)
             VALUES (?1,?2,?3,?4,?5)
             ON CONFLICT(cli) DO UPDATE SET
                active_account_id=excluded.active_account_id,
                generation=excluded.generation,
                last_fingerprint=excluded.last_fingerprint,
                updated_at=excluded.updated_at",
            params![cli, to_account_id, next_gen, fingerprint, at],
        )?;
        tx.execute(
            "UPDATE agent_account_journals SET stage='db_committed', updated_at=?2 WHERE id=?1",
            params![journal_id, at],
        )?;
        tx.commit()?;
        Ok(next_gen as u64)
    }

    /// 查詢專案的 `worktree.setup` 命令雜湊是否已獲使用者明確信任。
    pub fn is_worktree_setup_trusted(
        &self,
        project_path: &str,
        commands_hash: &str,
    ) -> Result<bool> {
        let conn = self.0.lock().unwrap();
        let stored: Option<String> = conn
            .query_row(
                "SELECT commands_hash FROM worktree_setup_trust WHERE project_path=?1",
                [project_path],
                |row| row.get(0),
            )
            .optional()?;
        Ok(stored.as_deref() == Some(commands_hash))
    }

    /// 記錄使用者對指定專案 `worktree.setup` 命令雜湊的信任授權。
    pub fn approve_worktree_setup(&self, project_path: &str, commands_hash: &str) -> Result<()> {
        let at = now() as i64;
        let conn = self.0.lock().unwrap();
        conn.execute(
            "INSERT INTO worktree_setup_trust (project_path, commands_hash, approved_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(project_path) DO UPDATE SET
                commands_hash = excluded.commands_hash,
                approved_at = excluded.approved_at",
            params![project_path, commands_hash, at],
        )?;
        Ok(())
    }

    /// 撤銷指定專案的 `worktree.setup` 信任授權。
    pub fn revoke_worktree_setup(&self, project_path: &str) -> Result<()> {
        let conn = self.0.lock().unwrap();
        conn.execute(
            "DELETE FROM worktree_setup_trust WHERE project_path=?1",
            [project_path],
        )?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn replacing_a_server_swaps_its_secret_but_never_brings_back_a_removed_one() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(root.path()).unwrap();
        store
            .put_server("a", r#"{"id":"a","name":"A"}"#, "access")
            .unwrap();
        assert!(store
            .replace_server("a", r#"{"id":"a","name":"A","device":"d"}"#, "device")
            .unwrap());
        assert_eq!(store.server_secret("a").unwrap().as_deref(), Some("device"));
        assert!(store.servers().unwrap()[0].contains(r#""device":"d""#));
        // 換的途中被移除：不重新加回。
        assert!(store.remove_server("a").unwrap());
        assert!(!store.replace_server("a", "{}", "device").unwrap());
        assert!(store.servers().unwrap().is_empty());
    }

    #[test]
    fn pool_replica_schema_preserves_existing_rows_on_upgrade() {
        let root = tempfile::tempdir().unwrap();
        let conn = Connection::open(root.path().join("tap-code.sqlite3")).unwrap();
        conn.execute_batch("CREATE TABLE pool_replicas (id TEXT PRIMARY KEY,server_id TEXT NOT NULL,folder_id TEXT NOT NULL,name TEXT NOT NULL,
            path TEXT NOT NULL,state TEXT NOT NULL DEFAULT 'not_cloned',epoch INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL,cloned_at INTEGER,checked_at INTEGER);
            CREATE TABLE pool_pushes(stream TEXT PRIMARY KEY,replica_id TEXT NOT NULL,session TEXT,tx TEXT,state TEXT NOT NULL,message TEXT,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL);
            INSERT INTO pool_replicas VALUES ('copy','server','folder','old','/example','ready',7,100,101,NULL);
            INSERT INTO pool_pushes VALUES ('stream','copy',NULL,NULL,'unknown',NULL,101,101);").unwrap();
        drop(conn);
        for _ in 0..2 {
            let store = Store::open(root.path()).unwrap();
            let db = store.0.lock().unwrap();
            assert_eq!(
                db.query_row(
                    "SELECT epoch,has_update,source_changed FROM pool_replicas WHERE id='copy'",
                    [],
                    |r| Ok((
                        r.get::<_, u64>(0)?,
                        r.get::<_, bool>(1)?,
                        r.get::<_, bool>(2)?
                    ))
                )
                .unwrap(),
                (7, false, false)
            );
            assert_eq!(
                db.query_row(
                    "SELECT state,commit_oid FROM pool_pushes WHERE stream='stream'",
                    [],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
                )
                .unwrap(),
                ("unknown".into(), None)
            );
        }
    }

    #[test]
    fn watchdog_outbox_schema_preserves_existing_queue_receipts_and_allows_new_episodes() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("PRAGMA foreign_keys=ON;").unwrap();
        let old=WATCHDOG_DELIVERY_TABLES.replace("episode INTEGER NOT NULL DEFAULT 1, UNIQUE(team_id,task_id,attempt_id,kind,episode)","UNIQUE(team_id,task_id,attempt_id,kind)")
            .replace("incident_id TEXT NOT NULL REFERENCES", "incident_id TEXT PRIMARY KEY REFERENCES")
            .replace("user_notified_at INTEGER,
        delivery_no INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(incident_id,delivery_no)","user_notified_at INTEGER");
        db.execute_batch(&old).unwrap();
        db.execute_batch("INSERT INTO team_watchdog_incidents VALUES('old','team','task','attempt','noProgress',100,200,'{}');
            INSERT INTO team_watchdog_outbox(incident_id,team_id,created_at,phase,queue_id,checkpoint) VALUES('old','team',100,'queued','original','cursor');").unwrap();
        migrate_watchdog_outbox(&db).unwrap();
        migrate_watchdog_outbox(&db).unwrap();
        let row:(String,String,String,u64)=db.query_row("SELECT phase,queue_id,checkpoint,delivery_no FROM team_watchdog_outbox WHERE incident_id='old'",[],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).unwrap();
        assert_eq!(
            row,
            ("queued".into(), "original".into(), "cursor".into(), 0)
        );
        db.execute("INSERT INTO team_watchdog_incidents VALUES('new','team','task','attempt','noProgress',300,NULL,'{}',2)",[]).unwrap();
        assert!(db.execute("INSERT INTO team_watchdog_incidents VALUES('duplicate','team','task','attempt','noProgress',400,NULL,'{}',3)",[]).is_err());
    }

    use super::*;

    #[test]
    fn checkpoint_writes_the_wal_back_and_leaves_only_the_database() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        for index in 0..50 {
            store
                .set_setting(&format!("checkpoint.{index}"), Some(&"x".repeat(2000)))
                .unwrap();
        }
        let wal = dir.path().join("tap-code.sqlite3-wal");
        assert!(std::fs::metadata(&wal).unwrap().len() > 32);
        store.checkpoint().unwrap();
        // 停止後卸載引擎照 WAL 不超過 32 位元組判斷沒有待保存的記錄。
        assert!(std::fs::metadata(&wal).map(|m| m.len()).unwrap_or(0) <= 32);
        // 只讀主資料庫（immutable，不看 WAL）也讀得到全部的資料。
        let uri = format!(
            "file:{}?mode=ro&immutable=1",
            dir.path().join("tap-code.sqlite3").display()
        );
        let reader = Connection::open_with_flags(
            uri,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_URI,
        )
        .unwrap();
        let count: i64 = reader
            .query_row(
                "SELECT COUNT(*) FROM settings WHERE key LIKE 'checkpoint.%'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 50);
    }

    #[test]
    fn old_team_data_gains_leader_terms_without_changing_its_members_or_wake_receipt() {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
        db.execute_batch("CREATE TABLE team_members (team_id TEXT NOT NULL, session_id TEXT NOT NULL, display_name TEXT NOT NULL, role TEXT NOT NULL, PRIMARY KEY(team_id,session_id));
            INSERT INTO team_members VALUES('legacy','original','统筹','leader');
            CREATE TABLE team_watchdog_wake(team_id TEXT PRIMARY KEY,leader_id TEXT NOT NULL,sleeping_at INTEGER NOT NULL);
            INSERT INTO team_watchdog_wake VALUES('legacy','original',33);").unwrap();
        drop(db);
        for _ in 0..2 {
            let store = Store::open(dir.path()).unwrap();
            let db = store.0.lock().unwrap();
            let saved: (String, String, u64, u64) = db
                .query_row(
                    "SELECT m.session_id,m.role,w.sleeping_at,w.leadership_epoch
                FROM team_members m JOIN team_watchdog_wake w ON w.team_id=m.team_id",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .unwrap();
            assert_eq!(saved, ("original".into(), "leader".into(), 33, 0));
            assert_eq!(
                db.query_row("SELECT count(*) FROM team_leader_terms", [], |r| r
                    .get::<_, u64>(0))
                    .unwrap(),
                0
            );
        }
    }

    #[test]
    fn old_team_members_backfill_color_index_by_sort_and_join_order_idempotently() {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
        db.execute_batch(
            "CREATE TABLE team_members (
                team_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                display_name TEXT NOT NULL,
                role TEXT NOT NULL DEFAULT 'member',
                sort_order INTEGER NOT NULL DEFAULT 0,
                joined_at INTEGER,
                PRIMARY KEY(team_id, session_id)
            );
            INSERT INTO team_members VALUES ('t1', 'lead', '统筹', 'leader', 0, 10);
            INSERT INTO team_members VALUES ('t1', 'deputy', '临时统筹', 'acting_leader', 0, 15);
            INSERT INTO team_members VALUES ('t1', 'm-late', '后加入同序', 'member', 2, 300);
            INSERT INTO team_members VALUES ('t1', 'm-first', '首位成员', 'member', 1, 500);
            INSERT INTO team_members VALUES ('t1', 'm-early', '先加入同序', 'member', 2, 100);",
        )
        .unwrap();
        drop(db);

        let read_colors = |store: &Store| -> Vec<(String, Option<i64>)> {
            let db = store.0.lock().unwrap();
            let mut stmt = db
                .prepare(
                    "SELECT session_id, color_index FROM team_members
                     WHERE team_id = 't1' ORDER BY session_id ASC",
                )
                .unwrap();
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
            rows
        };

        let expected_initial = vec![
            ("deputy".to_string(), None),
            ("lead".to_string(), None),
            ("m-early".to_string(), Some(1)),
            ("m-first".to_string(), Some(0)),
            ("m-late".to_string(), Some(2)),
        ];

        let store = Store::open(dir.path()).unwrap();
        assert_eq!(read_colors(&store), expected_initial);
        // 移除 0 號成員後重複開啟資料庫，既有成員的編號維持 1、2 不重排。
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "DELETE FROM team_members WHERE team_id = 't1' AND session_id = 'm-first'",
                [],
            )
            .unwrap();
        drop(store);

        for _ in 0..2 {
            let reopened = Store::open(dir.path()).unwrap();
            assert_eq!(
                read_colors(&reopened),
                vec![
                    ("deputy".to_string(), None),
                    ("lead".to_string(), None),
                    ("m-early".to_string(), Some(1)),
                    ("m-late".to_string(), Some(2)),
                ]
            );
        }
    }

    #[test]
    fn old_team_batches_gain_integrating_at_without_losing_the_existing_row() {
        let dir = tempfile::tempdir().unwrap();
        let db = Connection::open(dir.path().join("tap-code.sqlite3")).unwrap();
        db.execute_batch(
            "CREATE TABLE team_batches (
                team_id TEXT NOT NULL, id TEXT NOT NULL, requirement_id TEXT, title TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'running', merged_commit TEXT,
                started_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, ended_at INTEGER,
                PRIMARY KEY (team_id, id)
             );
             INSERT INTO team_batches (team_id,id,title,status,started_at,updated_at)
             VALUES ('legacy','B1','旧批次','integrating',10,20);",
        )
        .unwrap();
        assert!(db
            .prepare("SELECT integrating_at FROM team_batches")
            .is_err());
        drop(db);
        {
            let store = Store::open(dir.path()).unwrap();
            let db = store.0.lock().unwrap();
            let round: u64 = db
                .query_row(
                    "SELECT integration_round FROM team_batches WHERE team_id='legacy' AND id='B1'",
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(round, 0, "舊批次的輪次從 0 開始、不回填");
        }

        for integrating_at in [None, Some(30u64)] {
            let store = Store::open(dir.path()).unwrap();
            let db = store.0.lock().unwrap();
            let row: (String, String, u64, u64, Option<u64>) = db
                .query_row(
                    "SELECT title,status,started_at,updated_at,integrating_at
                 FROM team_batches WHERE team_id='legacy' AND id='B1'",
                    [],
                    |row| {
                        Ok((
                            row.get(0)?,
                            row.get(1)?,
                            row.get(2)?,
                            row.get(3)?,
                            row.get(4)?,
                        ))
                    },
                )
                .unwrap();
            assert_eq!(
                row,
                (
                    "旧批次".into(),
                    "integrating".into(),
                    10,
                    20,
                    integrating_at
                )
            );
            if integrating_at.is_none() {
                db.execute(
                    "UPDATE team_batches SET integrating_at=30 WHERE id='B1'",
                    [],
                )
                .unwrap();
            }
        }
    }

    #[test]
    fn old_team_tasks_gain_delivery_fields_without_changing_running_tasks() {
        let directory = tempfile::tempdir().unwrap();
        let conn = Connection::open(directory.path().join("tap-code.sqlite3")).unwrap();
        conn.execute_batch("CREATE TABLE team_tasks (id TEXT PRIMARY KEY, team_id TEXT NOT NULL, code TEXT NOT NULL, assignee_session_id TEXT, title TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', worktree_branch TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
            INSERT INTO team_tasks VALUES ('legacy', 'team', 'T01', 'member', '任务', 'running', NULL, 1, 1);").unwrap();
        drop(conn);
        let store = Store::open(directory.path()).unwrap();
        let state: (String, Option<String>, Option<i64>, Option<i64>) = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT status, queue_id, delivered_at, finished_at FROM team_tasks WHERE id = 'legacy'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .unwrap();
        assert_eq!(state, ("running".to_string(), None, None, None));
    }

    const FIRST: &str = "6f1e3d2c-8b7a-4c69-9e58-1d2c3b4a5f60";
    const SECOND: &str = "0b5c4a8e-5d55-4c1d-9a39-2f1f0e3b7a11";

    fn session(id: &str, binding: Option<&str>) -> SessionInfo {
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
            id: id.into(),
            project_id: "project".into(),
            title: "原生会话".into(),
            agent: "claude".into(),
            executable: "claude".into(),
            args: vec![],
            created_at: 1,
            status: "running".into(),
            exit_code: None,
            terminal_title: None,
            agent_session_id: binding.map(String::from),
            replaces: None,
            worktree: None,
            parent: None,
            compare: None,
            profile: None,
            interrupted_at: None,
        }
    }

    #[test]
    fn recovered_queue_never_overwrites_an_unarchived_record() {
        use crate::queue::Queue;
        use std::sync::Arc;
        let directory = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(directory.path()).unwrap());
        store.save_session(&session(FIRST, None)).unwrap();
        let original = "[{";
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "INSERT INTO session_queues VALUES (?1, ?2)",
                [FIRST, original],
            )
            .unwrap();
            db.execute_batch("CREATE TEMP TRIGGER fail_archive BEFORE UPDATE OF id ON session_queues BEGIN SELECT RAISE(ABORT, 'busy'); END;").unwrap();
        }
        let mut queue = Queue::recover(store.clone(), FIRST, "测试");
        assert!(queue.is_empty());
        assert!(queue.push("新消息", 10).is_err());
        assert!(queue.is_empty());
        store
            .0
            .lock()
            .unwrap()
            .execute_batch("DROP TRIGGER fail_archive")
            .unwrap();
        let item = queue.push("新消息", 10).unwrap();
        assert_eq!(store.session_queue(FIRST).unwrap(), [item]);
        let archived: String = store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT data FROM session_queues WHERE id GLOB ?1",
                [format!("{FIRST}:unreadable:*")],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(archived, original);
    }

    #[test]
    fn queue_legacy_origin_migration_preserves_combined_and_split_user_briefings() {
        use crate::queue::{QueueOrigin, TeamKind};
        let dir = tempfile::tempdir().unwrap();
        let store = std::sync::Arc::new(Store::open(dir.path()).unwrap());
        store.save_session(&session(FIRST, None)).unwrap();
        let old = serde_json::json!([
            {"id":"combined","text":"【Tap-Code 团队说明】说明\n以下是用户的消息：\n请继续","at":1,"state":"pending"},
            {"id":"briefing","text":"【Tap-Code 角色说明】说明\n【Tap-Code 验证结果】也是这段说明中的示例","at":2,"state":"pending"},
            {"id":"continued","text":"【Tap-Code 附加内容（续）】\n以下是本次的消息：","at":2,"state":"pending"},
            {"id":"input","text":"用户正文","at":2,"state":"pending"},
            {"id":"verify","text":"【Tap-Code 角色说明】说明\n【Tap-Code 验证结果】检查通过","at":3,"state":"pending"}
        ]);
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO session_queues VALUES (?1,?2)",
                params![FIRST, old.to_string()],
            )
            .unwrap();
        let queue = crate::queue::Queue::reattach(store.clone(), FIRST).unwrap();
        assert!(queue.items()[..4]
            .iter()
            .all(|item| item.origin == Some(QueueOrigin::User)));
        assert_eq!(
            queue.items()[4].origin,
            Some(QueueOrigin::Team {
                kind: TeamKind::Notice
            })
        );
        let (reloaded, inferred) = store.session_queue_with_legacy_origin(FIRST).unwrap();
        assert!(!inferred);
        assert_eq!(queue.items(), reloaded);
    }

    #[test]
    fn queue_legacy_origin_migration_write_failure_does_not_discard_the_queue() {
        let dir = tempfile::tempdir().unwrap();
        let store = std::sync::Arc::new(Store::open(dir.path()).unwrap());
        store.save_session(&session(FIRST, None)).unwrap();
        let raw = r#"[{"id":"old","text":"旧消息","at":1,"state":"pending"}]"#;
        {
            let db = store.0.lock().unwrap();
            db.execute(
                "INSERT INTO session_queues VALUES (?1,?2)",
                params![FIRST, raw],
            )
            .unwrap();
            db.execute_batch("CREATE TEMP TRIGGER fail_queue_normalization BEFORE INSERT ON session_queues BEGIN SELECT RAISE(ABORT, 'blocked'); END;").unwrap();
        }
        let mut queue = crate::queue::Queue::recover(store.clone(), FIRST, "测试");
        assert_eq!(queue.items().len(), 1);
        assert_eq!(queue.items()[0].id, "old");
        assert_eq!(
            queue.items()[0].origin,
            Some(crate::queue::QueueOrigin::User)
        );
        {
            let db = store.0.lock().unwrap();
            let result: (String, String) = db
                .query_row("SELECT id,data FROM session_queues", [], |row| {
                    Ok((row.get(0)?, row.get(1)?))
                })
                .unwrap();
            assert_eq!(result, (FIRST.into(), raw.into()));
            db.execute_batch("DROP TRIGGER fail_queue_normalization")
                .unwrap();
        }
        queue.push("再次保存", 2).unwrap();
        let (items, inferred) = store.session_queue_with_legacy_origin(FIRST).unwrap();
        assert!(!inferred);
        assert_eq!(items, queue.items());
    }

    #[test]
    fn a_database_without_queues_upgrades_and_older_session_writes_still_work() {
        let directory = tempfile::tempdir().unwrap();
        let database = directory.path().join("tap-code.sqlite3");
        let legacy = Connection::open(&database).unwrap();
        legacy
            .execute_batch("CREATE TABLE sessions (id TEXT PRIMARY KEY, data TEXT NOT NULL)")
            .unwrap();
        let session = session(FIRST, None);
        legacy
            .execute(
                "INSERT INTO sessions VALUES (?1,?2)",
                params![FIRST, serde_json::to_string(&session).unwrap()],
            )
            .unwrap();
        let store = std::sync::Arc::new(Store::open(directory.path()).unwrap());
        let mut queue = crate::queue::Queue::reattach(store.clone(), FIRST).unwrap();
        assert!(queue.is_empty());
        let item = queue.push("保留原因", 10).unwrap();
        let failure = crate::sessions::SendFailure {
            reason: "写入失败".into(),
            partial: false,
        };
        queue.finish(&item.id, Some(&failure)).unwrap();
        let loaded = crate::queue::Queue::reattach(store.clone(), FIRST).unwrap();
        assert_eq!(loaded.items()[0].error.as_deref(), Some("写入失败"));
        assert!(!loaded.items()[0].partial);
        legacy
            .execute("DELETE FROM sessions WHERE id=?1", [FIRST])
            .unwrap();
        assert!(store.session_queue(FIRST).unwrap().is_empty());
    }

    #[test]
    fn queues_survive_reopen_and_interrupted_sends_require_a_decision() {
        use crate::queue::{CliState, Delivery, Queue};
        use std::sync::Arc;
        let directory = tempfile::tempdir().unwrap();
        let open = || Arc::new(Store::open(directory.path()).unwrap());
        let store = open();
        let mut session = session(FIRST, None);
        store.save_session(&session).unwrap();
        let mut queue = Queue::reattach(store.clone(), FIRST).unwrap();
        let first = queue.push("第一条", 10).unwrap();
        let second = queue.push("第二条", 20).unwrap();
        queue.start(&first.id).unwrap();
        assert_eq!(
            store.session_queue(FIRST).unwrap()[0].state,
            Delivery::Sending
        );
        drop(queue);
        drop(store);
        let store = open();
        let mut queue = Queue::reattach(store.clone(), FIRST).unwrap();
        let failed = &queue.items()[0];
        assert_eq!(
            (&failed.id, &failed.text, failed.at),
            (&first.id, &first.text, first.at)
        );
        assert!(failed.partial && failed.error.is_some() && failed.state == Delivery::Failed);
        assert_eq!(queue.items()[1], second);
        assert_eq!(store.session_queue(FIRST).unwrap(), queue.items());
        assert_eq!(
            Queue::reattach(store.clone(), FIRST).unwrap().items(),
            queue.items()
        );
        for time in 0..3 {
            assert!(queue.next(CliState::Idle, time).is_none());
        }
        queue.retry(&first.id).unwrap();
        queue.edit(&second.id, "改写").unwrap();
        queue.remove(&first.id).unwrap();
        assert_eq!(store.session_queue(FIRST).unwrap(), queue.items());
        session.status = "exited".into();
        store.update_session(&session).unwrap();
        assert!(store.session_queue(FIRST).unwrap().is_empty());
        assert!(queue.push("结束", 30).is_err());
        let other = self::session(SECOND, None);
        store.save_session(&other).unwrap();
        Queue::persistent(store.clone(), SECOND)
            .push("删除", 30)
            .unwrap();
        store.delete_session(SECOND).unwrap();
        assert!(store.session_queue(SECOND).unwrap().is_empty());
    }

    #[test]
    fn projects_can_be_renamed_and_removed_once_empty() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(&directory.path().join("data")).unwrap();
        let start = store.projects_revision();
        let project = store
            .add_project("  应用  ", directory.path().to_str().unwrap())
            .unwrap();
        assert_eq!(project.name, "应用");
        assert_eq!(store.projects_revision(), start + 1);
        // 改名：去掉頭尾空白，路徑不變；名稱不能空、不能太長；沒有這個項目是 None。
        let renamed = store
            .rename_project(&project.id, " 网站 ")
            .unwrap()
            .unwrap();
        assert_eq!(
            (renamed.name.as_str(), renamed.path),
            ("网站", project.path.clone())
        );
        assert_eq!(store.projects_revision(), start + 2);
        assert!(store.rename_project(&project.id, "   ").is_err());
        assert!(store
            .rename_project(&project.id, &"长".repeat(101))
            .is_err());
        assert!(store.rename_project("missing", "名字").unwrap().is_none());
        assert_eq!(store.projects_revision(), start + 2);
        // 還有會話（含已隱藏的）時不移除。
        let mut info = session(FIRST, None);
        info.project_id = project.id.clone();
        store.save_session(&info).unwrap();
        store.set_session_hidden(FIRST, Some(1)).unwrap();
        assert_eq!(store.project_sessions(&project.id).unwrap(), [FIRST]);
        assert!(store.delete_project(&project.id).is_err());
        store.delete_session(FIRST).unwrap();
        assert!(store.delete_project(&project.id).unwrap());
        assert!(store.projects().unwrap().is_empty());
        assert_eq!(store.projects_revision(), start + 3);
        assert!(!store.delete_project(&project.id).unwrap());
        // 只是 Tap-Code 的紀錄：資料夾還在。
        assert!(directory.path().is_dir());
    }

    #[test]
    fn a_restart_marks_running_sessions_interrupted_at_this_boot() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        store
            .save_session(&session("running", Some(FIRST)))
            .unwrap();
        let mut ended = session("ended", Some(SECOND));
        ended.status = "exited".into();
        store.save_session(&ended).unwrap();
        store.recover().unwrap();
        let running = store.session("running").unwrap();
        assert_eq!(running.status, "interrupted");
        assert_eq!(running.interrupted_at, Some(booted_at()));
        // 早就結束的不算這次重啟停掉的。
        let ended = store.session("ended").unwrap();
        assert_eq!(
            (ended.status.as_str(), ended.interrupted_at),
            ("exited", None)
        );
        // 頁面拿到的欄位名稱。
        assert_eq!(
            serde_json::to_value(&running).unwrap()["interruptedAt"],
            serde_json::json!(booted_at())
        );
    }

    #[test]
    fn companion_shells_remember_their_parent_and_old_records_have_none() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        store.save_session(&session("main", Some(FIRST))).unwrap();
        store.save_session(&session("other", None)).unwrap();
        for (id, parent) in [("t1", "main"), ("t2", "other"), ("t3", "main")] {
            let mut shell = session(id, None);
            shell.agent = "shell".into();
            shell.parent = Some(parent.into());
            store.save_session(&shell).unwrap();
        }
        // 舊版存的資料沒有 parent：照樣讀得出來，是一般會話。
        let mut old = serde_json::to_value(session("old", None)).unwrap();
        old.as_object_mut().unwrap().remove("parent");
        store
            .0
            .lock()
            .unwrap()
            .execute("INSERT INTO sessions VALUES ('old', ?1)", [old.to_string()])
            .unwrap();
        assert!(store.session("old").unwrap().parent.is_none());
        // 一般會話存的時候不寫這個欄位，舊版讀得懂。
        let data: String = store
            .0
            .lock()
            .unwrap()
            .query_row("SELECT data FROM sessions WHERE id='main'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(!data.contains("parent"));
        assert_eq!(store.session("t3").unwrap().parent.as_deref(), Some("main"));

        let ids = |list: Vec<SessionInfo>| list.into_iter().map(|s| s.id).collect::<Vec<_>>();
        assert_eq!(ids(store.companions(Some("main")).unwrap()), ["t1", "t3"]);
        assert_eq!(ids(store.companions(Some("other")).unwrap()), ["t2"]);
        assert_eq!(ids(store.companions(None).unwrap()), ["t1", "t2", "t3"]);
        assert!(store.companions(Some("old")).unwrap().is_empty());
        // 一般會話的清單照舊全部列出（過濾在 `Manager::list`）。
        assert_eq!(store.sessions().unwrap().len(), 6);
    }

    #[test]
    fn saving_sessions_remembers_every_binding_in_order() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        // 還沒對上 CLI 的對話時不記。
        store.save_session(&session("a", None)).unwrap();
        assert!(store.session_bindings("a").unwrap().is_empty());
        store.save_session(&session("a", Some(FIRST))).unwrap();
        // 時間相同時依 ID 排序：隔開一點，確認先綁定的排在前面（SECOND 的 ID 比較小）。
        std::thread::sleep(std::time::Duration::from_millis(5));
        store.save_session(&session("a", Some(SECOND))).unwrap();
        // 回到先前的對話、或只是更新標題：不重複記，也不改第一次的時間。
        store.save_session(&session("a", Some(FIRST))).unwrap();
        store.save_session(&session("b", Some(SECOND))).unwrap();
        assert_eq!(store.session_bindings("a").unwrap(), [FIRST, SECOND]);
        assert_eq!(store.session_bindings("b").unwrap(), [SECOND]);
        assert_eq!(
            store.session("a").unwrap().agent_session_id.as_deref(),
            Some(FIRST)
        );
        assert!(store.session_bindings("missing").unwrap().is_empty());

        store.delete_session("a").unwrap();
        assert!(store.session_bindings("a").unwrap().is_empty());
        assert_eq!(store.session_bindings("b").unwrap(), [SECOND]);
    }

    #[test]
    fn pins_are_kept_until_unpinned_or_deleted() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        store.save_session(&session("a", None)).unwrap();
        store.set_session_pin("a", Some(5)).unwrap();
        store.set_session_pin("a", Some(9)).unwrap();
        assert_eq!(store.session_pins().unwrap().get("a"), Some(&9));
        store.set_session_pin("a", None).unwrap();
        assert!(store.session_pins().unwrap().is_empty());
        store.set_session_pin("a", Some(1)).unwrap();
        store.delete_session("a").unwrap();
        assert!(store.session_pins().unwrap().is_empty());
    }

    #[test]
    fn hidden_sessions_keep_their_record_until_unhidden_or_deleted() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        store.save_session(&session("a", Some(FIRST))).unwrap();
        store.save_session(&session("b", None)).unwrap();
        store.set_session_name("a", Some("修复登录")).unwrap();
        store.set_session_pin("a", Some(3)).unwrap();
        store.set_session_hidden("a", Some(5)).unwrap();
        assert_eq!(store.session_hidden().unwrap().get("a"), Some(&5));
        assert!(!store.session_hidden().unwrap().contains_key("b"));
        // 隱藏只是不顯示：紀錄、名稱、置頂與綁定都還在。
        assert_eq!(
            store.session("a").unwrap().agent_session_id.as_deref(),
            Some(FIRST)
        );
        assert_eq!(store.session_name("a").as_deref(), Some("修复登录"));
        assert_eq!(store.session_pins().unwrap().get("a"), Some(&3));
        assert_eq!(store.session_bindings("a").unwrap(), [FIRST]);
        // 背景更新（退出狀態、標題）不影響隱藏。
        let mut exited = session("a", Some(FIRST));
        exited.status = "exited".into();
        assert!(store.update_session(&exited).unwrap());
        assert_eq!(store.session_hidden().unwrap().get("a"), Some(&5));
        store.set_session_hidden("a", None).unwrap();
        assert!(store.session_hidden().unwrap().is_empty());
        store.set_session_hidden("a", Some(7)).unwrap();
        store.delete_session("a").unwrap();
        assert!(store.session_hidden().unwrap().is_empty());
    }

    #[test]
    fn bootstrap_token_is_issued_once_even_after_revocation() {
        let dir = tempfile::tempdir().unwrap();
        let first = Store::open(dir.path()).unwrap();
        let second = Store::open(dir.path()).unwrap();
        let ready = std::sync::Barrier::new(2);
        let (issued, other) = std::thread::scope(|scope| {
            let a = scope.spawn(|| {
                ready.wait();
                first.bootstrap_token().unwrap()
            });
            ready.wait();
            let b = second.bootstrap_token().unwrap();
            (a.join().unwrap(), b)
        });
        let secret = issued.or(other).expect("必須發出一把憑據");
        let tokens = first.tokens().unwrap();
        assert_eq!(tokens.as_array().unwrap().len(), 1);
        assert_eq!(tokens[0]["label"], "初始访问凭据");
        assert!(first.authenticate(&secret).is_some());
        assert!(second.bootstrap_token().unwrap().is_none());
        assert!(first.revoke(tokens[0]["id"].as_str().unwrap()).unwrap());
        assert!(first.authenticate(&secret).is_none());
        assert!(second.bootstrap_token().unwrap().is_none());
    }

    #[test]
    fn bootstrap_token_keeps_existing_credentials_and_propagates_database_errors() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        store
            .create_token_with("其他设备", Some(now() - 1))
            .unwrap();
        assert!(store.bootstrap_token().unwrap().is_none());
        let valid = store.create_token("临时凭据").unwrap();
        store
            .create_device(valid["id"].as_str().unwrap(), "现有设备", None)
            .unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM tokens", [])
            .unwrap();
        assert!(store.bootstrap_token().unwrap().is_none());
        store
            .0
            .lock()
            .unwrap()
            .execute_batch("DROP TABLE devices;")
            .unwrap();
        assert!(store.bootstrap_token().is_err());
        assert!(store.tokens().unwrap_err().is::<rusqlite::Error>());
    }

    #[test]
    fn tokens_can_expire_and_be_viewed_again() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        // 有效期內能用、能再看；它底下的裝置憑據也能用
        let lasting = store
            .create_token_with("手机", Some(now() + 86_400_000))
            .unwrap();
        let secret = lasting["token"].as_str().unwrap();
        let id = lasting["id"].as_str().unwrap();
        assert!(store.authenticate(secret).is_some());
        assert_eq!(store.token_secret(id).unwrap().as_deref(), Some(secret));
        let device = store.create_device(id, "iPhone", None).unwrap();
        assert!(store
            .authenticate(device["secret"].as_str().unwrap())
            .is_some());
        // 過期了：它與它底下的裝置都不能再用
        let expired = store.create_token_with("旧的", Some(now() - 1)).unwrap();
        let expired_id = expired["id"].as_str().unwrap();
        let old_device = store.create_device(expired_id, "旧手机", None).unwrap();
        assert!(store
            .authenticate(expired["token"].as_str().unwrap())
            .is_none());
        assert!(store
            .authenticate(old_device["secret"].as_str().unwrap())
            .is_none());
        assert!(!store.credential_exists(expired_id));
        assert!(!store.credential_exists(old_device["id"].as_str().unwrap()));
        // 之後改有效期：延長過期的，它與它底下的裝置又能用；縮短到過去就不能用；找不到的回傳 false
        assert!(store
            .set_token_expiry(expired_id, Some(now() + 7 * 86_400_000))
            .unwrap());
        assert!(store
            .authenticate(expired["token"].as_str().unwrap())
            .is_some());
        assert!(store
            .authenticate(old_device["secret"].as_str().unwrap())
            .is_some());
        assert!(store.set_token_expiry(expired_id, Some(now() - 1)).unwrap());
        assert!(store
            .authenticate(old_device["secret"].as_str().unwrap())
            .is_none());
        assert!(store.set_token_expiry(expired_id, None).unwrap());
        assert!(store.credential_exists(expired_id));
        assert!(!store.set_token_expiry("missing", None).unwrap());
        // 清單寫出到期時間與能不能再看
        let listed = store.tokens().unwrap();
        let entry = listed
            .as_array()
            .unwrap()
            .iter()
            .find(|token| token["id"] == id)
            .unwrap()
            .clone();
        assert_eq!(entry["viewable"], true);
        assert!(entry["expiresAt"].as_i64().is_some());
        // 資料庫裡只有加密後的值；換一個資料目錄（鑰匙不同）解不開
        let sealed: Vec<u8> = store
            .0
            .lock()
            .unwrap()
            .query_row("SELECT secret FROM tokens WHERE id=?1", [id], |row| {
                row.get(0)
            })
            .unwrap();
        assert!(!String::from_utf8_lossy(&sealed).contains(secret));
        let other = Store::open(tempfile::tempdir().unwrap().path()).unwrap();
        assert!(other.unseal(&sealed).is_err());
        // 早期建的（沒有存值）看不到
        store
            .0
            .lock()
            .unwrap()
            .execute("UPDATE tokens SET secret=NULL WHERE id=?1", [id])
            .unwrap();
        assert_eq!(store.token_secret(id).unwrap(), None);
        // 同一個資料目錄重新打開：鑰匙沿用
        let token = store.create_token("电脑").unwrap();
        drop(store);
        let reopened = Store::open(directory.path()).unwrap();
        assert_eq!(
            reopened
                .token_secret(token["id"].as_str().unwrap())
                .unwrap()
                .as_deref(),
            token["token"].as_str()
        );
    }

    #[test]
    fn push_stops_when_the_credential_expires() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let subscription = |n: usize| PushSubscription {
            endpoint: format!("https://web.push.apple.com/device-{n}"),
            p256dh: format!("key-{n}"),
            auth: format!("auth-{n}"),
            origin: None,
        };
        let phone = store
            .create_token_with("手机", Some(now() + 86_400_000))
            .unwrap()["id"]
            .as_str()
            .unwrap()
            .to_string();
        let device = store.create_device(&phone, "iPhone", None).unwrap()["id"]
            .as_str()
            .unwrap()
            .to_string();
        let laptop = store.create_token("电脑").unwrap()["id"]
            .as_str()
            .unwrap()
            .to_string();
        store
            .save_push_subscription(&subscription(1), &phone)
            .unwrap();
        store
            .save_push_subscription(&subscription(2), &device)
            .unwrap();
        store
            .save_push_subscription(&subscription(3), &laptop)
            .unwrap();
        assert_eq!(store.push_subscriptions().unwrap().len(), 3);
        // 手機的訪問凭据過期：它與它底下的裝置都收不到推送，訂閱順便刪掉；別的不受影響。
        store.set_token_expiry(&phone, Some(now() - 1)).unwrap();
        assert_eq!(store.push_subscriptions().unwrap(), [subscription(3)]);
        assert!(store
            .push_subscription(&subscription(2).endpoint)
            .unwrap()
            .is_none());
        let left: i64 = store
            .0
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM push_subscriptions", [], |row| {
                row.get(0)
            })
            .unwrap();
        assert_eq!(left, 1);
        // 延長之後，裝置下次打開時再交一次訂閱就又收得到。
        store.set_token_expiry(&phone, None).unwrap();
        store
            .save_push_subscription(&subscription(2), &device)
            .unwrap();
        assert_eq!(
            store.push_subscription(&subscription(2).endpoint).unwrap(),
            Some(subscription(2))
        );
        assert_eq!(store.push_subscriptions().unwrap().len(), 2);
    }

    #[test]
    fn push_subscriptions_follow_their_token() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let token = |label: &str| {
            store.create_token(label).unwrap()["id"]
                .as_str()
                .unwrap()
                .to_string()
        };
        let (phone, laptop) = (token("手机"), token("电脑"));
        let subscription = |n: usize| PushSubscription {
            endpoint: format!("https://web.push.apple.com/device-{n}"),
            p256dh: format!("key-{n}"),
            auth: format!("auth-{n}"),
            origin: Some("https://tap.example.com".into()),
        };
        store
            .save_push_subscription(&subscription(1), &phone)
            .unwrap();
        store
            .save_push_subscription(&subscription(2), &laptop)
            .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(2));
        // 同一份訂閱再交一次（每次打開頁面都會）：更新金鑰，不重複。
        let mut renewed = subscription(1);
        renewed.auth = "auth-new".into();
        renewed.origin = None;
        store.save_push_subscription(&renewed, &phone).unwrap();
        assert_eq!(
            store.push_subscriptions().unwrap(),
            [subscription(2), renewed.clone()]
        );
        assert_eq!(
            store.push_subscription(&renewed.endpoint).unwrap(),
            Some(renewed.clone())
        );

        // 每個憑據只留最近的幾份。
        for n in 10..10 + PUSH_PER_TOKEN as usize {
            std::thread::sleep(std::time::Duration::from_millis(2));
            store
                .save_push_subscription(&subscription(n), &phone)
                .unwrap();
        }
        let endpoints = store
            .push_subscriptions()
            .unwrap()
            .into_iter()
            .map(|item| item.endpoint)
            .collect::<Vec<_>>();
        assert_eq!(endpoints.len(), 1 + PUSH_PER_TOKEN as usize);
        assert!(!endpoints.contains(&renewed.endpoint));
        assert!(endpoints.contains(&subscription(2).endpoint));

        // 撤銷憑據：它的訂閱一起刪掉，別的憑據不受影響。
        assert!(store.revoke(&phone).unwrap());
        assert_eq!(store.push_subscriptions().unwrap(), [subscription(2)]);
        assert!(store
            .push_subscription(&subscription(10).endpoint)
            .unwrap()
            .is_none());
        assert!(store
            .delete_push_subscription(&subscription(2).endpoint)
            .unwrap());
        assert!(!store
            .delete_push_subscription(&subscription(2).endpoint)
            .unwrap());
        assert!(store.push_subscriptions().unwrap().is_empty());
    }

    #[test]
    fn background_updates_do_not_bring_back_a_deleted_session() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        store.save_session(&session("a", None)).unwrap();
        let mut exited = session("a", Some(FIRST));
        exited.status = "exited".into();
        assert!(store.update_session(&exited).unwrap());
        assert_eq!(store.session("a").unwrap().status, "exited");
        assert_eq!(store.session_bindings("a").unwrap(), [FIRST]);
        // 刪除時進程還在收尾：它最後寫的退出狀態不能把紀錄寫回來。
        store.delete_session("a").unwrap();
        assert!(!store.update_session(&exited).unwrap());
        assert!(store.session("a").is_err());
        assert!(store.session_bindings("a").unwrap().is_empty());
    }

    #[test]
    fn worktree_fields_round_trip_and_old_records_still_load() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        // 加入 worktree 之前存的資料沒有這個欄位。
        let old = r#"{"id":"a","projectId":"p","title":"t","agent":"claude","executable":"claude","args":[],"createdAt":1,"status":"exited","exitCode":0}"#;
        store
            .0
            .lock()
            .unwrap()
            .execute("INSERT INTO sessions VALUES ('a', ?1)", [old])
            .unwrap();
        let loaded = store.session("a").unwrap();
        assert_eq!(loaded.worktree, None);
        // 一般會話存回去也不多出欄位。
        store.save_session(&loaded).unwrap();
        let data = |id: &str| -> String {
            store
                .0
                .lock()
                .unwrap()
                .query_row("SELECT data FROM sessions WHERE id=?1", [id], |r| r.get(0))
                .unwrap()
        };
        assert!(!data("a").contains("worktree"));
        let mut info = session("b", None);
        info.worktree = Some(crate::worktree::Worktree {
            name: "wt-1".into(),
            path: "/srv/app/.tap-code/worktrees/wt-1".into(),
            branch: "tap/wt-1".into(),
            base: "main".into(),
            base_commit: "abc".into(),
            prefix: String::new(),
            removed_at: None,
            ..Default::default()
        });
        store.save_session(&info).unwrap();
        let saved: serde_json::Value = serde_json::from_str(&data("b")).unwrap();
        assert_eq!(
            saved["worktree"],
            serde_json::json!({"name":"wt-1","path":"/srv/app/.tap-code/worktrees/wt-1","branch":"tap/wt-1","base":"main","baseCommit":"abc"})
        );
        assert_eq!(store.session("b").unwrap().worktree, info.worktree);
        // 子目錄專案與刪除時間也存得回來。
        let worktree = info.worktree.as_mut().unwrap();
        worktree.prefix = "web".into();
        worktree.removed_at = Some(9);
        assert!(store.update_session(&info).unwrap());
        let saved: serde_json::Value = serde_json::from_str(&data("b")).unwrap();
        assert_eq!(saved["worktree"]["prefix"], "web");
        assert_eq!(saved["worktree"]["removedAt"], 9);
        assert_eq!(store.session("b").unwrap().worktree, info.worktree);
    }

    #[test]
    fn notify_channels_are_sealed_kept_in_order_and_added_to_old_databases() {
        let directory = tempfile::tempdir().unwrap();
        let key = "ynJ5Ft4atkMkWeo2PAvFhF";
        {
            let store = Store::open(directory.path()).unwrap();
            // 舊版的資料庫沒有這張表：拿掉它，模擬從舊版升上來。
            store
                .0
                .lock()
                .unwrap()
                .execute_batch("DROP TABLE notify_channels")
                .unwrap();
        }
        let store = Store::open(directory.path()).unwrap();
        assert!(store.notify_channels().unwrap().is_empty());
        let secret = format!(r#"{{"url":"https://api.day.app/{key}"}}"#);
        store
            .put_notify_channel("b", r#"{"name":"手机"}"#, &secret)
            .unwrap();
        store
            .put_notify_channel(
                "a",
                r#"{"name":"群"}"#,
                r#"{"url":"https://example.com/hook"}"#,
            )
            .unwrap();
        assert!(store
            .set_notify_channel_last("b", r#"{"ok":true}"#)
            .unwrap());
        assert!(!store.set_notify_channel_last("gone", "{}").unwrap());
        // 改資料、網址時最近一次的結果留著；順序照加入的先後。
        store
            .put_notify_channel("b", r#"{"name":"我的 iPhone"}"#, &secret)
            .unwrap();
        let channels = store.notify_channels().unwrap();
        assert_eq!(
            channels
                .iter()
                .map(|item| item.id.as_str())
                .collect::<Vec<_>>(),
            ["b", "a"]
        );
        assert_eq!(channels[0].data, r#"{"name":"我的 iPhone"}"#);
        assert_eq!(channels[0].secret, secret);
        assert_eq!(channels[0].last.as_deref(), Some(r#"{"ok":true}"#));
        assert_eq!(channels[1].last, None);
        // 資料庫檔裡找不到網址裡的金鑰。
        drop(store);
        let bytes = std::fs::read(directory.path().join("tap-code.sqlite3")).unwrap();
        let wal = std::fs::read(directory.path().join("tap-code.sqlite3-wal")).unwrap_or_default();
        for file in [&bytes, &wal] {
            assert!(!file
                .windows(key.len())
                .any(|window| window == key.as_bytes()));
        }
        let store = Store::open(directory.path()).unwrap();
        assert!(store.remove_notify_channel("b").unwrap());
        assert!(!store.remove_notify_channel("b").unwrap());
        assert_eq!(store.notify_channels().unwrap().len(), 1);
    }

    #[test]
    fn team_events_heartbeat_partial_indexes_migrate_and_are_used() {
        let directory = tempfile::tempdir().unwrap();
        {
            let store = Store::open(directory.path()).unwrap();
            let conn = store.0.lock().unwrap();
            // 模擬舊版資料庫：換成未含 kind 等值欄的舊版部分索引定義。
            conn.execute_batch(
                "DROP INDEX IF EXISTS idx_team_task_progress;
                 DROP INDEX IF EXISTS idx_team_heartbeat_reminder;
                 CREATE INDEX idx_team_task_progress ON team_events(team_id, seq)
                     WHERE kind='task_progress' AND task_id IS NOT NULL;
                 CREATE INDEX idx_team_heartbeat_reminder
                     ON team_events(team_id, task_id, json_extract(payload_json,'$.attemptId'))
                     WHERE kind='system' AND json_valid(payload_json)
                       AND json_extract(payload_json,'$.heartbeatReminder')=1;",
            )
            .unwrap();
        }

        let read_index_meta = |conn: &Connection| -> (i64, Vec<(String, i64, String)>) {
            let schema_ver: i64 = conn
                .query_row("PRAGMA schema_version", [], |r| r.get(0))
                .unwrap();
            let mut stmt = conn
                .prepare(
                    "SELECT name, rootpage, sql FROM sqlite_master
                     WHERE type = 'index'
                       AND name IN ('idx_team_task_progress', 'idx_team_conclusion_key', 'idx_team_heartbeat_reminder')
                     ORDER BY name ASC",
                )
                .unwrap();
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
            (schema_ver, rows)
        };

        // 重開資料庫應自動將舊定義重建為新索引。
        let meta_after_upgrade = {
            let store = Store::open(directory.path()).unwrap();
            let conn = store.0.lock().unwrap();
            let explain = |sql: &str, params_slice: &[&dyn rusqlite::ToSql]| -> String {
                let mut stmt = conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
                stmt.query_map(params_slice, |row| row.get::<_, String>(3))
                    .unwrap()
                    .map(|r| r.unwrap())
                    .collect::<Vec<_>>()
                    .join(" | ")
            };

            let progress_plan = explain(crate::teams::heartbeat::SQL_LATEST_PROGRESS, &[&"team-1"]);
            assert!(
                progress_plan.contains("idx_team_task_progress"),
                "最新进度查询应走部分索引：{progress_plan}"
            );
            let max_progress_plan = explain(
                crate::teams::heartbeat::SQL_MAX_PROGRESS_SEQ,
                &[&"team-1", &"tk-1"],
            );
            assert!(
                max_progress_plan.contains("idx_team_task_progress"),
                "最新进度序号查询应走部分索引：{max_progress_plan}"
            );
            let reminder_plan =
                explain(crate::teams::heartbeat::SQL_REMINDED_ATTEMPTS, &[&"team-1"]);
            assert!(
                reminder_plan.contains("idx_team_heartbeat_reminder"),
                "心跳提醒去重查询应走部分索引：{reminder_plan}"
            );
            let conclusion_plan = explain(
                "SELECT 1 FROM team_events
                 WHERE team_id = ?1 AND session_id = ?2
                   AND kind = 'member_update'
                   AND json_valid(payload_json)
                   AND json_extract(payload_json, '$.replyKey') IS NOT NULL
                   AND json_extract(payload_json, '$.replyKey') = ?3",
                &[&"team-1", &"s1", &"k1"],
            );
            assert!(
                conclusion_plan.contains("idx_team_conclusion_key"),
                "结论去重查询应走部分索引：{conclusion_plan}"
            );

            // 時間線的範圍查詢與審批查詢仍須走新加的時間索引。
            let timeline_links_plan = explain(
                "SELECT seq, kind, session_id, task_id, created_at, payload_json
                 FROM team_events
                 WHERE team_id = ?1
                   AND kind IN ('dispatch', 'task_done', 'task_progress', 'task_blocked', 'member_update', 'user_msg')
                   AND created_at >= ?2 AND created_at <= ?3",
                &[&"team-1", &1000i64, &2000i64],
            );
            assert!(
                timeline_links_plan.contains("idx_team_events_team_kind_at"),
                "时间线事件范围查询应走 idx_team_events_team_kind_at：{timeline_links_plan}"
            );
            let timeline_approvals_plan = explain(
                "SELECT seq, session_id, created_at FROM team_events
                 WHERE team_id = ?1 AND kind = 'approval' AND created_at <= ?2",
                &[&"team-1", &2000i64],
            );
            assert!(
                timeline_approvals_plan.contains("idx_team_events_team_kind_at"),
                "时间线审批查询应走 idx_team_events_team_kind_at：{timeline_approvals_plan}"
            );
            let timeline_earliest_plan = explain(
                "SELECT MIN(created_at) FROM team_events WHERE team_id = ?1",
                &[&"team-1"],
            );
            assert!(
                timeline_earliest_plan.contains("idx_team_events_team_at"),
                "时间线最早事件查询应走 idx_team_events_team_at：{timeline_earliest_plan}"
            );

            read_index_meta(&conn)
        };

        // 再次開啟已升級的資料庫：schema_version 與索引 rootpage／sql 皆不變，確認不會重複重建。
        {
            let store_reopened = Store::open(directory.path()).unwrap();
            let conn_reopened = store_reopened.0.lock().unwrap();
            assert_eq!(read_index_meta(&conn_reopened), meta_after_upgrade);
            // 模擬完全尚未建立部分索引的更早期資料庫：刪除後重開仍會補建相同定義。
            conn_reopened
                .execute_batch(
                    "DROP INDEX idx_team_task_progress;
                     DROP INDEX idx_team_heartbeat_reminder;",
                )
                .unwrap();
        }
        let store_rebuilt = Store::open(directory.path()).unwrap();
        let conn_rebuilt = store_rebuilt.0.lock().unwrap();
        let (_, expected_rows) = &meta_after_upgrade;
        let (_, rebuilt_rows) = read_index_meta(&conn_rebuilt);
        for (a, b) in rebuilt_rows.iter().zip(expected_rows.iter()) {
            assert_eq!((&a.0, &a.2), (&b.0, &b.2));
        }
    }

    #[test]
    fn old_database_with_malformed_json_team_events_upgrades_cleanly() {
        let directory = tempfile::tempdir().unwrap();
        {
            let store = Store::open(directory.path()).unwrap();
            let conn = store.0.lock().unwrap();
            // 模擬舊版尚未建這兩個索引（或舊索引已移除）且表內混入非 JSON 負載的 system 與 member_update 事件。
            conn.execute_batch(
                "DROP INDEX IF EXISTS idx_team_conclusion_key;
                 DROP INDEX IF EXISTS idx_team_heartbeat_reminder;
                 INSERT INTO teams (id, name, project_id, auto_worktree, idle_sleep_minutes, notify_leader, watchdog_profile, status, created_at, updated_at)
                 VALUES ('t-bad', '旧团队', 'p1', 0, 0, 1, 'standard', 'active', 1000, 1000);
                 INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                 VALUES ('t-bad', 'system', 's1', 'tk1', '{not valid json', 1001);
                 INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
                 VALUES ('t-bad', 'member_update', 's1', 'tk1', 'plain text not json', 1002);",
            )
            .unwrap();
        }
        // 重開資料庫建立含 json_valid 保護的部分索引，不應因 malformed JSON 失敗；之後也能繼續寫入。
        let store = Store::open(directory.path()).unwrap();
        let conn = store.0.lock().unwrap();
        let count: usize = conn
            .query_row(
                "SELECT COUNT(*) FROM team_events WHERE team_id = 't-bad'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 2);
        conn.execute(
            "INSERT INTO team_events (team_id, kind, session_id, task_id, payload_json, created_at)
             VALUES ('t-bad', 'system', 's1', 'tk1', '{\"heartbeatReminder\":true,\"attemptId\":\"a1\"}', 1003)",
            [],
        )
        .unwrap();
        let found: String = conn
            .query_row(
                "SELECT json_extract(payload_json, '$.attemptId')
                 FROM team_events
                 WHERE team_id = 't-bad' AND kind = 'system'
                   AND json_valid(payload_json)
                   AND json_extract(payload_json, '$.heartbeatReminder') = 1",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(found, "a1");
    }

    #[test]
    fn opening_store_strips_windows_verbatim_prefix_from_existing_projects() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let store = Store::open(&data).unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO projects VALUES (?1, ?2, ?3)",
                params!["p-win", "桌面", r"\\?\C:\Users\demo\Desktop"],
            )
            .unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO projects VALUES (?1, ?2, ?3)",
                params!["p-unc", "共享", r"\\?\UNC\Server\Share\repo"],
            )
            .unwrap();
        drop(store);

        let reopened = Store::open(&data).unwrap();
        let projects = reopened.projects().unwrap();
        let by_id = |id: &str| {
            projects
                .iter()
                .find(|p| p.id == id)
                .map(|p| p.path.as_str())
                .unwrap()
        };
        assert_eq!(by_id("p-win"), r"C:\Users\demo\Desktop");
        assert_eq!(by_id("p-unc"), r"\\Server\Share\repo");
    }

    #[test]
    fn pairing_tokens_omit_viewable_secret_auto_clean_on_device_revoke_and_tokens_rotate() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(&root.path().join("data")).unwrap();

        let expires = now() + 7 * 86_400_000;
        let pairing = store
            .create_pairing_token("我的 iPhone", Some(expires))
            .unwrap();
        let pairing_id = pairing["id"].as_str().unwrap();
        assert!(pairing.get("token").is_none());
        assert_eq!(store.token_secret(pairing_id).unwrap(), None);
        assert!(store.rotate_token(pairing_id).unwrap().is_none());

        let reusable = store.create_token("桌面访问凭据").unwrap();
        let reusable_id = reusable["id"].as_str().unwrap();
        let old_secret = reusable["token"].as_str().unwrap().to_string();
        assert_eq!(old_secret.len(), 64);

        let paired_device = store
            .create_device(pairing_id, "我的 iPhone", Some("TapCode-iOS"))
            .unwrap();
        let paired_device_id = paired_device["id"].as_str().unwrap();
        let reusable_device = store
            .create_device(reusable_id, "MacBook", Some("TapCode-macOS"))
            .unwrap();
        let reusable_device_id = reusable_device["id"].as_str().unwrap();
        let reusable_device_secret = reusable_device["secret"].as_str().unwrap();

        let listed = store.tokens().unwrap();
        let items = listed.as_array().unwrap();
        let p_row = items.iter().find(|item| item["id"] == pairing_id).unwrap();
        assert_eq!(p_row["kind"], "pairing");
        assert_eq!(p_row["pairing"], true);
        assert_eq!(p_row["viewable"], false);
        assert_eq!(p_row["expiresAt"], expires as i64);

        let t_row = items.iter().find(|item| item["id"] == reusable_id).unwrap();
        assert_eq!(t_row["kind"], "token");
        assert_eq!(t_row["pairing"], false);
        assert_eq!(t_row["viewable"], true);

        let rotated = store.rotate_token(reusable_id).unwrap().unwrap();
        let new_secret = rotated["token"].as_str().unwrap();
        assert_eq!(new_secret.len(), 64);
        assert_ne!(new_secret, old_secret);
        assert!(store.authenticate(&old_secret).is_none());
        assert!(store.authenticate(new_secret).is_some());
        assert_eq!(
            store.token_secret(reusable_id).unwrap().as_deref(),
            Some(new_secret)
        );
        assert!(store.authenticate(reusable_device_secret).is_some());
        assert!(store.rotate_token("non-existent").unwrap().is_none());

        assert!(store.revoke_device(paired_device_id).unwrap());
        let after_paired_revoke = store.tokens().unwrap();
        assert!(!after_paired_revoke
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["id"] == pairing_id));

        assert!(store.revoke_device(reusable_device_id).unwrap());
        let after_reusable_revoke = store.tokens().unwrap();
        assert!(after_reusable_revoke
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["id"] == reusable_id));
    }

    #[test]
    fn session_info_hibernated_defaults_false_for_legacy_rows_and_persists_when_true() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(&root.path().join("data")).unwrap();
        store
            .0
            .lock()
            .unwrap()
            .execute(
                "INSERT INTO sessions VALUES ('legacy-s', ?1)",
                [r#"{"id":"legacy-s","projectId":"p","title":"旧会话","agent":"claude","executable":"claude","args":[],"createdAt":1,"status":"exited","exitCode":0}"#],
            )
            .unwrap();
        let mut legacy = store.session("legacy-s").unwrap();
        assert!(!legacy.hibernated);
        assert!(serde_json::to_value(&legacy)
            .unwrap()
            .get("hibernated")
            .is_none());

        legacy.hibernated = true;
        store.save_session(&legacy).unwrap();
        let reloaded = store.session("legacy-s").unwrap();
        assert!(reloaded.hibernated);
        assert_eq!(serde_json::to_value(&reloaded).unwrap()["hibernated"], true);
    }

    #[test]
    fn credential_cache_serves_without_sqlite_lock_and_tracks_expiry_and_revocations() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(&root.path().join("data")).unwrap();

        {
            let conn = store.0.lock().unwrap();
            let sync_mode: i64 = conn
                .query_row("PRAGMA synchronous", [], |r| r.get(0))
                .unwrap();
            let temp_store: i64 = conn
                .query_row("PRAGMA temp_store", [], |r| r.get(0))
                .unwrap();
            assert_eq!(sync_mode, 1, "WAL 下 synchronous 应设为 NORMAL (1)");
            assert_eq!(temp_store, 2, "temp_store 应设为 MEMORY (2)");
        }

        // 冷快取查詢未知憑據並寫入快取。
        assert!(!store.credential_exists("missing"));

        // bootstrap_token 應使快取失效並可查到新憑據。
        let boot_secret = store.bootstrap_token().unwrap().unwrap();
        let boot_cred = store.authenticate(&boot_secret).unwrap();
        assert!(store.credential_exists(&boot_cred.id));

        // 持有 SQLite Mutex 時，已預熱的快取路徑仍可零鎖定完成查詢（不碰 store.0）。
        {
            let _held_db = store.0.lock().unwrap();
            assert!(store.credential_exists(&boot_cred.id));
            assert!(!store.credential_exists("missing"));
        }

        // 建立可重用憑據與配對底座憑據，各自綁定裝置。
        let reusable = store.create_token("桌面").unwrap();
        let reusable_id = reusable["id"].as_str().unwrap().to_string();
        let dev_a = store
            .create_device(&reusable_id, "Mac", Some("UA-1"))
            .unwrap();
        let dev_a_id = dev_a["id"].as_str().unwrap().to_string();
        let dev_b = store
            .create_device(&reusable_id, "iPad", Some("UA-2"))
            .unwrap();
        let dev_b_id = dev_b["id"].as_str().unwrap().to_string();

        let pairing = store
            .create_pairing_token("扫码手机", Some(now() + 60_000))
            .unwrap();
        let pairing_id = pairing["id"].as_str().unwrap().to_string();
        let paired_dev = store.create_device(&pairing_id, "iPhone", None).unwrap();
        let paired_dev_id = paired_dev["id"].as_str().unwrap().to_string();

        assert!(store.credential_exists(&reusable_id));
        assert!(store.credential_exists(&dev_a_id));
        assert!(store.credential_exists(&dev_b_id));
        assert!(store.credential_exists(&pairing_id));
        assert!(store.credential_exists(&paired_dev_id));

        // 單獨撤銷一台裝置：不影響同 token 的另一台裝置；撤銷唯一配對裝置時孤兒底座一併失效。
        assert!(store.revoke_device(&dev_a_id).unwrap());
        assert!(!store.credential_exists(&dev_a_id));
        assert!(store.credential_exists(&dev_b_id));
        assert!(store.credential_exists(&reusable_id));

        assert!(store.revoke_device(&paired_dev_id).unwrap());
        assert!(!store.credential_exists(&paired_dev_id));
        assert!(!store.credential_exists(&pairing_id));

        // 到期邊界：快取在記憶體中即時比較當前時刻，過期後無需資料庫寫入即自動失效，延期後恢復。
        let short_exp = now() + 200;
        let expiring = store
            .create_token_with("短期凭据", Some(short_exp))
            .unwrap();
        let exp_id = expiring["id"].as_str().unwrap().to_string();
        let exp_dev = store.create_device(&exp_id, "临时浏览器", None).unwrap();
        let exp_dev_id = exp_dev["id"].as_str().unwrap().to_string();
        // 先強制預熱快取，確保後續持有 SQLite 鎖時走記憶體快取路徑。
        let _ = store.credential_exists(&exp_id);
        if now() + 10 < short_exp {
            assert!(store.credential_exists(&exp_id));
            assert!(store.credential_exists(&exp_dev_id));
        }
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while now() <= short_exp {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        {
            let _held_db = store.0.lock().unwrap();
            assert!(!store.credential_exists(&exp_id));
            assert!(!store.credential_exists(&exp_dev_id));
        }
        assert!(store
            .set_token_expiry(&exp_id, Some(now() + 60_000))
            .unwrap());
        assert!(store.credential_exists(&exp_id));
        assert!(store.credential_exists(&exp_dev_id));

        // 外部獨立程序（如 CLI `token revoke`）改寫同一資料庫檔後，TTL 到期重驗 `data_version` 會立即同步失效。
        let ext_tok = store.create_token("外部测试凭据").unwrap();
        let ext_id = ext_tok["id"].as_str().unwrap().to_string();
        assert!(store.credential_exists(&ext_id));
        let external = Store::open(&root.path().join("data")).unwrap();
        assert!(external.revoke(&ext_id).unwrap());
        drop(external);
        assert!(!store.credential_exists_with_ttl(&ext_id, std::time::Duration::ZERO));

        // 撤銷上層 token 時，其關聯裝置憑據立即一併失效。
        assert!(store.revoke(&reusable_id).unwrap());
        assert!(!store.credential_exists(&reusable_id));
        assert!(!store.credential_exists(&dev_b_id));

        // 多執行緒並行讀寫與撤銷：快取世代保護不會回填舊快照。
        std::thread::scope(|scope| {
            for idx in 0..4 {
                let s = &store;
                let keep_id = exp_id.clone();
                scope.spawn(move || {
                    for round in 0..25 {
                        assert!(s.credential_exists(&keep_id));
                        let temp = s.create_token(&format!("t-{idx}-{round}")).unwrap();
                        let tid = temp["id"].as_str().unwrap();
                        assert!(s.credential_exists(tid));
                        assert!(s.revoke(tid).unwrap());
                        assert!(!s.credential_exists(tid));
                    }
                });
            }
        });
    }

    #[test]
    fn sessions_catalog_revision_increments_on_every_catalog_table_mutation() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(&root.path().join("data")).unwrap();
        let mut rev = store.sessions_catalog_revision();
        let bump_checked = |prev: &mut u64, step: &str, f: &dyn Fn(&Store)| {
            f(&store);
            let next = store.sessions_catalog_revision();
            assert!(next > *prev, "{step} 应递增 sessions_catalog_revision");
            *prev = next;
        };

        let mut info: SessionInfo = serde_json::from_str(
            r#"{"id":"s-cat","projectId":"p","title":"会话","agent":"claude","executable":"claude","args":[],"createdAt":1,"status":"running","exitCode":null}"#,
        )
        .unwrap();
        bump_checked(&mut rev, "save_session", &|s| {
            s.save_session(&info).unwrap()
        });

        info.title = "新标题".into();
        bump_checked(&mut rev, "update_session", &|s| {
            assert!(s.update_session(&info).unwrap());
        });

        let mut ghost = info.clone();
        ghost.id = "missing".into();
        assert!(!store.update_session(&ghost).unwrap());
        assert_eq!(store.sessions_catalog_revision(), rev);

        bump_checked(&mut rev, "set_session_name", &|s| {
            s.set_session_name("s-cat", Some("自定义名")).unwrap();
        });
        bump_checked(&mut rev, "set_session_topic", &|s| {
            s.set_session_topic("s-cat", Some("主题")).unwrap();
        });
        bump_checked(&mut rev, "set_session_pin", &|s| {
            s.set_session_pin("s-cat", Some(100)).unwrap();
        });
        bump_checked(&mut rev, "set_session_hidden", &|s| {
            s.set_session_hidden("s-cat", Some(200)).unwrap();
        });
        bump_checked(&mut rev, "set_session_review", &|s| {
            let review: Review =
                serde_json::from_str(r#"{"goal":{"text":"验证修订号","conditions":[],"at":300}}"#)
                    .unwrap();
            s.set_session_review("s-cat", &review).unwrap();
        });
        bump_checked(&mut rev, "delete_session", &|s| {
            s.delete_session("s-cat").unwrap();
        });
    }
}

/// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）。
#[cfg(test)]
#[cfg(windows)]
mod windows_smoke {
    use super::Store;
    use crate::system::access::only_current_user;

    #[test]
    fn windows_smoke_the_data_folder_database_and_credential_key_are_private() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let store = Store::open(&data).unwrap();
        store
            .add_project("应用", root.path().to_str().unwrap())
            .unwrap();
        for name in [
            "",
            "tap-code.sqlite3",
            "credential.key",
            "tap-code.sqlite3-wal",
        ] {
            let path = data.join(name);
            if name.ends_with("-wal") && !path.exists() {
                continue;
            }
            assert!(
                only_current_user(&path).unwrap(),
                "{} 不是只给目前使用者",
                path.display()
            );
        }
        drop(store);
        // 再開一次（資料夾與資料庫已經只給自己）：不出錯、讀得回鑰匙。
        let store = Store::open(&data).unwrap();
        let projects = store.projects().unwrap();
        assert_eq!(projects.len(), 1);
        assert!(
            !projects[0].path.starts_with(r"\\?\"),
            "项目路径不应保留 verbatim 前缀：{}",
            projects[0].path
        );
    }
}
