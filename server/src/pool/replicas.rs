//! B 端副本。背景工作只讀來源狀態、檢查來源有沒有新改動與 fetch，不動工作樹；本機工作樹的唯一建立方式是
//! 隔離的 clone，之後只在使用者按「更新到最新」時快進（`update`）、在已取得的副本開新會話前乾淨且單純落後時快進
//! （`presync`）、按推送時提交並推送（`push`）。
#[cfg(unix)]
use super::tree_io;
use super::{
    execute::{plausible_branch_name, ArchiveConfirm, BranchChoice, UnpushedBranch},
    frame,
    jobs::{Progress, Transfer},
    peers::Available,
    proxy, shadow, shares, PoolError,
};
use crate::{
    storage::{now, Store},
    AppState,
};
use axum::http::StatusCode;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, Weak},
    time::Duration,
};
use tokio::{
    process::Command,
    sync::{Mutex as AsyncMutex, OwnedMutexGuard},
};

fn interval() -> Duration {
    let seconds = std::env::var("TAP_CODE_POOL_FETCH_INTERVAL_SECS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(60)
        .clamp(1, 3600);
    Duration::from_secs(seconds)
}
/// 等副本的鎖最多這麼久。
const LOCK_WAIT: Duration = Duration::from_secs(120);
/// 取得副本時 git 這麼久沒有任何進展就中止；有進展時不限總時間（傳輸本身另有 `frame::TOTAL_TIMEOUT`）。
const CLONE_STALL: Duration = Duration::from_secs(120);
const FETCH_TIMEOUT: Duration = Duration::from_secs(60);

/// 路徑 3（只帶副本 `projectId` 開會話）等副本鎖的上限：短於擁有端 `LAUNCH_TIMEOUT`（30 秒），預設 20 秒。
fn project_launch_lock_timeout() -> Duration {
    let ms = std::env::var("TAP_CODE_POOL_PROJECT_LOCK_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(20_000)
        .clamp(50, 25_000);
    Duration::from_millis(ms)
}

fn probe_timeout() -> Duration {
    let ms = std::env::var("TAP_CODE_POOL_PROBE_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(30_000)
        .clamp(50, 120_000);
    Duration::from_millis(ms)
}

async fn probe_source(
    state: &Arc<AppState>,
    server_id: &str,
    folder_id: &str,
) -> Result<proxy::Probe, PoolError> {
    tokio::time::timeout(probe_timeout(), proxy::probe(state, server_id, folder_id))
        .await
        .map_err(|_| {
            PoolError::new(
                StatusCode::BAD_GATEWAY,
                "server_unreachable",
                "共享文件夹状态检查超时",
            )
        })?
}
const COLUMNS: &str = "id,server_id,folder_id,name,path,state,epoch,created_at,cloned_at,checked_at,
    source_name,source_backend,source_device,source_epoch,remote_head,branch,head,has_update,error,needs_confirmation,source_changed,source_branch,source_versioned,source_paused,source_state";

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Replica {
    pub id: String,
    pub server_id: String,
    pub folder_id: String,
    pub name: String,
    pub path: String,
    pub state: String,
    pub epoch: u64,
    pub created_at: u64,
    pub cloned_at: Option<u64>,
    pub checked_at: Option<u64>,
    pub server_name: String,
    #[serde(skip)]
    pub(crate) source_backend: Option<String>,
    #[serde(skip)]
    source_device: Option<String>,
    pub source_epoch: Option<u64>,
    pub remote_head: Option<String>,
    pub branch: Option<String>,
    pub head: Option<String>,
    pub has_update: bool,
    pub error: Option<String>,
    pub needs_confirmation: bool,
    /// 背景檢查問到來源有尚未快照的改動；為 true 時 `has_update` 也是 true，fetch 成功後清掉。
    pub source_changed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_versioned: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_paused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_state: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Add {
    pub server_id: String,
    pub folder_id: String,
}

#[derive(Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct CloneRequest {
    #[serde(default)]
    pub archive_confirm: Option<ArchiveConfirm>,
    /// 在背景取得：還沒做完就先回 202，之後查 `GET /pool/replicas/{id}/clone`。
    #[serde(default)]
    pub background: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ArchivedCommit {
    pub oid: String,
    pub subject: String,
    pub at: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ArchiveReport {
    pub archive_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub archived_commits: Vec<ArchivedCommit>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archived_total: Option<u64>,
}

impl ArchiveReport {
    pub(crate) fn merge_into(&self, out: &mut serde_json::Value) {
        out["archivePath"] = serde_json::json!(self.archive_path);
        if let Some(ref br) = self.archived_branch {
            out["archivedBranch"] = serde_json::json!(br);
        }
        if !self.archived_commits.is_empty() {
            out["archivedCommits"] = serde_json::json!(self.archived_commits);
        }
        if let Some(total) = self.archived_total {
            out["archivedTotal"] = serde_json::json!(total);
        }
    }
}

pub(super) struct ObtainOutcome {
    pub replica: Replica,
    pub archived: Option<ArchiveReport>,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct EnsureReplica {
    pub owner_backend_id: String,
    pub folder_id: String,
    pub name: Option<String>,
    #[serde(default)]
    pub branch_choice: Option<BranchChoice>,
    #[serde(default)]
    pub archive_confirm: Option<ArchiveConfirm>,
    /// 還沒做完就先回 202；發問的內核帶同樣的內容再問一次，直到做完。
    #[serde(default)]
    pub background: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct EnsureBranches {
    pub replica: Option<String>,
    pub source: String,
    pub switched: bool,
    pub paused: bool,
    pub from_source: bool,
}

pub(super) struct EnsureOutcome {
    pub replica: Replica,
    pub project_id: String,
    pub presync: Option<Presync>,
    pub branches: EnsureBranches,
    pub switched: Option<SwitchOutcome>,
    pub archived: Option<ArchiveReport>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Marker {
    id: String,
    server: String,
    folder: String,
    epoch: u64,
}

fn read(row: &rusqlite::Row<'_>) -> rusqlite::Result<Replica> {
    Ok(Replica {
        id: row.get(0)?,
        server_id: row.get(1)?,
        folder_id: row.get(2)?,
        name: row.get(3)?,
        path: row.get(4)?,
        state: row.get(5)?,
        epoch: row.get(6)?,
        created_at: row.get(7)?,
        cloned_at: row.get(8)?,
        checked_at: row.get(9)?,
        server_name: row.get(10)?,
        source_backend: row.get(11)?,
        source_device: row.get(12)?,
        source_epoch: row.get(13)?,
        remote_head: row.get(14)?,
        branch: row.get(15)?,
        head: row.get(16)?,
        has_update: row.get(17)?,
        error: row.get(18)?,
        needs_confirmation: row.get(19)?,
        source_changed: row.get(20)?,
        source_branch: row.get(21)?,
        source_versioned: row.get(22)?,
        source_paused: row.get(23)?,
        source_state: row.get(24)?,
    })
}

pub(super) fn gone() -> PoolError {
    PoolError::new(
        StatusCode::NOT_FOUND,
        "replica_not_found",
        "找不到共享文件夹的本地副本",
    )
}

pub(super) fn by_target(
    store: &Store,
    server: &str,
    folder: &str,
) -> Result<Option<Replica>, PoolError> {
    store.0.lock().unwrap().query_row(&format!("SELECT {COLUMNS} FROM pool_replicas WHERE server_id=?1 AND folder_id=?2 ORDER BY created_at,id LIMIT 1"),params![server,folder],read)
        .optional().map_err(PoolError::internal)
}

pub(super) fn get(store: &Store, id: &str) -> Result<Replica, PoolError> {
    if !frame::valid_id(id) {
        return Err(gone());
    }
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            &format!("SELECT {COLUMNS} FROM pool_replicas WHERE id=?1"),
            [id],
            read,
        )
        .optional()
        .map_err(PoolError::internal)?
        .ok_or_else(gone)
}

pub(super) fn list(store: &Store) -> Result<Vec<Replica>, PoolError> {
    let conn = store.0.lock().unwrap();
    let mut q = conn
        .prepare(&format!(
            "SELECT {COLUMNS} FROM pool_replicas ORDER BY source_name,name,id"
        ))
        .map_err(PoolError::internal)?;
    let rows = q.query_map([], read).map_err(PoolError::internal)?;
    rows.collect::<rusqlite::Result<Vec<_>>>()
        .map_err(PoolError::internal)
}

// 同一副本序列化 fetch、clone、刪記錄及會話的首次取得；不同副本與測試資料庫不互相卡住。
type Locks = Mutex<HashMap<(PathBuf, String), Weak<AsyncMutex<()>>>>;
static LOCKS: OnceLock<Locks> = OnceLock::new();

fn replica_gate(store: &Store, id: &str) -> Result<Arc<AsyncMutex<()>>, PoolError> {
    let key = (shares::data_dir(store)?, id.into());
    let mut locks = LOCKS.get_or_init(Default::default).lock().unwrap();
    locks.retain(|_, gate| gate.strong_count() > 0);
    if let Some(gate) = locks.get(&key).and_then(Weak::upgrade) {
        Ok(gate)
    } else {
        let gate = Arc::new(AsyncMutex::new(()));
        locks.insert(key, Arc::downgrade(&gate));
        Ok(gate)
    }
}

async fn lock_with(
    store: &Store,
    id: &str,
    limit: Duration,
    timeout_error: fn() -> PoolError,
) -> Result<OwnedMutexGuard<()>, PoolError> {
    let gate = replica_gate(store, id)?;
    tokio::time::timeout(limit, gate.lock_owned())
        .await
        .map_err(|_| timeout_error())
}

fn try_lock_or_gate(
    store: &Store,
    id: &str,
) -> Result<Result<OwnedMutexGuard<()>, Arc<AsyncMutex<()>>>, PoolError> {
    let gate = replica_gate(store, id)?;
    Ok(match Arc::clone(&gate).try_lock_owned() {
        Ok(guard) => Ok(guard),
        Err(_) => Err(gate),
    })
}

pub(super) async fn lock(store: &Store, id: &str) -> Result<OwnedMutexGuard<()>, PoolError> {
    lock_with(store, id, LOCK_WAIT, PoolError::busy).await
}

fn project_launch_busy() -> PoolError {
    PoolError::new(
        StatusCode::SERVICE_UNAVAILABLE,
        "busy",
        "副本正在同步，请稍后重试",
    )
}

pub(super) fn sources(store: &Store) -> Result<HashMap<String, crate::servers::Server>, PoolError> {
    Ok(store
        .servers()
        .map_err(PoolError::internal)?
        .into_iter()
        .filter_map(|raw| serde_json::from_str::<crate::servers::Server>(&raw).ok())
        .map(|server| (server.id.clone(), server))
        .collect())
}

fn stored_reverse_owner_device(store: &Store, owner_backend_id: &str) -> Option<String> {
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT device_id FROM pool_owners WHERE owner_backend_id = ?1",
            [owner_backend_id],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .ok()
        .flatten()
        .filter(|s| !s.is_empty())
}

/// 統一計算副本對應的來源裝置憑據識別：
/// - 副本有對應的伺服器項目（`servers` 中存在 `server_id`）時，只採用該項目的 `device`，反向通道不得覆寫；
/// - 沒有對應伺服器項目（純反向通道來源）時，採用反向連線目前的憑據 id。
fn expected_source_device(
    state: &AppState,
    servers: &HashMap<String, crate::servers::Server>,
    server_id: &str,
    reverse_device: Option<&str>,
) -> Option<String> {
    if let Some(srv) = servers.get(server_id) {
        return srv.device.clone();
    }
    reverse_device
        .map(str::to_owned)
        .or_else(|| super::reverse::resolve_owner(state, server_id).map(|s| s.device_id()))
        .or_else(|| stored_reverse_owner_device(&state.store, server_id))
}

/// 依觀察到的來源裝置更新尚未取得副本的 `source_device`，或對已取得且裝置已變更的副本標記 `needs_confirmation`。
fn sync_source_device(
    state: &AppState,
    servers: &HashMap<String, crate::servers::Server>,
    row: &mut Replica,
    reverse_device: Option<&str>,
) -> bool {
    let current = expected_source_device(state, servers, &row.server_id, reverse_device);
    if row.cloned_at.is_none() {
        row.source_device = current;
        false
    } else if current != row.source_device {
        row.needs_confirmation = true;
        true
    } else {
        false
    }
}

/// 首次／重新取得副本完成或使用者按確認後，以統一規則記錄目前的來源裝置並清除待確認標記。
fn record_confirmed_source_device(state: &AppState, row: &mut Replica) -> Result<(), PoolError> {
    let servers = sources(&state.store)?;
    row.needs_confirmation = false;
    row.source_device = expected_source_device(state, &servers, &row.server_id, None);
    Ok(())
}

fn canonical_plain(path: &Path) -> Result<PathBuf, PoolError> {
    let canonical = path.canonicalize().map_err(PoolError::internal)?;
    #[cfg(windows)]
    {
        Ok(PathBuf::from(
            crate::winpath::strip_verbatim(&canonical.to_string_lossy()).into_owned(),
        ))
    }
    #[cfg(not(windows))]
    {
        Ok(canonical)
    }
}

fn save_marker(path: &Path, marker: &Marker) -> Result<(), PoolError> {
    let bytes = serde_json::to_vec_pretty(marker)
        .map_err(|e| PoolError::internal(format!("序列化副本标记失败：{e}")))?;
    shadow::write_file_atomic(path, &bytes, 0o600)
}

/// 有效的來源分支：A 沒有提供時（舊版 A、`format = 0`）為空，集中於此處當作 `main`。
pub(super) fn effective_source_branch(row: &Replica) -> &str {
    row.source_branch.as_deref().unwrap_or("main")
}

fn sync_state_str(state: frame::SyncState) -> Option<&'static str> {
    match state {
        frame::SyncState::Active => Some("active"),
        frame::SyncState::PausedDetached => Some("paused_detached"),
        frame::SyncState::PausedRebase => Some("paused_rebase"),
        frame::SyncState::PausedNoGit => Some("paused_no_git"),
        frame::SyncState::PausedOther => Some("paused_other"),
        frame::SyncState::Unknown => None,
    }
}

fn source_paused_error(row: &Replica) -> PoolError {
    let message = match row.source_state.as_deref() {
        Some("paused_detached" | "paused_rebase") | None => {
            format!("「{}」当前不在任何分支上，已暂停同步", row.server_name)
        }
        Some("paused_no_git") => {
            format!("「{}」未找到原 Git 仓库，已暂停同步", row.server_name)
        }
        Some(_) => format!("「{}」已暂停同步", row.server_name),
    };
    PoolError::conflict("paused", message)
}

fn apply_probe_source(row: &mut Replica, probe: &proxy::Probe) {
    let proxy::Probe::Known { source, .. } = probe else {
        return;
    };
    match source.sync_state {
        frame::SyncState::Active => {
            row.source_branch = source.branch.clone();
            row.source_versioned = source.versioned;
            row.source_paused = Some(false);
            row.source_state = sync_state_str(source.sync_state).map(str::to_owned);
        }
        frame::SyncState::PausedDetached
        | frame::SyncState::PausedRebase
        | frame::SyncState::PausedNoGit
        | frame::SyncState::PausedOther => {
            // A 暫停時 branch 為空：保留上次已知的 source_branch，只把 source_paused 設為 true 並記錄暫停原因。
            if let Some(versioned) = source.versioned {
                row.source_versioned = Some(versioned);
            }
            row.source_paused = Some(true);
            row.source_state = sync_state_str(source.sync_state).map(str::to_owned);
        }
        frame::SyncState::Unknown => {}
    }
}

/// 清單與反向通道的 `Available` 只反映 A 上一次快照，可能比 `/check` 舊：
/// 只在 `source_branch` 仍為空、副本尚未取得（且未記為暫停）或已重建時直接採用；
/// 與已存的分支或 `versioned` 不同時不直接覆寫，並在呼叫端不會緊接著查 `/check` 時（`confirm_mismatch`）才執行一次 `/check` 確認，
/// 避免畫面在兩個分支之間來回跳動，也避免同一輪重複掃描來源目錄。
async fn sync_available_source(
    state: &Arc<AppState>,
    row: &mut Replica,
    share: &Available,
    confirm_mismatch: bool,
) {
    let uncloned_or_rebuilt =
        (row.cloned_at.is_none() && row.source_paused != Some(true)) || row.state == "rebuilt";
    if row.source_branch.is_none() || uncloned_or_rebuilt {
        if share.source.branch.is_some() {
            row.source_branch = share.source.branch.clone();
        }
        if share.source.versioned.is_some() {
            row.source_versioned = share.source.versioned;
        }
        if row.state == "rebuilt" && share.source.branch.is_some() {
            row.source_paused = None;
            row.source_state = None;
        }
        return;
    }
    let branch_mismatch = share.source.branch.is_some() && share.source.branch != row.source_branch;
    let versioned_mismatch =
        share.source.versioned.is_some() && share.source.versioned != row.source_versioned;
    if confirm_mismatch && share.state == "active" && (branch_mismatch || versioned_mismatch) {
        if let Ok(probe) = probe_source(state, &row.server_id, &row.folder_id).await {
            apply_probe_source(row, &probe);
        }
    }
}

pub(super) async fn add(state: &Arc<AppState>, input: Add) -> Result<Replica, PoolError> {
    if !frame::valid_id(&input.server_id) || !frame::valid_id(&input.folder_id) {
        return Err(PoolError::not_shared());
    }
    if let Some(row) = by_target(&state.store, &input.server_id, &input.folder_id)? {
        return Ok(row);
    }
    let inventory = proxy::available(state, &input.server_id).await?;
    let remote = inventory
        .iter()
        .find(|share| share.id == input.folder_id)
        .ok_or_else(PoolError::not_shared)?;
    let mut all_servers = sources(&state.store)?;
    let source_device = expected_source_device(state, &all_servers, &input.server_id, None);
    let server = all_servers
        .remove(&input.server_id)
        .ok_or_else(PoolError::not_shared)?;
    // 同一台來源可能另有登記（經反向通道取得，或換了位址重新添加）：那一份還連得上就沿用，不再取得第二份。
    if let Some(owner) = server.backend_id.as_deref() {
        if let Some(row) = by_owner_and_folder(&state.store, owner, &input.folder_id)? {
            if all_servers.contains_key(&row.server_id)
                || super::reverse::owner_session(state, owner).is_some()
            {
                return Ok(row);
            }
        }
    }
    let id = uuid::Uuid::new_v4().to_string();
    let path = canonical_plain(&shares::data_dir(&state.store)?)?
        .join("pool")
        .join("replicas")
        .join(&id);
    let at = now();
    let initial = remote_state(&remote.state, false);
    {
        // 並行添加同一對應只產生一筆，路徑不接受頁面輸入。
        let conn = state.store.0.lock().unwrap();
        conn.execute("INSERT INTO pool_replicas (id,server_id,folder_id,name,path,state,epoch,created_at,checked_at,source_name,source_backend,source_device,source_epoch,remote_head,source_branch,source_versioned)
            SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?8,?9,?10,?11,?7,?12,?13,?14 WHERE NOT EXISTS (SELECT 1 FROM pool_replicas WHERE server_id=?2 AND folder_id=?3)",
            params![id,input.server_id,input.folder_id,remote.name,path.to_string_lossy(),initial,remote.epoch,at,server.name,server.backend_id,source_device,remote.head,remote.source.branch,remote.source.versioned]).map_err(PoolError::internal)?;
    }
    let row = by_target(&state.store, &input.server_id, &input.folder_id)?.ok_or_else(gone)?;
    if row.id == id {
        state.pool_flows.replica(&id, None, &row.state);
    }
    Ok(row)
}

pub(super) async fn remove(state: &AppState, id: &str) -> Result<(), PoolError> {
    if !frame::valid_id(id) {
        return Err(gone());
    }
    let _guard = lock(&state.store, id).await?;
    let mut conn = state.store.0.lock().unwrap();
    let tx = conn.transaction().map_err(PoolError::internal)?;
    if tx
        .execute("DELETE FROM pool_replicas WHERE id=?1", [id])
        .map_err(PoolError::internal)?
        == 0
    {
        return Err(gone());
    }
    for table in ["pool_pushes", "pool_queued_pushes"] {
        tx.execute(&format!("DELETE FROM {table} WHERE replica_id=?1"), [id])
            .map_err(PoolError::internal)?;
    }
    tx.commit().map_err(PoolError::internal)?;
    drop(conn);
    if let Ok(raw_data) = shares::data_dir(&state.store) {
        if let Ok(data) = canonical_plain(&raw_data) {
            let parent = data.join("pool").join("replicas");
            let _ = fs::remove_file(archive_intent_path(&parent, id));
            let _ = fs::remove_file(archive_receipt_path(&parent, id));
            let _ = fs::remove_file(rename_intent_path(&parent, id));
            clear_proposed_archive_path(&parent, id);
        }
    }
    state.pool_flows.replica(id, None, "removed");
    Ok(())
}

fn remote_state(state: &str, cloned: bool) -> &'static str {
    match state {
        "active" if cloned => "ready",
        "active" => "not_cloned",
        "paused" => "paused",
        "blocked" => "blocked",
        "missing" => "missing",
        _ => "revoked",
    }
}
fn status_error(row: &Replica) -> PoolError {
    let name = &row.server_name;
    match row.state.as_str() {
        "paused" => PoolError::paused(name),
        "blocked" => PoolError::blocked(name),
        "missing" => PoolError::missing(name),
        "revoked" => PoolError::not_shared(),
        "disabled" => PoolError::disabled(name),
        "rebuilt" => PoolError::conflict("rebuilt", "共享历史已重建，需要重新取得"),
        "cloning" => PoolError::busy(),
        _ => PoolError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "server_disconnected",
            row.error
                .clone()
                .unwrap_or_else(|| format!("与「{name}」的连接已断开")),
        ),
    }
}

fn save(state: &AppState, row: &Replica, notify: bool) -> Result<(), PoolError> {
    let conn = state.store.0.lock().unwrap();
    if conn.execute("UPDATE pool_replicas SET name=?2,state=?3,epoch=?4,cloned_at=?5,checked_at=?6,source_name=?7,source_backend=?8,source_device=?9,
      source_epoch=?10,remote_head=?11,branch=?12,head=?13,has_update=?14,error=?15,needs_confirmation=?16,source_changed=?17,source_branch=?18,source_versioned=?19,source_paused=?20,source_state=?21 WHERE id=?1",
        params![row.id,row.name,row.state,row.epoch,row.cloned_at,row.checked_at,row.server_name,row.source_backend,row.source_device,row.source_epoch,row.remote_head,row.branch,row.head,row.has_update,row.error,row.needs_confirmation,row.source_changed,row.source_branch,row.source_versioned,row.source_paused,row.source_state]).map_err(PoolError::internal)?==0 { return Err(gone()); }
    if notify {
        state.pool_flows.replica(&row.id, None, &row.state);
    }
    Ok(())
}

fn has_pending_archive_intent(store: &Store, replica_id: &str) -> bool {
    let Ok(raw_data) = shares::data_dir(store) else {
        return false;
    };
    let data = canonical_plain(&raw_data).unwrap_or(raw_data);
    archive_intent_path(&data.join("pool").join("replicas"), replica_id).exists()
}

async fn observe(
    state: &Arc<AppState>,
    row: &mut Replica,
    servers: &HashMap<String, crate::servers::Server>,
    remote: Result<Option<&Available>, &PoolError>,
    confirm_mismatch: bool,
) -> Result<(), PoolError> {
    let server = servers.get(&row.server_id);
    let preserved_archive_error = has_pending_archive_intent(&state.store, &row.id)
        .then(|| row.error.clone())
        .flatten();
    let before = (
        row.state.clone(),
        row.name.clone(),
        row.server_name.clone(),
        row.error.clone(),
        row.remote_head.clone(),
        row.needs_confirmation,
        row.has_update,
        row.source_changed,
        row.source_branch.clone(),
        row.source_versioned,
        row.source_paused,
        row.source_state.clone(),
    );
    if let Some(server) = server {
        row.server_name = server.name.clone();
    }
    let cloned = row.cloned_at.is_some();
    let error = match remote {
        Ok(Some(share))
            if !row
                .source_backend
                .as_ref()
                .zip(server.and_then(|s| s.backend_id.as_ref()))
                .is_some_and(|(old, new)| old != new) =>
        {
            row.name = share.name.clone();
            row.source_epoch = Some(share.epoch);
            if !cloned {
                row.epoch = share.epoch;
            }
            row.remote_head = share.head.clone();
            sync_source_device(state, servers, row, None);
            row.state = if cloned && row.epoch != share.epoch && share.state == "active" {
                "rebuilt"
            } else {
                remote_state(&share.state, cloned)
            }
            .into();
            row.error = None;
            sync_available_source(state, row, share, confirm_mismatch).await;
            if cloned {
                if let Ok((data, dest)) = locations(&state.store, row, false) {
                    if clone_marker(&dest, row) == Some(row.epoch) {
                        info(&data, &dest, row).await;
                    }
                }
            }
            if let Some(prev) = preserved_archive_error {
                Some(prev)
            } else if matches!(row.state.as_str(), "ready" | "not_cloned") {
                None
            } else {
                Some(status_error(row).message)
            }
        }
        Ok(_) => {
            row.state = "revoked".into();
            row.needs_confirmation |= cloned;
            Some(PoolError::not_shared().message)
        }
        Err(err) => {
            let is_revoked = matches!(
                err.code,
                "server_unauthorized"
                    | "not_shared"
                    | "server_unknown"
                    | "device_required"
                    | "owner_key_mismatch"
            );
            row.state = if err.code == "disabled" {
                "disabled"
            } else if is_revoked {
                "revoked"
            } else {
                "disconnected"
            }
            .into();
            if is_revoked {
                row.needs_confirmation |= cloned;
            }
            Some(err.message.clone())
        }
    };
    row.error = error;
    row.checked_at = Some(now());
    let notify = before
        != (
            row.state.clone(),
            row.name.clone(),
            row.server_name.clone(),
            row.error.clone(),
            row.remote_head.clone(),
            row.needs_confirmation,
            row.has_update,
            row.source_changed,
            row.source_branch.clone(),
            row.source_versioned,
            row.source_paused,
            row.source_state.clone(),
        );
    save(state, row, notify)
}

async fn refresh_with(
    state: &Arc<AppState>,
    row: &mut Replica,
    confirm_mismatch: bool,
) -> Result<Option<Available>, PoolError> {
    let servers = sources(&state.store)?;
    let inventory = proxy::available(state, &row.server_id).await;
    let matched = inventory
        .as_ref()
        .ok()
        .and_then(|rooms| rooms.iter().find(|room| room.id == row.folder_id).cloned());
    observe(
        state,
        row,
        &servers,
        inventory
            .as_ref()
            .map(|rooms| rooms.iter().find(|room| room.id == row.folder_id)),
        confirm_mismatch,
    )
    .await?;
    inventory.map(|_| matched)
}

fn private_folder(path: &Path, create: bool) -> Result<bool, PoolError> {
    #[cfg(unix)]
    {
        if create {
            use std::os::unix::fs::DirBuilderExt;
            match fs::DirBuilder::new().mode(0o700).create(path) {
                Ok(()) => (),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                Err(e) => return Err(PoolError::internal(e)),
            }
        }
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_dir() && crate::system::access::only_effective_mine(&meta) => {
                Ok(true)
            }
            Ok(_) => Err(PoolError::conflict(
                "invalid_path",
                "副本目录不是本机所有的文件夹",
            )),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(err) => Err(PoolError::internal(err)),
        }
    }
    #[cfg(windows)]
    {
        if create {
            match crate::system::access::create_private_dir(path) {
                Ok(()) => (),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                Err(e) => return Err(PoolError::internal(e)),
            }
        }
        match crate::system::access::verify_private_path(path, true) {
            Ok(true) => Ok(true),
            Ok(false) => Err(PoolError::conflict(
                "invalid_path",
                "副本目录不是本机所有的文件夹",
            )),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(err) => Err(PoolError::internal(err)),
        }
    }
}

fn locations(store: &Store, row: &Replica, create: bool) -> Result<(PathBuf, PathBuf), PoolError> {
    let data = canonical_plain(&shares::data_dir(store)?)?;
    let parent = data.join("pool").join("replicas");
    let dest = parent.join(&row.id);
    #[cfg(windows)]
    let matches_dest = crate::winpath::comparison_key(&row.path)
        == crate::winpath::comparison_key(&dest.to_string_lossy());
    #[cfg(not(windows))]
    let matches_dest = Path::new(&row.path) == dest;
    if !frame::valid_id(&row.id) || !matches_dest {
        return Err(PoolError::conflict("invalid_path", "副本目录位置有误"));
    }
    if private_folder(&data.join("pool"), create)? {
        private_folder(&parent, create)?;
    }
    Ok((data, dest))
}

fn uri(row: &Replica) -> String {
    format!("tap-pool://{}/{}", row.server_id, row.folder_id)
}
fn tool(data: &Path, dir: &Path) -> Command {
    let mut cmd = shadow::isolated_git_cmd(None, data);
    let (_, path) = shadow::git_binary_and_path();
    let path =
        std::env::join_paths(std::iter::once(data.join("bin")).chain(std::env::split_paths(&path)))
            .unwrap_or_else(|_| path);
    cmd.current_dir(dir)
        .env("PATH", path)
        .env("GIT_ALLOW_PROTOCOL", "tap-pool")
        .env("GIT_OPTIONAL_LOCKS", "0");
    #[cfg(windows)]
    {
        let empty_hooks = data.join(".pool-git").join("empty-hooks");
        let _ = shadow::ensure_dir_0700(&empty_hooks);
        cmd.arg("-c")
            .arg(format!("core.hooksPath={}", empty_hooks.display()))
            .args([
                "-c",
                "core.autocrlf=false",
                "-c",
                "core.fileMode=false",
                "-c",
                "core.symlinks=false",
                "-c",
                "core.protectNTFS=true",
                "-c",
                "core.longpaths=true",
            ]);
    }
    #[cfg(not(windows))]
    {
        cmd.args(["-c", "core.hooksPath=/dev/null"]);
    }
    cmd.args([
        "-c",
        "core.fsmonitor=false",
        "-c",
        "maintenance.auto=false",
        "-c",
        "gc.auto=0",
        "-c",
        "init.defaultBranch=main",
    ]);
    let mut cmd = Command::from(cmd);
    cmd.kill_on_drop(true);
    cmd
}

async fn output(mut cmd: Command, limit: Duration) -> Result<std::process::Output, PoolError> {
    tokio::time::timeout(limit, cmd.output())
        .await
        .map_err(|_| PoolError::conflict("timeout", "共享文件夹同步超时"))?
        .map_err(PoolError::internal)
}

/// 帶 `--progress` 的 git：進度記進 `transfer`，`stall` 這麼久沒有任何輸出就中止，取消時馬上結束。回傳的 stderr 不含進度行。
async fn output_with_progress(
    mut cmd: Command,
    transfer: &Transfer,
    stall: Duration,
) -> Result<std::process::Output, PoolError> {
    use tokio::io::AsyncReadExt;
    const KEEP: usize = 64 * 1024;
    let mut child = cmd
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(PoolError::internal)?;
    let mut pipe = child.stderr.take().expect("stderr 已接上管線");
    let mut kept = Vec::new();
    let mut line = Vec::new();
    let mut finish = |line: &mut Vec<u8>| {
        match Progress::parse(&String::from_utf8_lossy(line)) {
            Some(progress) => transfer.set(progress),
            None if kept.len() + line.len() < KEEP => {
                kept.extend_from_slice(line);
                kept.push(b'\n');
            }
            None => {}
        }
        line.clear();
    };
    let mut buffer = [0u8; 4096];
    loop {
        let read = tokio::select! {
            _ = transfer.cancelled() => return Err(PoolError::cancelled()),
            read = tokio::time::timeout(stall, pipe.read(&mut buffer)) => read
                .map_err(|_| PoolError::conflict("timeout", "共享文件夹同步超时：长时间未收到数据，已中止"))?
                .map_err(PoolError::internal)?,
        };
        if read == 0 {
            break;
        }
        for &byte in &buffer[..read] {
            if matches!(byte, b'\r' | b'\n') {
                finish(&mut line);
            } else if line.len() < KEEP {
                line.push(byte);
            }
        }
    }
    finish(&mut line);
    let status = tokio::select! {
        _ = transfer.cancelled() => return Err(PoolError::cancelled()),
        status = tokio::time::timeout(stall, child.wait()) => status
            .map_err(|_| PoolError::conflict("timeout", "共享文件夹同步超时"))?
            .map_err(PoolError::internal)?,
    };
    Ok(std::process::Output {
        status,
        stdout: Vec::new(),
        stderr: kept,
    })
}

/// 只讀的 git（列清單時每次都跑）：逾時 5 秒，失敗或逾時時為 None。
async fn read_raw(data: &Path, dir: &Path, args: &[&str]) -> Option<Vec<u8>> {
    let mut cmd = tool(data, dir);
    cmd.args(args);
    let result = output(cmd, Duration::from_secs(5)).await.ok()?;
    result.status.success().then_some(result.stdout)
}

async fn read_git(data: &Path, dir: &Path, args: &[&str]) -> Option<String> {
    String::from_utf8(read_raw(data, dir, args).await?)
        .ok()
        .map(|s| s.trim().into())
        .filter(|s: &String| !s.is_empty())
}

fn real_repo(dir: &Path) -> bool {
    #[cfg(unix)]
    {
        private_folder(dir, false).unwrap_or(false)
            && fs::symlink_metadata(dir.join(".git")).is_ok_and(|meta| meta.is_dir())
    }
    #[cfg(windows)]
    {
        private_folder(dir, false).unwrap_or(false)
            && crate::system::access::verify_private_path(&dir.join(".git"), true).unwrap_or(false)
    }
}

/// 讀取完整的 `refs/heads/<分支>` 再剝除前綴，避免同名標籤存在時 `--short` 輸出 `heads/<分支>`。
async fn head_branch(data: &Path, dir: &Path) -> Option<String> {
    let full = read_git(data, dir, &["symbolic-ref", "--quiet", "HEAD"]).await?;
    full.strip_prefix("refs/heads/")
        .filter(|b| !b.is_empty())
        .map(str::to_owned)
}

async fn info(data: &Path, dir: &Path, row: &mut Replica) {
    row.head = read_git(data, dir, &["rev-parse", "--verify", "HEAD"])
        .await
        .filter(|id| frame::valid_oid(id));
    row.branch = head_branch(data, dir).await;
    let same_branch = row.source_paused != Some(true)
        && row.branch.as_deref() == Some(effective_source_branch(row));
    if !same_branch {
        // `source_changed` 反映 A 目前分支上的未快照改動；本地在別的分支時不可因此顯示有新版本。
        row.source_changed = false;
    }
    let behind_upstream = match row.branch.as_deref() {
        Some(branch) => {
            let upstream = remote_oid(data, dir, branch).await;
            if upstream.is_none() {
                false
            } else {
                let local = read_git(
                    data,
                    dir,
                    &[
                        "rev-parse",
                        "--verify",
                        "--quiet",
                        &format!("refs/heads/{branch}"),
                    ],
                )
                .await;
                local.is_none()
                    || read_git(
                        data,
                        dir,
                        &[
                            "rev-list",
                            "--count",
                            &format!("refs/heads/{branch}..refs/remotes/origin/{branch}"),
                        ],
                    )
                    .await
                    .and_then(|n| n.parse::<u64>().ok())
                    .is_some_and(|n| n > 0)
            }
        }
        None => false,
    };
    row.has_update = (same_branch && row.source_changed) || behind_upstream;
}

const MAX_REPLAY_COMMITS: usize = 20;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArchiveIntent {
    replica_id: String,
    old_epoch: u64,
    new_epoch: u64,
    stage_path: String,
    archive_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    archived_branch: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    archived_commits: Vec<ArchivedCommit>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    archived_total: Option<u64>,
}

impl ArchiveIntent {
    fn to_report(&self) -> ArchiveReport {
        ArchiveReport {
            archive_path: self.archive_path.clone(),
            archived_branch: self.archived_branch.clone(),
            archived_commits: self.archived_commits.clone(),
            archived_total: self.archived_total,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArchiveReceipt {
    new_epoch: u64,
    report: ArchiveReport,
}

fn archive_intent_path(parent: &Path, replica_id: &str) -> PathBuf {
    parent.join(format!(".archive-{replica_id}.json"))
}

fn archive_receipt_path(parent: &Path, replica_id: &str) -> PathBuf {
    parent.join(format!(".archived-{replica_id}.json"))
}

fn save_archive_intent(parent: &Path, intent: &ArchiveIntent) -> Result<(), PoolError> {
    let bytes = serde_json::to_vec_pretty(intent)
        .map_err(|e| PoolError::internal(format!("序列化封存意图失败：{e}")))?;
    shadow::write_file_atomic(
        &archive_intent_path(parent, &intent.replica_id),
        &bytes,
        0o600,
    )?;
    #[cfg(unix)]
    shadow::fsync_dir(parent).map_err(PoolError::internal)?;
    Ok(())
}

fn save_archive_receipt(parent: &Path, replica_id: &str, new_epoch: u64, report: &ArchiveReport) {
    let receipt = ArchiveReceipt {
        new_epoch,
        report: report.clone(),
    };
    if let Ok(bytes) = serde_json::to_vec_pretty(&receipt) {
        let _ = shadow::write_file_atomic(&archive_receipt_path(parent, replica_id), &bytes, 0o600);
    }
}

pub(crate) fn load_archive_receipt(
    store: &Store,
    replica_id: &str,
    new_epoch: u64,
) -> Option<ArchiveReport> {
    if !frame::valid_id(replica_id) {
        return None;
    }
    let data = canonical_plain(&shares::data_dir(store).ok()?).ok()?;
    let path = archive_receipt_path(&data.join("pool").join("replicas"), replica_id);
    let bytes = fs::read(path).ok()?;
    let receipt: ArchiveReceipt = serde_json::from_slice(&bytes).ok()?;
    (receipt.new_epoch == new_epoch).then_some(receipt.report)
}

type ProposedArchives = Mutex<HashMap<(PathBuf, String), PathBuf>>;
static PROPOSED_ARCHIVES: OnceLock<ProposedArchives> = OnceLock::new();

fn propose_archive_path(parent: &Path, replica_id: &str) -> Result<PathBuf, PoolError> {
    let key = (parent.to_path_buf(), replica_id.to_owned());
    let mut map = PROPOSED_ARCHIVES
        .get_or_init(Default::default)
        .lock()
        .unwrap();
    if let Some(existing) = map.get(&key) {
        if fs::symlink_metadata(existing).is_err() {
            return Ok(existing.clone());
        }
    }
    let base = now();
    for offset in 0..1024u64 {
        let candidate = parent.join(format!("{replica_id}.old-{}", base.saturating_add(offset)));
        if fs::symlink_metadata(&candidate).is_err() {
            map.insert(key, candidate.clone());
            return Ok(candidate);
        }
    }
    Err(PoolError::busy())
}

fn clear_proposed_archive_path(parent: &Path, replica_id: &str) {
    if let Some(lock) = PROPOSED_ARCHIVES.get() {
        lock.lock()
            .unwrap()
            .remove(&(parent.to_path_buf(), replica_id.to_owned()));
    }
}

#[cfg(debug_assertions)]
fn maybe_crash_archive(point: &str) {
    if std::env::var("TAP_CODE_POOL_ARCHIVE_CRASH_POINT")
        .ok()
        .as_deref()
        == Some(point)
    {
        std::process::exit(99);
    }
}

#[cfg(not(debug_assertions))]
fn maybe_crash_archive(_point: &str) {}

fn is_directory_in_use_io_error(err: &std::io::Error) -> bool {
    if err.kind() == std::io::ErrorKind::PermissionDenied {
        return true;
    }
    #[cfg(windows)]
    {
        // ERROR_ACCESS_DENIED (5) | ERROR_SHARING_VIOLATION (32) | ERROR_LOCK_VIOLATION (33)
        matches!(err.raw_os_error(), Some(5 | 32 | 33))
    }
    #[cfg(unix)]
    {
        err.raw_os_error() == Some(rustix::io::Errno::BUSY.raw_os_error())
    }
    #[cfg(not(any(unix, windows)))]
    {
        false
    }
}

fn classify_archive_rename_error(err: &std::io::Error) -> PoolError {
    if is_directory_in_use_io_error(err) {
        PoolError::conflict(
            "directory_in_use",
            "本地副本目录正在被其他程序占用，无法封存旧副本，请关闭占用该目录的程序或终端后重试",
        )
    } else {
        PoolError::internal(format!("无法封存旧副本目录：{err}"))
    }
}

fn raw_move_no_replace(parent: &Path, from: &Path, to: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        let from_name = from
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| std::io::Error::other("无效的源目录名称"))?;
        let to_name = to
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| std::io::Error::other("无效的目标目录名称"))?;
        let root = fs::File::open(parent)?;
        tree_io::move_exclusive(&root, from_name, &root, to_name)?;
        let _ = shadow::fsync_dir(parent);
        Ok(())
    }
    #[cfg(windows)]
    {
        let _ = parent;
        crate::system::access::move_no_replace(from, to)
    }
}

fn move_old_replica_to_archive_with<F>(
    parent: &Path,
    dest: &Path,
    intent: &mut ArchiveIntent,
    mut mover: F,
) -> Result<PathBuf, PoolError>
where
    F: FnMut(&Path, &Path, &Path) -> std::io::Result<()>,
{
    let initial = PathBuf::from(&intent.archive_path);
    match mover(parent, dest, &initial) {
        Ok(()) => return Ok(initial),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(classify_archive_rename_error(&e)),
    }
    let base = now();
    for offset in 0..1024u64 {
        let candidate = parent.join(format!(
            "{}.old-{}",
            intent.replica_id,
            base.saturating_add(offset)
        ));
        if fs::symlink_metadata(&candidate).is_ok() {
            continue;
        }
        intent.archive_path = candidate.to_string_lossy().into_owned();
        save_archive_intent(parent, intent)?;
        match mover(parent, dest, &candidate) {
            Ok(()) => return Ok(candidate),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(classify_archive_rename_error(&e)),
        }
    }
    Err(PoolError::busy())
}

fn place_new_or_rollback_with<F>(
    parent: &Path,
    replica_id: &str,
    stage: &Path,
    dest: &Path,
    actual_archive: &Path,
    active_stage: &mut Option<PathBuf>,
    mut mover: F,
) -> Result<(), PoolError>
where
    F: FnMut(&Path, &Path, &Path) -> std::io::Result<()>,
{
    match mover(parent, stage, dest) {
        Ok(()) => {
            *active_stage = None;
            Ok(())
        }
        Err(place_err) => {
            // 換上新目錄失敗時嘗試將封存目錄退回原位：只有退回成功才能刪除封存意圖；
            // 退回也失敗時必須保留封存意圖與暫存目錄，供下次操作或重啟自動恢復，並在錯誤寫明舊副本目前的位置。
            match mover(parent, actual_archive, dest) {
                Ok(()) => {
                    let _ = fs::remove_file(archive_intent_path(parent, replica_id));
                    let code = if is_directory_in_use_io_error(&place_err) {
                        "directory_in_use"
                    } else {
                        "invalid_path"
                    };
                    Err(PoolError::conflict(
                        code,
                        format!("无法发布本地副本，已将旧副本恢复至原位：{place_err}"),
                    ))
                }
                Err(rollback_err) => {
                    *active_stage = None;
                    crate::log_warn!(
                        "副本 {} 换上新目录失败（{}）且退回封存目录 {} 失败（{}），已保留封存意图供后续恢复",
                        replica_id,
                        place_err,
                        actual_archive.display(),
                        rollback_err
                    );
                    let code = if is_directory_in_use_io_error(&place_err)
                        || is_directory_in_use_io_error(&rollback_err)
                    {
                        "directory_in_use"
                    } else {
                        "invalid_path"
                    };
                    Err(PoolError::conflict(
                        code,
                        format!(
                            "无法换上新副本且暂时无法退回原位（{place_err}；退回失败：{rollback_err}）。旧副本完整保存在 {}，稍后重试或重启执行内核将自动恢复。",
                            actual_archive.display()
                        ),
                    ))
                }
            }
        }
    }
}

fn archive_empty_dir(dest: &Path) -> Result<(), PoolError> {
    let parent = dest.parent().expect("副本有父目录");
    let name = dest.file_name().and_then(|s| s.to_str()).ok_or_else(gone)?;
    let base = now();
    for offset in 0..64u64 {
        let saved = parent.join(format!("{name}.old-{}", base.saturating_add(offset)));
        match raw_move_no_replace(parent, dest, &saved) {
            Ok(()) => return Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(classify_archive_rename_error(&e)),
        }
    }
    Err(PoolError::busy())
}

struct ArchivePreflight {
    epoch: u64,
    archive_path: PathBuf,
    head_branch: Option<String>,
    sessions: u64,
    dirty: u64,
    unpushed: Vec<UnpushedBranch>,
    unreadable: Option<String>,
}

impl ArchivePreflight {
    fn has_risk(&self) -> bool {
        self.sessions > 0
            || self.dirty > 0
            || !self.unpushed.is_empty()
            || self.unreadable.is_some()
    }

    fn confirmation_error(&self, had_confirm: bool) -> PoolError {
        let total_unpushed: u64 = self.unpushed.iter().map(|u| u.commits).sum();
        let archive_str = self.archive_path.to_string_lossy().into_owned();
        let message = if self.sessions > 0 {
            let mut parts = vec![format!("{} 个正在运行的会话", self.sessions)];
            if self.dirty > 0 {
                parts.push(format!("{} 个未提交或未追踪的文件", self.dirty));
            }
            if !self.unpushed.is_empty() {
                parts.push(format!(
                    "{} 个分支共 {} 个未推送的提交",
                    self.unpushed.len(),
                    total_unpushed
                ));
            }
            if let Some(ref reason) = self.unreadable {
                parts.push(reason.clone());
            }
            format!(
                "来源已重建共享历史，本地副本有 {}。请先结束正在使用这个副本的会话，再重新取得副本。",
                parts.join("、")
            )
        } else if let Some(ref reason) = self.unreadable {
            format!("来源已重建共享历史，{reason}。确认后旧副本将封存至 {archive_str} 并重新取得。")
        } else {
            let mut parts = Vec::new();
            if self.dirty > 0 {
                parts.push(format!("{} 个未提交或未追踪的文件", self.dirty));
            }
            if !self.unpushed.is_empty() {
                parts.push(format!(
                    "{} 个分支共 {} 个未推送的提交",
                    self.unpushed.len(),
                    total_unpushed
                ));
            }
            let joined = parts.join("、");
            if had_confirm {
                format!(
                    "来源共享历史或本地副本改动在确认后有变化（当前有 {joined}），请重新确认后再封存旧副本并重新取得。"
                )
            } else {
                format!(
                    "来源已重建共享历史，本地副本有 {joined}。确认后旧副本将封存至 {archive_str} 并重新取得。"
                )
            }
        };

        let mut extra = serde_json::Map::new();
        extra.insert("epoch".into(), serde_json::json!(self.epoch));
        extra.insert("archivePath".into(), serde_json::json!(archive_str));
        extra.insert("sessions".into(), serde_json::json!(self.sessions));
        extra.insert("dirty".into(), serde_json::json!(self.dirty));
        extra.insert("unpushed".into(), serde_json::json!(self.unpushed));
        if self.unreadable.is_some() {
            extra.insert("unreadable".into(), serde_json::json!(true));
        }
        PoolError::conflict("archive_confirmation_required", message).with_extra(extra)
    }
}

fn git_inspect_timeout() -> Duration {
    let ms = std::env::var("TAP_CODE_POOL_GIT_INSPECT_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(20_000)
        .clamp(50, 120_000);
    Duration::from_millis(ms)
}

async fn run_git_inspect(data: &Path, dir: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let mut cmd = tool(data, dir);
    cmd.args(args);
    let out = match output(cmd, git_inspect_timeout()).await {
        Ok(out) => out,
        Err(err) if err.code == "timeout" => {
            return Err("读取本地副本的 Git 状态超时".into());
        }
        Err(_) => {
            return Err("无法启动 Git 读取本地副本状态".into());
        }
    };
    if out.status.success() {
        return Ok(out.stdout);
    }
    let lower = String::from_utf8_lossy(&out.stderr).to_ascii_lowercase();
    if lower.contains("permission denied") || lower.contains("access is denied") {
        Err("本地副本的 Git 目录权限不足，无法读取状态".into())
    } else {
        Err("无法读取本地副本的 Git 状态（仓库可能已损坏）".into())
    }
}

async fn inspect_git_risks(
    data: &Path,
    dest: &Path,
) -> Result<(Option<String>, u64, Vec<UnpushedBranch>), String> {
    if !real_repo(dest) {
        return Err("无法读取本地副本的 Git 仓库（目录或权限异常）".into());
    }
    let status_raw = run_git_inspect(
        data,
        dest,
        &[
            "status",
            "--porcelain=v2",
            "--branch",
            "-z",
            "--untracked-files=all",
            "--no-renames",
        ],
    )
    .await?;
    let mut dirty = 0u64;
    let mut head_branch = None;
    let mut head_oid = None;
    for record in status_raw.split(|b| *b == 0).filter(|r| !r.is_empty()) {
        let Some(header) = record.strip_prefix(b"# ") else {
            dirty += 1;
            continue;
        };
        let Some((key, value)) = std::str::from_utf8(header)
            .ok()
            .and_then(|t| t.split_once(' '))
        else {
            continue;
        };
        match key {
            "branch.head" if value != "(detached)" => head_branch = Some(value.to_owned()),
            "branch.oid" if frame::valid_oid(value) => head_oid = Some(value.to_owned()),
            _ => {}
        }
    }

    let refs_raw = run_git_inspect(
        data,
        dest,
        &["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads"],
    )
    .await?;
    let mut branches: Vec<String> = String::from_utf8_lossy(&refs_raw)
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    branches.sort();

    let mut unpushed = Vec::new();
    for branch in branches {
        let count_raw = if remote_oid(data, dest, &branch).await.is_some() {
            let range = format!("refs/remotes/origin/{branch}..refs/heads/{branch}");
            run_git_inspect(data, dest, &["rev-list", "--count", &range, "--"]).await?
        } else {
            let local_ref = format!("refs/heads/{branch}");
            run_git_inspect(
                data,
                dest,
                &[
                    "rev-list",
                    "--count",
                    &local_ref,
                    "--not",
                    "--remotes=origin",
                    "--",
                ],
            )
            .await?
        };
        let commits: u64 = String::from_utf8_lossy(&count_raw)
            .trim()
            .parse()
            .map_err(|_| "无法解析本地分支的未推送提交数".to_string())?;
        if commits > 0 {
            unpushed.push(UnpushedBranch { branch, commits });
        }
    }

    if head_branch.is_none() && head_oid.is_some() {
        let det_raw = run_git_inspect(
            data,
            dest,
            &[
                "rev-list",
                "--count",
                "HEAD",
                "--not",
                "--branches",
                "--remotes=origin",
                "--",
            ],
        )
        .await?;
        let det_commits: u64 = String::from_utf8_lossy(&det_raw)
            .trim()
            .parse()
            .map_err(|_| "无法解析游离提交数".to_string())?;
        if det_commits > 0 {
            unpushed.push(UnpushedBranch {
                branch: "(detached)".into(),
                commits: det_commits,
            });
        }
    }

    Ok((head_branch, dirty, unpushed))
}

async fn inspect_archive_preflight(
    state: &AppState,
    data: &Path,
    row: &Replica,
    dest: &Path,
    expected_epoch: u64,
) -> Result<ArchivePreflight, PoolError> {
    let parent = dest.parent().expect("副本有父目录");
    let archive_path = propose_archive_path(parent, &row.id)?;
    let sessions = count_active_replica_sessions(state, row, dest)?;
    match inspect_git_risks(data, dest).await {
        Ok((head_branch, dirty, unpushed)) => Ok(ArchivePreflight {
            epoch: expected_epoch,
            archive_path,
            head_branch,
            sessions,
            dirty,
            unpushed,
            unreadable: None,
        }),
        Err(reason) => Ok(ArchivePreflight {
            epoch: expected_epoch,
            archive_path,
            head_branch: None,
            sessions,
            dirty: 0,
            unpushed: Vec::new(),
            unreadable: Some(reason),
        }),
    }
}

fn validate_archive_preflight(
    preflight: &ArchivePreflight,
    confirm: Option<&ArchiveConfirm>,
) -> Result<(), PoolError> {
    if let Some(c) = confirm {
        c.validate()?;
    }
    if !preflight.has_risk() {
        return Ok(());
    }
    if preflight.sessions > 0 {
        return Err(preflight.confirmation_error(confirm.is_some()));
    }
    let Some(c) = confirm else {
        return Err(preflight.confirmation_error(false));
    };
    if c.epoch != preflight.epoch {
        return Err(preflight.confirmation_error(true));
    }
    if preflight.unreadable.is_some() {
        return Ok(());
    }
    if preflight.dirty > c.dirty {
        return Err(preflight.confirmation_error(true));
    }
    for cur in &preflight.unpushed {
        let confirmed = c
            .unpushed
            .iter()
            .find(|u| u.branch == cur.branch)
            .map_or(0, |u| u.commits);
        if cur.commits > confirmed {
            return Err(preflight.confirmation_error(true));
        }
    }
    Ok(())
}

fn parse_replay_log(raw: &[u8]) -> (Vec<ArchivedCommit>, u64) {
    let text = String::from_utf8_lossy(raw);
    let mut commits = Vec::new();
    let mut total = 0u64;
    for line in text.lines() {
        let mut parts = line.splitn(3, '\t');
        let (Some(oid), Some(ts), Some(subject)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        if !frame::valid_oid(oid) {
            continue;
        }
        total += 1;
        if commits.len() < MAX_REPLAY_COMMITS {
            commits.push(ArchivedCommit {
                oid: oid.to_owned(),
                subject: subject.to_owned(),
                at: ts.parse::<i64>().unwrap_or(0),
            });
        }
    }
    (commits, total)
}

async fn collect_replay_commits_between(
    data: &Path,
    dir: &Path,
    local_oid: &str,
    exclude_oid: &str,
) -> (Vec<ArchivedCommit>, Option<u64>) {
    let range = format!("{exclude_oid}..{local_oid}");
    let Some(raw) = read_raw(
        data,
        dir,
        &["log", "--reverse", "--format=%H%x09%ct%x09%s", &range, "--"],
    )
    .await
    else {
        return (Vec::new(), None);
    };
    let (commits, total) = parse_replay_log(&raw);
    (commits, (total > 0).then_some(total))
}

async fn collect_archive_replay(
    data: &Path,
    dir: &Path,
    head_branch: Option<&str>,
    unpushed: &[UnpushedBranch],
) -> (Option<String>, Vec<ArchivedCommit>, Option<u64>) {
    let chosen = head_branch
        .filter(|hb| unpushed.iter().any(|u| u.branch == *hb && u.commits > 0))
        .map(str::to_owned)
        .or_else(|| unpushed.first().map(|u| u.branch.clone()));
    let Some(branch) = chosen else {
        return (None, Vec::new(), None);
    };
    let raw_opt = if branch == "(detached)" {
        read_raw(
            data,
            dir,
            &[
                "log",
                "--reverse",
                "--format=%H%x09%ct%x09%s",
                "HEAD",
                "--not",
                "--branches",
                "--remotes=origin",
                "--",
            ],
        )
        .await
    } else if remote_oid(data, dir, &branch).await.is_some() {
        let range = format!("refs/remotes/origin/{branch}..refs/heads/{branch}");
        read_raw(
            data,
            dir,
            &["log", "--reverse", "--format=%H%x09%ct%x09%s", &range, "--"],
        )
        .await
    } else {
        let local_ref = format!("refs/heads/{branch}");
        read_raw(
            data,
            dir,
            &[
                "log",
                "--reverse",
                "--format=%H%x09%ct%x09%s",
                &local_ref,
                "--not",
                "--remotes=origin",
                "--",
            ],
        )
        .await
    };
    let Some(raw) = raw_opt else {
        return (None, Vec::new(), None);
    };
    let (commits, total) = parse_replay_log(&raw);
    if total == 0 {
        (None, Vec::new(), None)
    } else {
        (Some(branch), commits, Some(total))
    }
}

async fn settle_archive_intent(
    state: &Arc<AppState>,
    data: &Path,
    row: &mut Replica,
) -> Result<Option<ArchiveReport>, PoolError> {
    let parent = data.join("pool").join("replicas");
    let intent_file = archive_intent_path(&parent, &row.id);
    if !intent_file.is_file() {
        return Ok(None);
    }
    let dest = parent.join(&row.id);
    let intent_bytes = match fs::read(&intent_file) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(PoolError::internal(format!("读取封存意图失败：{e}"))),
    };
    let Ok(intent) = serde_json::from_slice::<ArchiveIntent>(&intent_bytes) else {
        return Err(PoolError::internal("封存恢复意图文件已损坏"));
    };
    let stage = PathBuf::from(&intent.stage_path);
    let archive_dir = PathBuf::from(&intent.archive_path);
    let report = intent.to_report();

    if dest.exists() {
        if clone_marker(&dest, row) == Some(intent.new_epoch) {
            // 新副本已換上（new_placed 或 db_updated 斷點）：只補齊收據與資料庫，絕不再封存第二次。
            if stage != dest && stage.exists() {
                cleanup_stage(&stage);
            }
            save_archive_receipt(&parent, &row.id, intent.new_epoch, &report);
            if row.epoch != intent.new_epoch || row.state != "ready" || row.cloned_at.is_none() {
                *row = finish_clone(state, row.clone(), data, &dest, intent.new_epoch).await?;
            }
            let _ = fs::remove_file(&intent_file);
            clear_proposed_archive_path(&parent, &row.id);
            return Ok(Some(report));
        }
        if fs::symlink_metadata(&archive_dir).is_ok() {
            crate::log_warn!(
                "副本 {} 的原位目录与封存目录 {} 同时存在，保留封存意图供后续排查",
                row.id,
                archive_dir.display()
            );
            return Err(PoolError::conflict(
                "invalid_path",
                format!(
                    "本地副本原位目录与封存目录 {} 同时存在，已保留恢复记录，请检查目录后重试",
                    archive_dir.display()
                ),
            ));
        }
        // 搬前中斷（intent_written 斷點）：舊目錄仍在原位且封存位置尚無目錄，保舊並清理暫存目錄。
        if stage != dest && stage.exists() {
            cleanup_stage(&stage);
        }
        if row.state == "cloning" {
            row.state = if row.cloned_at.is_some() {
                "rebuilt"
            } else {
                "not_cloned"
            }
            .into();
            row.error = if row.state == "not_cloned" {
                None
            } else {
                Some(status_error(row).message)
            };
            save(state, row, false)?;
        }
        let _ = fs::remove_file(&intent_file);
        return Ok(None);
    }

    // 舊目錄已搬離原位（old_moved 斷點）：若暫存目錄完好且標記匹配，完成換上；否則將封存目錄安全退回原位。
    if stage.exists() && clone_marker(&stage, row) == Some(intent.new_epoch) {
        raw_move_no_replace(&parent, &stage, &dest)
            .map_err(|e| PoolError::internal(format!("恢复放置新副本失败：{e}")))?;
        save_archive_receipt(&parent, &row.id, intent.new_epoch, &report);
        *row = finish_clone(state, row.clone(), data, &dest, intent.new_epoch).await?;
        let _ = fs::remove_file(&intent_file);
        clear_proposed_archive_path(&parent, &row.id);
        return Ok(Some(report));
    }

    if archive_dir.exists() {
        raw_move_no_replace(&parent, &archive_dir, &dest)
            .map_err(|e| PoolError::internal(format!("回退封存副本失败：{e}")))?;
        if stage.exists() {
            cleanup_stage(&stage);
        }
        row.state = if row.cloned_at.is_some() {
            "rebuilt"
        } else {
            "not_cloned"
        }
        .into();
        row.error = if row.state == "not_cloned" {
            None
        } else {
            Some(status_error(row).message)
        };
        save(state, row, false)?;
        let _ = fs::remove_file(&intent_file);
        return Ok(None);
    }

    Err(PoolError::internal(
        "封存恢复失败：本地副本暂存目录与封存目录皆不存在",
    ))
}

pub(super) async fn recover_at_startup(state: &Arc<AppState>) {
    let raw_data = match shares::data_dir(&state.store) {
        Ok(d) => d,
        Err(err) => {
            crate::log_warn!("启动时读取共享副本数据目录失败：{err}");
            return;
        }
    };
    if !raw_data.join("pool").join("replicas").exists() {
        return;
    }
    let data = match canonical_plain(&raw_data) {
        Ok(d) => d,
        Err(err) => {
            crate::log_warn!("启动时解析共享副本目录失败：{err}");
            return;
        }
    };
    let parent = data.join("pool").join("replicas");
    let rows = match list(&state.store) {
        Ok(r) => r,
        Err(err) => {
            crate::log_warn!("启动时读取共享副本清单失败：{err}");
            return;
        }
    };
    let mut skip_orphan_stage_cleanup = false;
    for original in rows {
        let _guard = match lock(&state.store, &original.id).await {
            Ok(g) => g,
            Err(err) => {
                crate::log_warn!("启动时获取副本 {} 同步锁失败：{}", original.id, err.message);
                skip_orphan_stage_cleanup = true;
                continue;
            }
        };
        let Ok(mut row) = get(&state.store, &original.id) else {
            continue;
        };
        if let Err(err) = settle_archive_intent(state, &data, &mut row).await {
            crate::log_warn!("启动时恢复副本 {} 封存状态失败：{}", row.id, err.message);
            if row.state == "cloning" {
                row.state = if row.cloned_at.is_some() {
                    "rebuilt"
                } else {
                    "not_cloned"
                }
                .into();
            }
            row.error = Some(err.message);
            let _ = save(state, &row, false);
            continue;
        }
        if row.state == "cloning" {
            let dest = parent.join(&row.id);
            let marker = clone_marker(&dest, &row);
            if let Some(se) = row
                .source_epoch
                .filter(|se| marker == Some(*se) && (row.cloned_at.is_none() || *se != row.epoch))
            {
                if let Err(err) = finish_clone(state, row.clone(), &data, &dest, se).await {
                    crate::log_warn!("启动时补完副本 {} 取得状态失败：{}", row.id, err.message);
                    row.error = Some(err.message);
                    let _ = save(state, &row, false);
                }
            } else if row.cloned_at.is_some() && marker == Some(row.epoch) {
                row.state = if row.source_epoch.is_some_and(|se| se != row.epoch) {
                    "rebuilt"
                } else {
                    "ready"
                }
                .into();
                row.error = if row.state == "ready" {
                    None
                } else {
                    Some(status_error(&row).message)
                };
                let _ = save(state, &row, false);
            } else if row.cloned_at.is_none() && !dest.exists() {
                row.state = "not_cloned".into();
                row.error = None;
                let _ = save(state, &row, false);
            }
        }
        let dest = parent.join(&row.id);
        if row.cloned_at.is_some() && clone_marker(&dest, &row) == Some(row.epoch) {
            if let Err(err) =
                settle_pending_branch_rename(state, &data, &parent, &mut row, &dest).await
            {
                crate::log_warn!(
                    "启动时补完副本 {} 改名上游追踪失败：{}",
                    row.id,
                    err.message
                );
            }
        }
    }

    // 清理未對應任何殘留意圖的孤兒 `.clone-*` 暫存目錄，絕不觸碰 `<id>` 或 `<id>.old-*`。
    // 若有任何 `.archive-*.json` 意圖檔無法讀取或解析，本次啟動不清任何 `.clone-*`，避免誤刪待恢復副本的暫存目錄。
    let mut protected_stages = std::collections::HashSet::new();
    match fs::read_dir(&parent) {
        Ok(entries) => {
            for entry in entries {
                let Ok(entry) = entry else {
                    skip_orphan_stage_cleanup = true;
                    break;
                };
                let name = entry.file_name();
                let Some(s) = name.to_str() else {
                    continue;
                };
                if s.starts_with(".archive-") && s.ends_with(".json") {
                    match fs::read(entry.path())
                        .ok()
                        .and_then(|bytes| serde_json::from_slice::<ArchiveIntent>(&bytes).ok())
                    {
                        Some(intent) => {
                            let st = PathBuf::from(&intent.stage_path);
                            if let Ok(canon) = canonical_plain(&st) {
                                protected_stages.insert(canon);
                            }
                            protected_stages.insert(st);
                        }
                        None => {
                            skip_orphan_stage_cleanup = true;
                            break;
                        }
                    }
                }
            }
        }
        Err(_) => return,
    }
    if skip_orphan_stage_cleanup {
        return;
    }
    if let Ok(entries) = fs::read_dir(&parent) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with(".clone-"))
                && !protected_stages.contains(&path)
            {
                cleanup_stage(&path);
            }
        }
    }
}

fn clone_marker(dest: &Path, row: &Replica) -> Option<u64> {
    if !real_repo(dest) {
        return None;
    }
    #[cfg(unix)]
    let file = {
        use rustix::fs::{Mode, OFlags};
        let dir = rustix::fs::open(
            dest,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .ok()?;
        let git = tree_io::directory(&dir, ".git").ok()?;
        tree_io::open_regular(&git, "tap-pool-replica.json").ok()?
    };
    #[cfg(windows)]
    let file = crate::system::access::open_regular_no_follow(
        &dest.join(".git").join("tap-pool-replica.json"),
    )
    .ok()?;
    let marker: Marker = serde_json::from_reader(file.take(4096)).ok()?;
    (marker.id == row.id && marker.server == row.server_id && marker.folder == row.folder_id)
        .then_some(marker.epoch)
}

#[cfg(windows)]
fn cleanup_stage(stage: &Path) {
    let _ = crate::system::access::remove_tree_no_follow(stage);
}

#[cfg(not(windows))]
fn cleanup_stage(stage: &Path) {
    let _ = fs::remove_dir_all(stage);
}

#[cfg(windows)]
fn long_path_error(stderr: &[u8]) -> Option<PoolError> {
    let text = String::from_utf8_lossy(stderr);
    let lower = text.to_ascii_lowercase();
    if !(lower.contains("filename too long")
        || lower.contains("file name too long")
        || lower.contains("path too long")
        || lower.contains("cannot create directory at")
        || lower.contains("unable to create file"))
    {
        return None;
    }
    if !(lower.contains("too long") || lower.contains("filename") || lower.contains("260")) {
        return None;
    }
    let path = text
        .lines()
        .find_map(|line| {
            let start = line.find('\'')?;
            let rest = &line[start + 1..];
            let end = rest.find('\'')?;
            Some(rest[..end].to_string())
        })
        .unwrap_or_else(|| "目标路径".to_string());
    Some(PoolError::conflict(
        "path_too_long",
        format!("文件路径过长：{path}"),
    ))
}

#[cfg(windows)]
async fn configure_windows_replica(data: &Path, stage: &Path) -> Result<(), PoolError> {
    for (key, value) in [
        ("core.autocrlf", "false"),
        ("core.fileMode", "false"),
        ("core.symlinks", "false"),
        ("core.protectNTFS", "true"),
        ("core.longpaths", "true"),
    ] {
        let mut cfg = tool(data, stage);
        cfg.args(["config", "--local", key, value]);
        let res = output(cfg, Duration::from_secs(15)).await?;
        if !res.status.success() {
            return Err(PoolError::internal(format!("无法写入副本 Git 配置：{key}")));
        }
    }
    Ok(())
}

#[cfg(windows)]
async fn validate_windows_tree(
    data: &Path,
    repo: &Path,
    rev: &str,
) -> Result<Vec<String>, PoolError> {
    let mut ls = tool(data, repo);
    ls.args(["ls-tree", "-r", "-z", "--full-tree", rev]);
    let out = output(ls, FETCH_TIMEOUT).await?;
    if !out.status.success() {
        return Err(PoolError::internal("无法读取共享文件夹的文件清单"));
    }
    super::names::validate_windows_ls_tree(&out.stdout)
        .map_err(|msg| PoolError::conflict("invalid_path", msg))
}

async fn configure_empty_clone_branch(
    data: &Path,
    stage: &Path,
    target_branch: &str,
) -> Result<(), PoolError> {
    let mut sym = tool(data, stage);
    sym.args(["symbolic-ref", "HEAD"])
        .arg(format!("refs/heads/{target_branch}"));
    let sym_out = output(sym, Duration::from_secs(15)).await?;
    if !sym_out.status.success() {
        return Err(PoolError::internal("无法设置空白副本的初始分支"));
    }
    if target_branch != "main" {
        let mut rm = tool(data, stage);
        rm.args(["config", "--local", "--remove-section", "branch.main"]);
        let _ = output(rm, Duration::from_secs(5)).await;
    }
    for (key, value) in [
        (
            format!("branch.{target_branch}.remote"),
            "origin".to_string(),
        ),
        (
            format!("branch.{target_branch}.merge"),
            format!("refs/heads/{target_branch}"),
        ),
    ] {
        let mut cfg = tool(data, stage);
        cfg.args(["config", "--local"]).arg(&key).arg(&value);
        let res = output(cfg, Duration::from_secs(15)).await?;
        if !res.status.success() {
            return Err(PoolError::internal("无法设置空白副本的追踪配置"));
        }
    }
    Ok(())
}

async fn check_clone_rebuilt(
    state: &Arc<AppState>,
    row: &Replica,
    expected: u64,
    result: &std::process::Output,
) -> Option<PoolError> {
    let latest = proxy::available(state, &row.server_id).await.ok()?;
    let share = latest.iter().find(|r| r.id == row.folder_id)?;
    if share.epoch == expected {
        return None;
    }
    let text = String::from_utf8_lossy(&result.stderr);
    let hint = text
        .lines()
        .find_map(|line| line.strip_prefix("tap-pool: "))
        .map(|s| s.chars().take(240).collect::<String>());
    Some(PoolError::conflict(
        "rebuilt",
        hint.unwrap_or_else(|| "共享历史已重建，需要重新取得".to_string()),
    ))
}

async fn obtain(
    state: &Arc<AppState>,
    mut row: Replica,
    archive_confirm: Option<&ArchiveConfirm>,
) -> Result<ObtainOutcome, PoolError> {
    if let Some(c) = archive_confirm {
        c.validate()?;
    }
    // 本機還沒有這個副本（尚未取得且沒有舊目錄要封存）時，若首次連上觸發 A 端舊共享自動升級而回 rebuilt，
    // 重新讀來源清單後自動再取得一次（最多重試一次）；已有舊副本時不自動重試，照封存確認流程。
    let first_time = {
        let (_, dest) = locations(&state.store, &row, true)?;
        let exists = private_folder(&dest, false)?;
        let expected = row.source_epoch.unwrap_or(row.epoch);
        let needs_archive = exists
            && (row.state == "rebuilt"
                || (row.cloned_at.is_some()
                    && clone_marker(&dest, &row).is_some_and(|m| m != expected)));
        row.cloned_at.is_none() && !needs_archive
    };
    for attempt in 0..2usize {
        match obtain_once(state, row.clone(), archive_confirm).await {
            Ok(outcome) => return Ok(outcome),
            Err(err) if first_time && attempt == 0 && err.code == "rebuilt" => {
                row = get(&state.store, &row.id)?;
                if row.cloned_at.is_some() {
                    return Err(err);
                }
                row.state = "not_cloned".into();
                row.error = None;
                let _ = save(state, &row, false);
            }
            Err(err) => return Err(err),
        }
    }
    unreachable!()
}

async fn obtain_once(
    state: &Arc<AppState>,
    mut row: Replica,
    archive_confirm: Option<&ArchiveConfirm>,
) -> Result<ObtainOutcome, PoolError> {
    if let Some(c) = archive_confirm {
        c.validate()?;
    }
    let (init_data, _) = locations(&state.store, &row, true)?;
    let settled_report = settle_archive_intent(state, &init_data, &mut row).await?;
    let interrupted = row.state == "cloning";
    let available_share = refresh_with(state, &mut row, false).await?;
    if !matches!(row.state.as_str(), "ready" | "not_cloned" | "rebuilt") {
        return Err(status_error(&row));
    }
    let (data, dest) = locations(&state.store, &row, true)?;
    let expected = row.source_epoch.unwrap_or(row.epoch);
    if row.state == "ready" && clone_marker(&dest, &row) == Some(row.epoch) {
        let archived = settled_report.or_else(|| {
            archive_confirm.and_then(|_| load_archive_receipt(&state.store, &row.id, row.epoch))
        });
        return Ok(ObtainOutcome {
            replica: row,
            archived,
        });
    }
    if clone_marker(&dest, &row) == Some(expected)
        && (interrupted || row.cloned_at.is_none() || row.state == "rebuilt")
    {
        // rename 已成功、資料列還沒提交時重啟：只認 Core 在完整 clone 後留下的標記。
        let row = finish_clone(state, row, &data, &dest, expected).await?;
        let archived =
            settled_report.or_else(|| load_archive_receipt(&state.store, &row.id, expected));
        return Ok(ObtainOutcome {
            replica: row,
            archived,
        });
    }
    let exists = private_folder(&dest, false)?;
    let needs_archive = exists
        && (row.state == "rebuilt"
            || (row.cloned_at.is_some()
                && clone_marker(&dest, &row).is_some_and(|m| m != expected)));
    if exists
        && !needs_archive
        && fs::read_dir(&dest)
            .map_err(PoolError::internal)?
            .next()
            .is_some()
    {
        return Err(PoolError::conflict(
            "directory_not_empty",
            "只能在不存在或空的目录中取得副本",
        ));
    }
    if needs_archive {
        let preflight = inspect_archive_preflight(state, &data, &row, &dest, expected).await?;
        validate_archive_preflight(&preflight, archive_confirm)?;
    }
    tokio::task::spawn_blocking(shadow::check_git_version)
        .await
        .map_err(PoolError::internal)??;

    // 先以 `/check` 取得來源即時分支；若來源處於暫停狀態則不進入 cloning、不建立目錄。
    // 大資料夾在 `/check` 逾時或暫時連不上時，退回使用清單（Available）的分支繼續；授權、版本、暫停等錯誤照舊直接回報。
    match probe_source(state, &row.server_id, &row.folder_id).await {
        Ok(initial_probe) => {
            apply_probe_source(&mut row, &initial_probe);
            if row.source_paused == Some(true) {
                let err = source_paused_error(&row);
                row.error = Some(err.message.clone());
                save(state, &row, true)?;
                return Err(err);
            }
        }
        Err(err) if matches!(err.code, "server_unreachable" | "timeout") => {
            if let Some(ref share) = available_share {
                row.source_branch = share.source.branch.clone();
                if share.source.versioned.is_some() {
                    row.source_versioned = share.source.versioned;
                }
            }
            row.source_paused = None;
            row.source_state = None;
        }
        Err(err) => return Err(err),
    }

    let previous = row.state.clone();
    let old_epoch = row.epoch;
    // 先登記進度再改狀態：看到「正在取得」的頁面馬上會來問。
    let transfer = state.pool_flows.jobs.transfer(&row.id);
    row.state = "cloning".into();
    row.error = None;
    save(state, &row, true)?;
    let parent = dest.parent().expect("副本有父目录");
    let mut active_stage: Option<PathBuf> = None;
    let result = async {
        let mut retries = 0usize;
        let (_stage_name, stage) = loop {
            let target_branch = effective_source_branch(&row).to_owned();
            let stage_name = format!(".clone-{}", uuid::Uuid::new_v4());
            let stage = parent.join(&stage_name);
            active_stage = Some(stage.clone());
            private_folder(&stage, true)?;

            let mut git = tool(&data, parent);
            git.arg("clone");
            #[cfg(windows)]
            git.arg("--no-checkout");
            git.args([
                "--progress",
                "--origin",
                "origin",
                "--no-single-branch",
                "--branch",
                &target_branch,
                "--no-tags",
                "--template=",
                "--",
            ])
            .arg(uri(&row))
            .arg(&stage);
            let clone_out = output_with_progress(git, &transfer, CLONE_STALL).await?;
            if !clone_out.status.success() {
                let stderr = String::from_utf8_lossy(&clone_out.stderr);
                let missing_branch = !stderr.contains("tap-pool: ")
                    && (stderr.contains("not found in upstream origin")
                        || stderr.contains("Remote branch"));
                if !missing_branch {
                    if let Some(rebuilt_err) =
                        check_clone_rebuilt(state, &row, expected, &clone_out).await
                    {
                        return Err(rebuilt_err);
                    }
                    return Err(command_error(&row, &clone_out, "无法取得共享文件夹"));
                }
                // 分支找不到可能是開啟 upload-pack 時 A 已切到別的分支（快照記在清單中），也可能是來源完全沒有任何歷史。
                let latest = proxy::available(state, &row.server_id).await?;
                let Some(remote_share) = latest
                    .iter()
                    .find(|r| r.id == row.folder_id && r.epoch == expected && r.state == "active")
                else {
                    return Err(PoolError::conflict(
                        "rebuilt",
                        "共享文件夹已变化，请重新取得",
                    ));
                };
                row.source_branch = remote_share.source.branch.clone();
                if remote_share.source.versioned.is_some() {
                    row.source_versioned = remote_share.source.versioned;
                }
                if effective_source_branch(&row) != target_branch {
                    cleanup_stage(&stage);
                    if retries < 2 {
                        retries += 1;
                        continue;
                    }
                    return Err(PoolError::busy());
                }
                // 來源仍在同一分支：改以不帶 `--branch` 取得空白歷史，完成後把 HEAD 指到來源分支。
                cleanup_stage(&stage);
                private_folder(&stage, true)?;
                let mut fallback = tool(&data, parent);
                fallback.arg("clone");
                #[cfg(windows)]
                fallback.arg("--no-checkout");
                fallback
                    .args([
                        "--progress",
                        "--origin",
                        "origin",
                        "--no-single-branch",
                        "--no-tags",
                        "--template=",
                        "--",
                    ])
                    .arg(uri(&row))
                    .arg(&stage);
                let fb_out = output_with_progress(fallback, &transfer, CLONE_STALL).await?;
                if !fb_out.status.success() || !real_repo(&stage) {
                    if let Some(rebuilt_err) =
                        check_clone_rebuilt(state, &row, expected, &fb_out).await
                    {
                        return Err(rebuilt_err);
                    }
                    return Err(command_error(&row, &fb_out, "无法取得共享文件夹"));
                }
                let has_any_remote = read_git(
                    &data,
                    &stage,
                    &["for-each-ref", "--count=1", "refs/remotes/origin"],
                )
                .await
                .is_some()
                    || read_git(&data, &stage, &["rev-parse", "--verify", "--quiet", "HEAD"])
                        .await
                        .is_some();
                if has_any_remote {
                    // 非空白歷史，代表期間來源剛切換並建立別的分支：查一次最新清單後丟棄重試。
                    let latest = proxy::available(state, &row.server_id).await?;
                    if let Some(remote_share) = latest.iter().find(|r| {
                        r.id == row.folder_id && r.epoch == expected && r.state == "active"
                    }) {
                        row.source_branch = remote_share.source.branch.clone();
                        if remote_share.source.versioned.is_some() {
                            row.source_versioned = remote_share.source.versioned;
                        }
                    }
                    cleanup_stage(&stage);
                    if retries < 2 {
                        retries += 1;
                        continue;
                    }
                    return Err(PoolError::busy());
                }
                configure_empty_clone_branch(&data, &stage, &target_branch).await?;
            } else if !real_repo(&stage) {
                return Err(command_error(&row, &clone_out, "无法取得共享文件夹"));
            }

            #[cfg(windows)]
            {
                configure_windows_replica(&data, &stage).await?;
                if read_git(&data, &stage, &["rev-parse", "--verify", "--quiet", "HEAD"])
                    .await
                    .is_some()
                {
                    let expected_files = validate_windows_tree(&data, &stage, "HEAD").await?;
                    let mut checkout = tool(&data, &stage);
                    checkout.args(["checkout", "--progress", "HEAD"]);
                    let co = output_with_progress(checkout, &transfer, CLONE_STALL).await?;
                    if !co.status.success() {
                        if let Some(err) = long_path_error(&co.stderr) {
                            return Err(err);
                        }
                        return Err(command_error(&row, &co, "无法检出共享文件夹"));
                    }
                    let stage_verify = stage.clone();
                    tokio::task::spawn_blocking(move || {
                        crate::system::access::verify_windows_stage_entries(
                            &stage_verify,
                            &expected_files,
                        )
                    })
                    .await
                    .map_err(PoolError::internal)?
                    .map_err(|msg| PoolError::conflict("invalid_path", msg))?;
                }
            }

            // 完成後以當次的 `proxy::available` 核對分支與世代：A 剛在開啟 upload-pack 連線時做過快照，
            // 清單的分支就是那一次的分支（舊版 A 沒有分支欄位時維持當作 main），不必再掃描一次。
            let latest = proxy::available(state, &row.server_id).await?;
            let Some(remote_share) = latest
                .iter()
                .find(|r| r.id == row.folder_id && r.epoch == expected && r.state == "active")
            else {
                return Err(PoolError::conflict(
                    "rebuilt",
                    "共享文件夹已变化，请重新取得",
                ));
            };
            row.source_branch = remote_share.source.branch.clone();
            if remote_share.source.versioned.is_some() {
                row.source_versioned = remote_share.source.versioned;
            }
            if row.source_paused.is_none()
                && (remote_share.source.branch.is_some() || remote_share.source.versioned.is_some())
            {
                row.source_paused = Some(false);
                if row.source_state.is_none() {
                    row.source_state = Some("active".into());
                }
            }
            if effective_source_branch(&row) != target_branch
                || head_branch(&data, &stage).await.as_deref() != Some(target_branch.as_str())
            {
                cleanup_stage(&stage);
                if retries < 2 {
                    retries += 1;
                    continue;
                }
                return Err(PoolError::busy());
            }
            break (stage_name, stage);
        };

        save_marker(
            &stage.join(".git").join("tap-pool-replica.json"),
            &Marker {
                id: row.id.clone(),
                server: row.server_id.clone(),
                folder: row.folder_id.clone(),
                epoch: expected,
            },
        )?;
        if clone_marker(&stage, &row) != Some(expected) {
            return Err(PoolError::internal("新取得的暂存副本标记校验失败"));
        }

        // 之後是換上新目錄：從這裡起不再取消。
        transfer.check()?;
        if needs_archive {
            // 交換前再次核對舊目錄狀態（避免取得新副本期間啟動了會話或增加了未確認的檔案／提交）。
            let preflight = inspect_archive_preflight(state, &data, &row, &dest, expected).await?;
            validate_archive_preflight(&preflight, archive_confirm)?;
            let (archived_branch, archived_commits, archived_total) =
                if preflight.unreadable.is_none() && !preflight.unpushed.is_empty() {
                    collect_archive_replay(
                        &data,
                        &dest,
                        preflight.head_branch.as_deref(),
                        &preflight.unpushed,
                    )
                    .await
                } else {
                    (None, Vec::new(), None)
                };

            let mut intent = ArchiveIntent {
                replica_id: row.id.clone(),
                old_epoch,
                new_epoch: expected,
                stage_path: stage.to_string_lossy().into_owned(),
                archive_path: preflight.archive_path.to_string_lossy().into_owned(),
                archived_branch,
                archived_commits,
                archived_total,
            };
            save_archive_intent(parent, &intent)?;
            maybe_crash_archive("intent_written");

            let actual_archive = match move_old_replica_to_archive_with(
                parent,
                &dest,
                &mut intent,
                raw_move_no_replace,
            ) {
                Ok(path) => path,
                Err(err) => {
                    let _ = fs::remove_file(archive_intent_path(parent, &row.id));
                    return Err(err);
                }
            };
            intent.archive_path = actual_archive.to_string_lossy().into_owned();
            clear_proposed_archive_path(parent, &row.id);
            maybe_crash_archive("old_moved");

            place_new_or_rollback_with(
                parent,
                &row.id,
                &stage,
                &dest,
                &actual_archive,
                &mut active_stage,
                raw_move_no_replace,
            )?;
            let report = intent.to_report();
            save_archive_receipt(parent, &row.id, expected, &report);
            maybe_crash_archive("new_placed");
            Ok::<Option<ArchiveReport>, PoolError>(Some(report))
        } else {
            if exists {
                if !private_folder(&dest, false)?
                    || fs::read_dir(&dest)
                        .map_err(PoolError::internal)?
                        .next()
                        .is_some()
                {
                    return Err(PoolError::conflict(
                        "directory_not_empty",
                        "副本目录已有文件，未取得副本",
                    ));
                }
                archive_empty_dir(&dest)?;
            }
            raw_move_no_replace(parent, &stage, &dest).map_err(|e| {
                PoolError::conflict("invalid_path", format!("无法发布本地副本：{e}"))
            })?;
            active_stage = None;
            Ok(None)
        }
    }
    .await;
    let archived = match result {
        Ok(archived) => archived,
        Err(error) => {
            if let Some(stage) = active_stage.as_deref() {
                cleanup_stage(stage);
            }
            row.state = previous;
            // 使用者自己取消的不算錯誤。
            row.error = (error.code != "cancelled").then(|| error.message.clone());
            save(state, &row, true)?;
            return Err(error);
        }
    };
    let row = finish_clone(state, row, &data, &dest, expected).await?;
    if archived.is_some() {
        maybe_crash_archive("db_updated");
        let _ = fs::remove_file(archive_intent_path(parent, &row.id));
    }
    Ok(ObtainOutcome {
        replica: row,
        archived,
    })
}

fn command_error(row: &Replica, result: &std::process::Output, summary: &str) -> PoolError {
    // 只轉達本機 helper 專用的中文診斷；Git 任意 stderr 不回給頁面或日誌。
    let text = String::from_utf8_lossy(&result.stderr);
    let hint = text
        .lines()
        .find_map(|line| line.strip_prefix("tap-pool: "))
        .map(|s| s.chars().take(240).collect::<String>());
    PoolError::conflict(
        "git_failed",
        hint.unwrap_or_else(|| format!("{summary}「{}」", row.name)),
    )
}

async fn finish_clone(
    state: &Arc<AppState>,
    mut row: Replica,
    data: &Path,
    dest: &Path,
    epoch: u64,
) -> Result<Replica, PoolError> {
    row.epoch = epoch;
    row.state = "ready".into();
    row.cloned_at = Some(now());
    row.source_changed = false;
    row.error = None;
    // 啟動時補做的封存可能還問不到來源：查不到就沿用原本記下的裝置。
    let previous_device = row.source_device.clone();
    record_confirmed_source_device(state, &mut row)?;
    row.source_device = row.source_device.take().or(previous_device);
    info(data, dest, &mut row).await;
    save(state, &row, true)?;
    Ok(row)
}

pub(super) async fn clone_replica(
    state: &Arc<AppState>,
    id: &str,
    archive_confirm: Option<&ArchiveConfirm>,
) -> Result<ObtainOutcome, PoolError> {
    if let Some(c) = archive_confirm {
        c.validate()?;
    }
    let row = get(&state.store, id)?;
    let _guard = lock(&state.store, &row.id).await?;
    obtain(state, get(&state.store, id)?, archive_confirm).await
}

pub(super) async fn fetch(
    state: &Arc<AppState>,
    id: &str,
    confirm: bool,
) -> Result<Replica, PoolError> {
    let row = get(&state.store, id)?;
    let _guard = lock(&state.store, &row.id).await?;
    let mut row = get(&state.store, id)?;
    refresh_with(state, &mut row, false).await?;
    if row.state == "ready" {
        if let Ok(probe) = probe_source(state, &row.server_id, &row.folder_id).await {
            apply_probe_source(&mut row, &probe);
        }
    }
    let row = fetch_checked(state, row, confirm).await?;
    state.pool_flows.replica(&row.id, None, &row.state);
    Ok(row)
}

/// 副本可以與來源同步：來源是可用的、已確認同步關聯、本地的 Git 倉庫是 Core 取得的那一份。
fn usable(store: &Store, row: &Replica, confirm: bool) -> Result<(PathBuf, PathBuf), PoolError> {
    if row.state != "ready" {
        return Err(if row.state == "not_cloned" {
            PoolError::conflict("not_cloned", "请先取得本地副本")
        } else {
            status_error(row)
        });
    }
    if row.needs_confirmation && !confirm {
        return Err(PoolError::conflict(
            "confirm_required",
            "请先确认恢复共享文件夹的同步关联",
        ));
    }
    let (data, dest) = locations(store, row, false)?;
    if clone_marker(&dest, row) != Some(row.epoch) {
        return Err(PoolError::conflict(
            "invalid_path",
            "找不到本地副本的 Git 仓库",
        ));
    }
    Ok((data, dest))
}

/// 畫面上看得到、變了才要通知頁面的欄位。
fn summary(
    row: &Replica,
) -> (
    Option<String>,
    Option<String>,
    bool,
    bool,
    bool,
    Option<String>,
    Option<String>,
    Option<bool>,
    Option<bool>,
    Option<String>,
) {
    (
        row.branch.clone(),
        row.head.clone(),
        row.has_update,
        row.source_changed,
        row.needs_confirmation,
        row.error.clone(),
        row.source_branch.clone(),
        row.source_versioned,
        row.source_paused,
        row.source_state.clone(),
    )
}

const LEGACY_SINGLE_REFSPEC: &[u8] = b"+refs/heads/main:refs/remotes/origin/main";
const ALL_HEADS_REFSPEC: &str = "+refs/heads/*:refs/remotes/origin/*";

/// 既有單一分支副本的 `remote.origin.fetch` 只在完全等於舊預設值時升級為萬用 refspec；使用者自訂過的不動。
async fn upgrade_default_fetch_refspec(data: &Path, dir: &Path) {
    let Some(raw) = read_raw(
        data,
        dir,
        &[
            "config",
            "--local",
            "--null",
            "--get-all",
            "remote.origin.fetch",
        ],
    )
    .await
    else {
        return;
    };
    let entries: Vec<&[u8]> = raw
        .split(|b| *b == 0)
        .filter(|entry| !entry.is_empty())
        .collect();
    if entries.as_slice() == [LEGACY_SINGLE_REFSPEC] {
        let mut cfg = tool(data, dir);
        cfg.args([
            "config",
            "--local",
            "remote.origin.fetch",
            ALL_HEADS_REFSPEC,
        ]);
        let _ = output(cfg, Duration::from_secs(10)).await;
    }
}

async fn fetch_checked(
    state: &Arc<AppState>,
    mut row: Replica,
    confirm: bool,
) -> Result<Replica, PoolError> {
    let (data, dest) = usable(&state.store, &row, confirm)?;
    let before = summary(&row);
    upgrade_default_fetch_refspec(&data, &dest).await;
    let mut cmd = tool(&data, &dest);
    cmd.args([
        "fetch",
        "--prune",
        "--no-tags",
        "--no-recurse-submodules",
        "--no-auto-gc",
        "--",
    ])
    .arg(uri(&row))
    .arg(ALL_HEADS_REFSPEC);
    let result = output(cmd, FETCH_TIMEOUT).await?;
    if !result.status.success() {
        let error = command_error(&row, &result, "无法检查共享文件夹");
        row.error = Some(error.message.clone());
        save(state, &row, true)?;
        return Err(error);
    }
    if confirm {
        record_confirmed_source_device(state, &mut row)?;
    }
    // fetch 會讓來源先快照：取回的已含來源的全部改動；若封存恢復意圖尚未結清，保留原本的恢復失敗原因。
    let preserved_archive_error = has_pending_archive_intent(&state.store, &row.id)
        .then(|| row.error.clone())
        .flatten();
    row.source_changed = false;
    row.error = preserved_archive_error;
    info(&data, &dest, &mut row).await;
    let changed = before != summary(&row);
    save(state, &row, changed)?;
    Ok(row)
}

/// 背景檢查：先問來源有沒有尚未快照的改動，不先 fetch，免得每一輪都讓來源產生快照。
/// - 有改動：不 fetch，僅在本地分支與來源分支相同時記 `source_changed`，等使用者主動更新時才快照。
/// - 沒有改動、來源目前分支與本機已取得的 `origin/<來源分支>` 不同（例如別台推送過）：照舊 fetch；
///   這時來源的快照沒有變化，不會產生提交。
/// - 都相同，或來源回「不確定」：不 fetch，只重讀本機的分支與提交。
/// - 來源的版本太舊沒有這個接口，或檢查失敗：退回原本的 fetch。
async fn check_source(state: &Arc<AppState>, mut row: Replica) -> Result<Replica, PoolError> {
    let (data, dest) = usable(&state.store, &row, false)?;
    let before = summary(&row);
    match probe_source(state, &row.server_id, &row.folder_id).await {
        Ok(probe @ proxy::Probe::Known { .. }) => {
            apply_probe_source(&mut row, &probe);
            let local_br = head_branch(&data, &dest).await;
            let src_br = effective_source_branch(&row).to_owned();
            let same_branch =
                row.source_paused != Some(true) && local_br.as_deref() == Some(src_br.as_str());
            if row.source_paused == Some(true) {
                row.source_changed = false;
            } else if let proxy::Probe::Known { changed, head, .. } = probe {
                match changed {
                    Some(true) => row.source_changed = same_branch,
                    Some(false) => {
                        if head.is_some() && head != remote_oid(&data, &dest, &src_br).await {
                            return fetch_checked(state, row, false).await;
                        }
                        // 來源已沒有尚未快照的改動（例如加了檔又刪掉，或會話裡已手動拉取過）。
                        row.source_changed = false;
                    }
                    None => {
                        if !same_branch {
                            row.source_changed = false;
                        }
                    }
                }
            }
        }
        Ok(proxy::Probe::Unsupported) | Err(_) => return fetch_checked(state, row, false).await,
    }
    info(&data, &dest, &mut row).await;
    let changed = before != summary(&row);
    save(state, &row, changed)?;
    Ok(row)
}

/// 本地副本相對來源的狀態（`GET /pool/replicas` 每一筆的 `local`）。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Local {
    /// 未提交改動的檔案數，含未追蹤、不含被忽略的。
    pub dirty: u64,
    /// 本地分支相對 `origin/<分支>` 領先、落後的提交數。
    pub ahead: u64,
    pub behind: u64,
    pub can_fast_forward: bool,
    /// 本地分支與 `origin/<分支>` 同名但沒有共同歷史（來源撤下後重新建立）。
    pub unrelated: bool,
}

/// 每次列清單都要算：多數情況只跑一次 `git status`（逾時 5 秒、不寫索引），一併算出本地分支是否來自來源。
/// 尚未取得副本、不在分支上、分支在來源沒有對應或讀不到時 `Local` 為 None；尚未取得或不在分支上時 `branchFromSource` 為 false。
pub(super) async fn local_and_from_source(store: &Store, row: &Replica) -> (Option<Local>, bool) {
    if row.cloned_at.is_none() {
        return (None, false);
    }
    let Ok((data, dest)) = locations(store, row, false) else {
        return (None, false);
    };
    if clone_marker(&dest, row) != Some(row.epoch) {
        return (None, false);
    }
    let Some(st) = status(&data, &dest).await else {
        let from_src = match head_branch(&data, &dest).await {
            Some(br) => branch_from_source(&data, &dest, row, &br).await,
            None => false,
        };
        return (None, from_src);
    };
    let from_src = match st.branch.as_deref() {
        Some(br) => branch_from_source(&data, &dest, row, br).await,
        None => false,
    };
    let local = local_status_from_parsed(&data, &dest, st, effective_source_branch(row)).await;
    (local, from_src)
}

#[derive(Default)]
struct Status {
    branch: Option<String>,
    oid: Option<String>,
    upstream: Option<String>,
    ab: Option<(u64, u64)>,
    dirty: u64,
}

/// `git status --porcelain=v2 --branch`：一次讀到分支、提交、上游的領先落後與改動的檔案數。
async fn status(data: &Path, dir: &Path) -> Option<Status> {
    let raw = read_raw(
        data,
        dir,
        &[
            "status",
            "--porcelain=v2",
            "--branch",
            "-z",
            "--untracked-files=all",
            "--no-renames",
        ],
    )
    .await?;
    let mut status = Status::default();
    for record in raw.split(|byte| *byte == 0).filter(|r| !r.is_empty()) {
        let Some(header) = record.strip_prefix(b"# ") else {
            // 一筆是一個路徑（關閉改名偵測後，每筆都只有一個路徑）。
            status.dirty += 1;
            continue;
        };
        let Some((key, value)) = std::str::from_utf8(header)
            .ok()
            .and_then(|text| text.split_once(' '))
        else {
            continue;
        };
        match key {
            "branch.head" if value != "(detached)" => status.branch = Some(value.into()),
            "branch.oid" if frame::valid_oid(value) => status.oid = Some(value.into()),
            "branch.upstream" => status.upstream = Some(value.into()),
            "branch.ab" => {
                status.ab = value.split_once(' ').and_then(|(ahead, behind)| {
                    Some((
                        ahead.strip_prefix('+')?.parse().ok()?,
                        behind.strip_prefix('-')?.parse().ok()?,
                    ))
                })
            }
            _ => {}
        }
    }
    Some(status)
}

async fn local_status(data: &Path, dir: &Path, source_branch: &str) -> Option<Local> {
    let st = status(data, dir).await?;
    local_status_from_parsed(data, dir, st, source_branch).await
}

async fn local_status_from_parsed(
    data: &Path,
    dir: &Path,
    status: Status,
    source_branch: &str,
) -> Option<Local> {
    let branch = status.branch?;
    let (ahead, behind) = match status.ab {
        // 上游設成同名的 origin/<分支>（取得副本時就是這樣設的）：git 已算好。
        Some(ab) if status.upstream.as_deref() == Some(&format!("origin/{branch}")) => ab,
        _ => {
            let track = Tracking {
                upstream: remote_oid(data, dir, &branch).await,
                local: status.oid,
                branch: branch.clone(),
            };
            if track.upstream.is_none() && track.branch != source_branch {
                return None;
            }
            counts(data, dir, &track).await?
        }
    };
    let unrelated = if ahead > 0 && behind > 0 {
        let local_ref = format!("refs/heads/{branch}");
        let remote_ref = format!("refs/remotes/origin/{branch}");
        is_unrelated(data, dir, &local_ref, &remote_ref).await
    } else {
        false
    };
    Some(Local {
        dirty: status.dirty,
        ahead,
        behind,
        can_fast_forward: behind > 0 && ahead == 0,
        unrelated,
    })
}

/// 目前的分支與它在來源的對應 `origin/<分支>`。
struct Tracking {
    branch: String,
    local: Option<String>,
    upstream: Option<String>,
}

async fn remote_oid(data: &Path, dir: &Path, branch: &str) -> Option<String> {
    read_git(
        data,
        dir,
        &[
            "rev-parse",
            "--verify",
            "--quiet",
            &format!("refs/remotes/origin/{branch}"),
        ],
    )
    .await
    .filter(|oid| frame::valid_oid(oid))
}

/// 本地分支是否來自來源（`push` 與 `presync` 共用）：
/// 1. 與目前有效的來源分支同名（含來源尚無歷史的情況），或存在 `refs/remotes/origin/<本地分支>`；
/// 2. 本地 `.git/config` 已設定追蹤 `origin/<同名>`（`branch.<分支>.remote == "origin"` 且
///    `branch.<分支>.merge == "refs/heads/<分支>"`），涵蓋兩種已無遠端引用的情況：
///    - 空白副本首次取得時來源尚無提交（由 [`configure_empty_clone_branch`] 寫入追蹤設定），之後來源切到別的分支；
///    - 來源已刪除或撤下該分支，且副本執行過 `git fetch --prune` 清除了 `refs/remotes/origin/<分支>`，但副本仍停在該分支
///      （此時開會話前仍回報 `SourceSwitched`／`branch_choice`，推送仍回報 `branch_mismatch`，不因 prune 而誤當成自建分支）。
/// 使用者或 AI 在副本裡自己建立、未設定 `origin/<同名>` 上游的分支仍為 `false`。
async fn branch_from_source(data: &Path, dir: &Path, row: &Replica, local_branch: &str) -> bool {
    if local_branch == effective_source_branch(row)
        || remote_oid(data, dir, local_branch).await.is_some()
    {
        return true;
    }
    let remote_cfg = read_git(
        data,
        dir,
        &[
            "config",
            "--local",
            "--get",
            &format!("branch.{local_branch}.remote"),
        ],
    )
    .await;
    let merge_cfg = read_git(
        data,
        dir,
        &[
            "config",
            "--local",
            "--get",
            &format!("branch.{local_branch}.merge"),
        ],
    )
    .await;
    remote_cfg.as_deref() == Some("origin")
        && merge_cfg.as_deref() == Some(&format!("refs/heads/{local_branch}"))
}

/// 不在分支上，或分支在來源沒有對應時為 None；來源尚無歷史時的來源分支例外（之後第一次推送會建立它）。
async fn tracking(data: &Path, dir: &Path, row: &Replica) -> Option<Tracking> {
    let branch = head_branch(data, dir).await?;
    let upstream = remote_oid(data, dir, &branch).await;
    if upstream.is_none() && branch != effective_source_branch(row) {
        return None;
    }
    let local = read_git(
        data,
        dir,
        &[
            "rev-parse",
            "--verify",
            "--quiet",
            &format!("refs/heads/{branch}"),
        ],
    )
    .await
    .filter(|oid| frame::valid_oid(oid));
    Some(Tracking {
        branch,
        local,
        upstream,
    })
}

async fn count(data: &Path, dir: &Path, rev: &str) -> Option<u64> {
    read_git(data, dir, &["rev-list", "--count", rev, "--"])
        .await?
        .parse()
        .ok()
}

/// 本地分支相對來源領先、落後的提交數。
async fn counts(data: &Path, dir: &Path, track: &Tracking) -> Option<(u64, u64)> {
    match (&track.local, &track.upstream) {
        (Some(local), Some(upstream)) if local == upstream => Some((0, 0)),
        (Some(local), Some(upstream)) => {
            let text = read_git(
                data,
                dir,
                &[
                    "rev-list",
                    "--left-right",
                    "--count",
                    &format!("{local}...{upstream}"),
                    "--",
                ],
            )
            .await?;
            let (ahead, behind) = text.split_once('\t')?;
            Some((ahead.trim().parse().ok()?, behind.trim().parse().ok()?))
        }
        (None, Some(upstream)) => Some((0, count(data, dir, upstream).await?)),
        (Some(local), None) => Some((count(data, dir, local).await?, 0)),
        (None, None) => Some((0, 0)),
    }
}

fn detached(row: &Replica) -> PoolError {
    PoolError::conflict(
        "detached",
        format!(
            "本地副本当前不在与来源同步的分支上，请先切换到 {} 分支",
            effective_source_branch(row)
        ),
    )
}

fn unreadable() -> PoolError {
    PoolError::internal("无法读取本地副本的 Git 状态")
}

/// git 因本地未提交的改動（含未追蹤的檔）拒絕快進時的訊息（`LC_ALL=C.UTF-8`，不會被翻譯）。
fn overwrites_local(stderr: &[u8]) -> bool {
    let text = String::from_utf8_lossy(stderr);
    [
        "would be overwritten",
        "not uptodate",
        "would lose untracked",
        "would be removed by merge",
        "unmerged files",
        "resolve your current index",
    ]
    .iter()
    .any(|sign| text.contains(sign))
}

/// 這次更新改到的檔案數。
async fn changed_files(data: &Path, dir: &Path, from: Option<&str>, to: &str) -> Option<u64> {
    let raw = match from {
        Some(from) => {
            read_raw(
                data,
                dir,
                &[
                    "diff-tree",
                    "-r",
                    "-z",
                    "--no-renames",
                    "--name-only",
                    from,
                    to,
                ],
            )
            .await?
        }
        None => read_raw(data, dir, &["ls-tree", "-r", "-z", "--name-only", to]).await?,
    };
    Some(
        raw.split(|byte| *byte == 0)
            .filter(|r| !r.is_empty())
            .count() as u64,
    )
}

/// 從 git 的覆寫警告訊息取出第一個被忽略的衝突路徑（若衝突檔案屬於 `.gitignore` 或 `.git/info/exclude`）。
async fn ignored_collision_path(data: &Path, dir: &Path, stderr: &[u8]) -> Option<String> {
    let text = String::from_utf8_lossy(stderr);
    for line in text.lines() {
        let Some(candidate) = line.strip_prefix('\t').map(str::trim) else {
            continue;
        };
        if candidate.is_empty() || candidate.chars().any(char::is_control) {
            continue;
        }
        if read_raw(data, dir, &["check-ignore", "-q", "--", candidate])
            .await
            .is_some()
        {
            return Some(candidate.chars().take(160).collect());
        }
    }
    None
}

/// 一鍵更新（`POST /pool/replicas/{id}/update`）：照現有的 fetch 取得來源的最新版本（來源因此快照，這是使用者
/// 主動要的），再 `git merge --ff-only --no-overwrite-ignore`。不 reset、不 stash、不強制 checkout：
/// 本地未提交的改動或被忽略的同名檔與更新重疊時，照 git 的判斷拒絕。
pub(super) async fn update(
    state: &Arc<AppState>,
    id: &str,
) -> Result<(Replica, &'static str, u64), PoolError> {
    let row = get(&state.store, id)?;
    let _guard = lock(&state.store, &row.id).await?;
    let mut row = get(&state.store, id)?;
    refresh_with(state, &mut row, false).await?;
    if row.state == "ready" {
        if let Ok(probe) = probe_source(state, &row.server_id, &row.folder_id).await {
            apply_probe_source(&mut row, &probe);
        }
    }
    let mut row = fetch_checked(state, row, false).await?;
    let (data, dest) = locations(&state.store, &row, false)?;
    let track = tracking(&data, &dest, &row)
        .await
        .ok_or_else(|| detached(&row))?;
    let Some(upstream) = track.upstream.clone() else {
        return Ok((row, "up_to_date", 0));
    };
    let (ahead, behind) = counts(&data, &dest, &track).await.ok_or_else(unreadable)?;
    if behind == 0 {
        return Ok((row, "up_to_date", 0));
    }
    if ahead > 0 {
        if let Some(ref local_oid) = track.local {
            if !has_common_history(&data, &dest, local_oid, &upstream).await? {
                return Err(PoolError::conflict(
                    "unrelated",
                    format!(
                        "来源已重新建立分支 {}，请切换到来源的分支，本地原有的提交会改名保留",
                        track.branch
                    ),
                ));
            }
        }
        return Err(PoolError::conflict(
            "diverged",
            "本地有尚未推送的提交，无法快进到来源的新版本，请在会话中合并后再推送",
        ));
    }
    let files = fast_forward(state, &mut row, &data, &dest, &track, &upstream).await?;
    Ok((row, "updated", files))
}

/// 把本地分支快進到 `upstream`：呼叫端已拿著副本鎖、已 fetch、確認本地沒有提交而單純落後。
/// 不 reset、不 stash、不強制 checkout，並加 `--no-overwrite-ignore` 保護本地被忽略的同名檔。
async fn fast_forward(
    state: &Arc<AppState>,
    row: &mut Replica,
    data: &Path,
    dest: &Path,
    track: &Tracking,
    upstream: &str,
) -> Result<u64, PoolError> {
    #[cfg(windows)]
    {
        let expected_files = validate_windows_tree(data, dest, upstream).await?;
        let dest_check = dest.to_path_buf();
        tokio::task::spawn_blocking(move || {
            crate::system::access::check_windows_short_name_collisions(&dest_check, &expected_files)
        })
        .await
        .map_err(PoolError::internal)?
        .map_err(|msg| PoolError::conflict("invalid_path", msg))?;
    }
    let mut merge = tool(data, dest);
    merge.args([
        "-c",
        "merge.autoStash=false",
        "-c",
        "merge.verifySignatures=false",
        "merge",
        "--ff-only",
        "--no-overwrite-ignore",
        "--no-stat",
        "--quiet",
        upstream,
    ]);
    let result = output(merge, crate::git::cmd::SLOW).await?;
    if !result.status.success() {
        #[cfg(windows)]
        if let Some(err) = long_path_error(&result.stderr) {
            return Err(err);
        }
        if overwrites_local(&result.stderr) {
            if let Some(ignored) = ignored_collision_path(data, dest, &result.stderr).await {
                return Err(PoolError::conflict(
                    "ignored_conflict",
                    format!(
                        "本地被忽略的文件（{ignored}）与来源新增的文件同名，为避免覆盖本地文件，未更新"
                    ),
                ));
            }
            return Err(PoolError::conflict(
                "dirty",
                "本地有未提交的改动与来源的更新冲突，请先提交或撤销后再更新",
            ));
        }
        return Err(PoolError::conflict(
            "git_failed",
            format!("无法更新「{}」的本地副本", row.name),
        ));
    }
    let files = changed_files(data, dest, track.local.as_deref(), upstream)
        .await
        .unwrap_or(0);
    let before = summary(row);
    info(data, dest, row).await;
    let changed = before != summary(row);
    save(state, row, changed)?;
    Ok(files)
}

/// 在已取得的副本開新會話前的同步檢查結果（`POST /pool/replicas/ensure` 的 `presync`、`POST /sessions` 的
/// `poolPresync`）。只在副本乾淨、本地沒有提交、單純落後來源、也沒有別的會話正在用時才快進；其他情況照現有副本開始並說明原因。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub(crate) enum Presync {
    /// 與來源一致。
    UpToDate,
    /// 已快進到來源的最新版本。
    Updated { files: u64 },
    /// 本地有未提交的改動或尚未推送的提交：不動；`behind` 是來源領先的提交數。
    LocalChanges { dirty: u64, ahead: u64, behind: u64 },
    /// 另有會話正在使用這個副本：不在它工作時換檔。
    Busy { behind: u64 },
    /// 本地分支與來源分支不同：不更新，帶兩個分支名。
    #[serde(rename_all = "camelCase")]
    SourceSwitched {
        branch: String,
        source_branch: String,
    },
    /// 來源不在任何分支上（已暫停同步）：不更新。
    SourcePaused,
    /// 連不上來源或檢查失敗：照現有副本開始。
    Offline,
    /// 讀不到副本的狀態或快進失敗：不動。
    Unknown,
}

/// 這個副本裡執行中的會話有幾個（照會話記下的副本或項目判斷；附屬終端不算）；[except] 是發問的那個會話，不算在內。
fn replica_sessions(
    state: &AppState,
    row: &Replica,
    project_id: Option<&str>,
    except: Option<&str>,
) -> u64 {
    state
        .sessions
        .live_runtimes()
        .iter()
        .filter(|runtime| {
            let info = runtime.info.lock().unwrap();
            info.parent.is_none()
                && info.status == "running"
                && except != Some(info.id.as_str())
                && (info.pool_replica_id.as_deref() == Some(row.id.as_str())
                    || project_id.is_some_and(|id| info.project_id == id))
        })
        .count() as u64
}

/// 另有執行中的會話在這個副本裡。
fn replica_in_use(state: &AppState, row: &Replica, project_id: &str) -> bool {
    replica_sessions(state, row, Some(project_id), None) > 0
}

fn probe_source_known(probe: &Result<proxy::Probe, PoolError>) -> bool {
    match probe {
        Ok(proxy::Probe::Known {
            source, branches, ..
        }) => source.sync_state != frame::SyncState::Unknown || !*branches,
        Ok(proxy::Probe::Unsupported) => true,
        Err(_) => false,
    }
}

/// 判斷副本是否屬於「本地分支來自來源、來源未暫停且當次可確認來源已切到別的分支」
/// （`presync` 的 `source_switched` 與 `ensure` 回應的 `branches.switched` 共用同一個判斷）。
/// 使用者在副本自建的分支、本地不在任何分支上、來源暫停或查不到來源時皆為 `false`。
async fn detect_source_switched(
    data: &Path,
    dir: &Path,
    row: &Replica,
    local_branch: Option<&str>,
    source_known: bool,
) -> bool {
    let Some(local_br) = local_branch else {
        return false;
    };
    if !source_known || row.source_paused == Some(true) {
        return false;
    }
    let src_br = effective_source_branch(row);
    local_br != src_br && branch_from_source(data, dir, row, local_br).await
}

/// 開新會話前先問來源有沒有新版本，乾淨且單純落後時快進（呼叫端已拿著副本鎖）。
/// 來源暫停或來源分支與本地分支不同時不 fetch、不更新，直接回報對應狀態，並附帶當次是否確認到來源狀態。
async fn presync_with_source(
    state: &Arc<AppState>,
    row: &mut Replica,
    project_id: &str,
) -> (Option<Presync>, bool) {
    if row.needs_confirmation {
        return (None, false);
    }
    // 背景檢查已經知道連不上：不再等一次逾時。
    if row.state == "disconnected" {
        return (Some(Presync::Offline), false);
    }
    if row.state != "ready" {
        return (None, false);
    }
    let Ok((data, dest)) = usable(&state.store, row, false) else {
        return (None, false);
    };
    let probe = probe_source(state, &row.server_id, &row.folder_id).await;
    let source_known = probe_source_known(&probe);
    if let Ok(ref p) = probe {
        let before_probe = summary(row);
        apply_probe_source(row, p);
        info(&data, &dest, row).await;
        let _ = save(state, row, before_probe != summary(row));
    }
    let Some(local_br) = head_branch(&data, &dest).await else {
        return (Some(Presync::Unknown), source_known);
    };
    if !branch_from_source(&data, &dest, row, &local_br).await {
        // 使用者自己換到了不追蹤來源的分支：那是他自己的選擇，不比對也不提示。
        return (None, source_known);
    }
    if source_known && row.source_paused == Some(true) {
        return (Some(Presync::SourcePaused), true);
    }
    if detect_source_switched(&data, &dest, row, Some(&local_br), source_known).await {
        return (
            Some(Presync::SourceSwitched {
                branch: local_br,
                source_branch: effective_source_branch(row).to_owned(),
            }),
            true,
        );
    }
    let src_br = effective_source_branch(row).to_owned();
    let Some(local) = local_status(&data, &dest, &src_br).await else {
        return (Some(Presync::Unknown), source_known);
    };
    let fresh = match probe {
        Ok(proxy::Probe::Known {
            changed: Some(false),
            head: Some(ref head),
            ..
        }) => remote_oid(&data, &dest, &src_br).await.as_deref() == Some(head.as_str()),
        _ => false,
    };
    if !fresh {
        match fetch_checked(state, row.clone(), false).await {
            Ok(fetched) => *row = fetched,
            Err(_) => return (Some(Presync::Offline), false),
        }
    }
    let Some(track) = tracking(&data, &dest, row).await else {
        return (Some(Presync::Unknown), source_known);
    };
    // 使用者換到了不追蹤來源的分支：那是他自己的選擇，不比對也不提示。
    let Some(upstream) = track.upstream.clone() else {
        return (None, source_known);
    };
    let Some((ahead, behind)) = counts(&data, &dest, &track).await else {
        return (Some(Presync::Unknown), source_known);
    };
    if local.dirty > 0 || ahead > 0 {
        return (
            Some(Presync::LocalChanges {
                dirty: local.dirty,
                ahead,
                behind,
            }),
            source_known,
        );
    }
    if behind == 0 {
        return (Some(Presync::UpToDate), source_known);
    }
    if replica_in_use(state, row, project_id) {
        return (Some(Presync::Busy { behind }), source_known);
    }
    let outcome = match fast_forward(state, row, &data, &dest, &track, &upstream).await {
        Ok(files) => {
            state.pool_flows.replica(&row.id, None, &row.state);
            Presync::Updated { files }
        }
        Err(_) => Presync::Unknown,
    };
    (Some(outcome), source_known)
}

async fn presync(state: &Arc<AppState>, row: &mut Replica, project_id: &str) -> Option<Presync> {
    presync_with_source(state, row, project_id).await.0
}

/// 提交說明：沒給時用「来自「本机名称」的改动」。
fn commit_message(state: &AppState, message: Option<&str>) -> Result<String, PoolError> {
    let text = message.map(|m| m.replace("\r\n", "\n"));
    match text.as_deref().map(str::trim).filter(|m| !m.is_empty()) {
        Some(m) if m.chars().count() > 2000 => Err(PoolError::bad(
            "invalid_request",
            "提交说明不能超过 2000 个字",
        )),
        Some(m) if m.chars().any(|c| c.is_control() && c != '\n' && c != '\t') => {
            Err(PoolError::bad("invalid_request", "提交说明格式有误"))
        }
        Some(m) => Ok(m.to_owned()),
        None => Ok(format!("来自「{}」的改动", super::local_name(state))),
    }
}

/// `git add -A` 再提交。副本裡沒有設定提交者時，只對這一次提交以 `-c` 帶上本機名稱與
/// `pool@<本機 backendId>.invalid`，不寫進任何設定檔。
async fn commit_all(
    state: &AppState,
    data: &Path,
    dir: &Path,
    message: &str,
) -> Result<(), PoolError> {
    let mut add = tool(data, dir);
    add.args(["add", "-A"]);
    if !output(add, crate::git::cmd::SLOW).await?.status.success() {
        return Err(PoolError::conflict("git_failed", "无法暂存本地的改动"));
    }
    let mut commit = tool(data, dir);
    if read_git(data, dir, &["config", "--get", "user.name"])
        .await
        .is_none()
    {
        let name: String = super::local_name(state)
            .chars()
            .filter(|c| !c.is_control())
            .collect();
        commit.arg("-c").arg(format!("user.name={name}"));
    }
    if read_git(data, dir, &["config", "--get", "user.email"])
        .await
        .is_none()
    {
        let backend = state
            .store
            .backend_id()
            .map_err(|_| PoolError::internal("无法读取本机标识"))?;
        commit
            .arg("-c")
            .arg(format!("user.email=pool@{backend}.invalid"));
    }
    commit
        .args([
            "-c",
            "commit.gpgSign=false",
            "commit",
            "--quiet",
            "--no-verify",
        ])
        .arg(format!("--message={message}"));
    if !output(commit, crate::git::cmd::SLOW)
        .await?
        .status
        .success()
    {
        return Err(PoolError::conflict("git_failed", "无法提交本地的改动"));
    }
    Ok(())
}

/// `git push --porcelain` 的結果裡，被 git 在本機拒絕（non-fast-forward、fetch first）的那一行。
fn rejected_as_behind(stdout: &[u8]) -> bool {
    String::from_utf8_lossy(stdout)
        .lines()
        .any(|line| line.starts_with('!') && line.contains("[rejected]"))
}

fn behind() -> PoolError {
    PoolError::conflict(
        "behind",
        "来源有新的版本，本地与来源各有新的提交，请在会话中合并后再推送",
    )
}

/// 推送目前的分支並等 git 結束：這時來源已寫回或停下，結果照本機端點記的 `pool_pushes`。
async fn send(
    state: &AppState,
    row: &Replica,
    data: &Path,
    dir: &Path,
) -> Result<super::pushes::Push, PoolError> {
    let track = tracking(data, dir, row)
        .await
        .ok_or_else(|| detached(row))?;
    let (ahead, _) = counts(data, dir, &track).await.ok_or_else(unreadable)?;
    if ahead == 0 {
        return Err(PoolError::conflict("nothing", "没有可推送的改动"));
    }
    let branch = &track.branch;
    send_ref(
        state,
        row,
        data,
        dir,
        &format!("refs/heads/{branch}"),
        branch,
    )
    .await
}

/// 把 `from`（分支或提交）推送到來源的 `branch`。
async fn send_ref(
    state: &AppState,
    row: &Replica,
    data: &Path,
    dir: &Path,
    from: &str,
    branch: &str,
) -> Result<super::pushes::Push, PoolError> {
    let mut cmd = tool(data, dir);
    cmd.args(["push", "--porcelain", "--no-verify", "origin"])
        .arg(format!("{from}:refs/heads/{branch}"));
    let child = cmd.spawn().map_err(PoolError::internal)?;
    let watch = super::pushes::Watch::new_child(&child);
    let result = tokio::time::timeout(crate::git::cmd::SLOW, child.wait_with_output())
        .await
        .map_err(|_| PoolError::conflict("timeout", "推送超时，请稍后在推送记录中查看结果"))?
        .map_err(PoolError::internal)?;
    let seen = watch.map(|watch| watch.outcome()).unwrap_or_default();
    // git 在本機就拒絕時沒有送出任何資料：那條流只是空推送，紀錄會被刪掉，不必再查。
    if rejected_as_behind(&result.stdout) {
        return Err(behind());
    }
    if let Some(stream) = seen.stream.as_deref() {
        // 寫回衝突、被來源拒絕也算推送完成，結果在這筆紀錄的 state 與 message。
        if let Some(push) = super::pushes::find(&state.store, &row.id, stream)? {
            return Ok(push);
        }
    }
    if let Some((code, message)) = seen.error {
        return Err(PoolError::from_code(&code, message));
    }
    if !result.status.success() {
        return Err(command_error(row, &result, "无法推送到共享文件夹"));
    }
    Err(PoolError::conflict("nothing", "没有可推送的改动"))
}

/// 推送前一次列出的檔案上限：再多的只算數量（`total`）。
const PREVIEW_FILES: usize = 200;

/// 一鍵推送會提交的一個檔：`change` 是相對於目前提交的 added、modified、deleted，或尚未解決衝突的 conflicted。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub(crate) struct ChangedFile {
    pub path: String,
    pub change: &'static str,
}

/// 工作目錄裡 `git add -A` 會收進提交的改動，與核對用的指紋（目前的提交加上每個路徑的狀態；
/// 檔案的增減或改動種類變了，指紋就變）。
#[derive(Debug, Default)]
struct Changes {
    files: Vec<ChangedFile>,
    fingerprint: String,
}

impl Changes {
    fn count(&self, change: &str) -> u64 {
        self.files.iter().filter(|f| f.change == change).count() as u64
    }
}

/// porcelain v2 的一筆（`-z`、關閉改名偵測）分成改動種類與路徑；照 `git add -A` 之後與目前提交相比：
/// 已加入又在工作目錄刪掉的檔不會進提交，不列。
fn classify(record: &[u8]) -> Option<ChangedFile> {
    let (change, path) = match record.first()? {
        b'?' => ("added", record.get(2..)?),
        b'u' => ("conflicted", record.splitn(11, |b| *b == b' ').nth(10)?),
        b'1' => {
            let mut fields = record.splitn(9, |b| *b == b' ');
            let xy = fields.nth(1)?;
            let path = fields.nth(6)?;
            let (x, y) = (*xy.first()?, *xy.get(1)?);
            let change = match (x, y) {
                (b'A', b'D') => return None,
                (b'A', _) => "added",
                (b'D', _) | (_, b'D') => "deleted",
                _ => "modified",
            };
            (change, path)
        }
        _ => return None,
    };
    Some(ChangedFile {
        path: String::from_utf8_lossy(path).into_owned(),
        change,
    })
}

async fn changes(data: &Path, dir: &Path) -> Option<Changes> {
    use sha2::{Digest, Sha256};
    let head = read_git(data, dir, &["rev-parse", "--verify", "HEAD"])
        .await
        .unwrap_or_default();
    let branch = head_branch(data, dir).await.unwrap_or_default();
    let raw = read_raw(
        data,
        dir,
        &[
            "status",
            "--porcelain=v2",
            "-z",
            "--untracked-files=all",
            "--no-renames",
        ],
    )
    .await?;
    let files = raw
        .split(|byte| *byte == 0)
        .filter_map(classify)
        .collect::<Vec<_>>();
    let mut hasher = Sha256::new();
    hasher.update(branch.as_bytes());
    hasher.update([0]);
    hasher.update(head.as_bytes());
    for file in &files {
        hasher.update([0]);
        hasher.update(file.change.as_bytes());
        hasher.update([0]);
        hasher.update(file.path.as_bytes());
    }
    let digest = hasher.finalize();
    let fingerprint = digest[..16].iter().map(|b| format!("{b:02x}")).collect();
    Some(Changes { files, fingerprint })
}

/// 推送前要提交與推送的內容（`POST /pool/replicas/{id}/push-preview`）。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct PushPreview {
    /// 最多 [PREVIEW_FILES] 個，照路徑排序。
    pub files: Vec<ChangedFile>,
    pub total: u64,
    pub added: u64,
    pub modified: u64,
    pub deleted: u64,
    pub conflicted: u64,
    /// 已經提交、還沒推送的提交數。
    pub ahead: u64,
    /// 同一個副本裡另有幾個執行中的會話（它們未提交的改動也會一起提交）。
    pub other_sessions: u64,
    /// 推送時帶回來（`expect`）：改動變了就不推送，請使用者重新確認。
    pub fingerprint: String,
    /// 可以帶 `path` 逐個檔案查看差異（[`push_diff`]）；舊版沒有這一欄。
    pub diffs: bool,
}

/// 列出一鍵推送會提交的檔案，不改任何東西、不連來源。[session] 是發問的會話，不算進 `otherSessions`。
pub(super) async fn push_preview(
    state: &Arc<AppState>,
    id: &str,
    session: Option<&str>,
) -> Result<PushPreview, PoolError> {
    let row = get(&state.store, id)?;
    let (data, dest) = usable(&state.store, &offline_usable(&row), false)?;
    let track = tracking(&data, &dest, &row)
        .await
        .ok_or_else(|| detached(&row))?;
    let changes = changes(&data, &dest).await.ok_or_else(unreadable)?;
    let ahead = if track.upstream.is_some() {
        counts(&data, &dest, &track)
            .await
            .map_or(0, |(ahead, _)| ahead)
    } else {
        0
    };
    let project = replica_project(&state.store, &row.path)?;
    let mut files = changes.files.clone();
    files.sort_by(|a, b| a.path.cmp(&b.path));
    let total = files.len() as u64;
    files.truncate(PREVIEW_FILES);
    Ok(PushPreview {
        total,
        added: changes.count("added"),
        modified: changes.count("modified"),
        deleted: changes.count("deleted"),
        conflicted: changes.count("conflicted"),
        files,
        ahead,
        other_sessions: replica_sessions(
            state,
            &row,
            project.as_ref().map(|p| p.id.as_str()),
            session,
        ),
        fingerprint: changes.fingerprint,
        diffs: true,
    })
}

/// 推送前查看一個檔案的差異（`push-preview` 帶 `path`）：目前的提交（−）對上工作目錄（＋），不改任何東西。只給改動清單裡
/// 的檔案；已不在清單裡時回 `changed`。
pub(super) async fn push_diff(
    state: &Arc<AppState>,
    id: &str,
    path: &str,
) -> Result<super::compare::FileDiff, PoolError> {
    use super::compare::{FileDiff, FILE_LIMIT};
    let row = get(&state.store, id)?;
    let (data, dest) = usable(&state.store, &offline_usable(&row), false)?;
    let changes = changes(&data, &dest).await.ok_or_else(unreadable)?;
    let file = changes
        .files
        .iter()
        .find(|file| file.path == path)
        .ok_or_else(|| PoolError::conflict("changed", "此文件的改动已有变化，请重新确认"))?;
    let on_disk = fs::symlink_metadata(dest.join(path)).ok();
    let committed = read_git(
        &data,
        &dest,
        &["cat-file", "-s", &format!("HEAD:{}", file.path)],
    )
    .await
    .and_then(|size| size.parse::<u64>().ok());
    if on_disk.as_ref().map_or(0, |meta| meta.len()) > FILE_LIMIT
        || committed.unwrap_or(0) > FILE_LIMIT
    {
        return Ok(FileDiff::note(path, "too_large"));
    }
    const PLAIN: [&str; 5] = [
        "diff",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "--no-renames",
    ];
    let mut cmd = tool(&data, &dest);
    if file.change == "added" && !tracked(&data, &dest, path).await {
        cmd.args(PLAIN)
            .args(["--no-index", "--", "/dev/null", path]);
    } else {
        cmd.args(PLAIN)
            .args(["HEAD", "--", &format!(":(top,literal){path}")]);
    }
    let result = output(cmd, Duration::from_secs(5)).await?;
    // --no-index 有差異時結束碼是 1。
    if !matches!(result.status.code(), Some(0 | 1)) {
        return Err(unreadable());
    }
    Ok(FileDiff::from_git(path, &result.stdout))
}

/// 檔案已在索引裡（`git add` 過或原本就有）。
async fn tracked(data: &Path, dir: &Path, path: &str) -> bool {
    read_raw(
        data,
        dir,
        &["ls-files", "-z", "--", &format!(":(top,literal){path}")],
    )
    .await
    .is_some_and(|found| !found.is_empty())
}

/// 一鍵推送（`POST /pool/replicas/{id}/push`）：有未提交的改動時先 `git add -A` 再提交，接著推送到
/// `origin <分支>`。剛做的提交不論推送的結果都保留。[expect] 是推送前列出改動時的指紋：改動變了就不推送，
/// 回 409 `changed` 請使用者重新確認；有尚未解決衝突的檔時一律不提交（`conflicted`）。
/// [queue]：連不上來源時照樣提交，記下來等來源恢復連線再推送（[`deliver`]）。
pub(super) async fn push(
    state: &Arc<AppState>,
    id: &str,
    message: Option<&str>,
    expect: Option<&str>,
    queue: bool,
) -> Result<(Replica, bool, Pushed), PoolError> {
    let message = commit_message(state, message)?;
    let row = get(&state.store, id)?;
    let _guard = lock(&state.store, &row.id).await?;
    let mut row = get(&state.store, id)?;
    if let Err(err) = refresh_with(state, &mut row, false).await {
        if !queue || row.state != "disconnected" {
            return Err(err);
        }
        return enqueue(state, row, &message, expect).await;
    }
    let (data, dest) = usable(&state.store, &row, false)?;
    let local_branch = head_branch(&data, &dest)
        .await
        .ok_or_else(|| detached(&row))?;
    source_on_branch(state, &mut row, &data, &dest, &local_branch).await?;
    let committed = check_changes(&data, &dest, &row, expect).await?;
    let result = async {
        if committed {
            commit_all(state, &data, &dest, &message).await?;
        }
        send(state, &row, &data, &dest).await
    }
    .await;
    // 副本的分支與提交照實更新（提交保留，推送被拒時 `local.ahead` 會反映出來）。
    let before = summary(&row);
    info(&data, &dest, &mut row).await;
    let mut changed = before != summary(&row);
    if result.is_ok() {
        // 這次推送已包含先前記下的提交。
        changed |= super::queued::clear(&state.store, &row.id)?;
    }
    save(state, &row, changed)?;
    Ok((row, committed, Pushed::Sent(Box::new(result?))))
}

/// 「推送」的結果：已送出（寫回的結果在紀錄裡），或記下等來源恢復連線。
pub(super) enum Pushed {
    Sent(Box<super::pushes::Push>),
    Queued(super::queued::Queued),
}

/// 已知來源暫停或來源分支與 `branch` 不同時，先以 `/check` 確認；`branch` 不是來自來源（`origin/<branch>` 不存在）時回
/// `detached`，確實是來源切換分支才回 `branch_mismatch`。
async fn source_on_branch(
    state: &Arc<AppState>,
    row: &mut Replica,
    data: &Path,
    dest: &Path,
    branch: &str,
) -> Result<(), PoolError> {
    if row.source_paused != Some(true) && effective_source_branch(row) == branch {
        return Ok(());
    }
    let probe = probe_source(state, &row.server_id, &row.folder_id).await?;
    let before_probe = summary(row);
    apply_probe_source(row, &probe);
    info(data, dest, row).await;
    save(state, row, before_probe != summary(row))?;
    if !branch_from_source(data, dest, row, branch).await {
        return Err(detached(row));
    }
    if row.source_paused == Some(true) {
        return Err(source_paused_error(row));
    }
    let src_branch = effective_source_branch(row);
    if src_branch != branch {
        return Err(PoolError::conflict(
            frame::codes::BRANCH_MISMATCH,
            format!(
                "「{}」当前在 {}，请先在「{}」切换回 {}",
                row.server_name, src_branch, row.server_name, branch
            ),
        ));
    }
    Ok(())
}

/// 推送前核對工作目錄；回傳有沒有要提交的改動。
async fn check_changes(
    data: &Path,
    dest: &Path,
    row: &Replica,
    expect: Option<&str>,
) -> Result<bool, PoolError> {
    tracking(data, dest, row)
        .await
        .ok_or_else(|| detached(row))?;
    let changes = changes(data, dest).await.ok_or_else(unreadable)?;
    if changes.count("conflicted") > 0 {
        return Err(PoolError::conflict(
            "conflicted",
            "有尚未解决冲突的文件，请先在会话中解决后再推送",
        ));
    }
    if expect.is_some_and(|expect| expect != changes.fingerprint) {
        return Err(PoolError::conflict(
            "changed",
            "要提交的改动在确认后有变化，请重新确认后再推送",
        ));
    }
    Ok(status(data, dest).await.ok_or_else(unreadable)?.dirty > 0)
}

/// 只動本地的步驟（列出改動、提交）連不上來源時照樣能做；其他狀態照舊檢查。
fn offline_usable(row: &Replica) -> Replica {
    let mut row = row.clone();
    if row.state == "disconnected" {
        row.state = "ready".into();
    }
    row
}

/// 連不上來源時的「推送」：照平常提交，記下這個提交。來源的分支與暫停要等連上才核對。
async fn enqueue(
    state: &Arc<AppState>,
    mut row: Replica,
    message: &str,
    expect: Option<&str>,
) -> Result<(Replica, bool, Pushed), PoolError> {
    let (data, dest) = usable(&state.store, &offline_usable(&row), false)?;
    let committed = check_changes(&data, &dest, &row, expect).await?;
    if committed {
        commit_all(state, &data, &dest, message).await?;
    }
    let track = tracking(&data, &dest, &row)
        .await
        .ok_or_else(|| detached(&row))?;
    let (ahead, _) = counts(&data, &dest, &track).await.ok_or_else(unreadable)?;
    let commit = track.local.filter(|_| ahead > 0);
    info(&data, &dest, &mut row).await;
    let Some(commit) = commit else {
        save(state, &row, true)?;
        return Err(PoolError::conflict("nothing", "没有可推送的改动"));
    };
    let queued = super::queued::put(&state.store, &row.id, &commit, &track.branch)?;
    save(state, &row, true)?;
    Ok((row, committed, Pushed::Queued(queued)))
}

/// 自動推送的背景工作的鍵；正在推送時不能取消。
fn deliver_key(id: &str) -> String {
    format!("push:{id}")
}

/// 取消等待中的推送，或關掉沒推成的原因；提交留在副本裡。
pub(super) fn cancel_queued(state: &AppState, id: &str) -> Result<(), PoolError> {
    let row = get(&state.store, id)?;
    if state.pool_flows.jobs.running(&deliver_key(id)) {
        return Err(PoolError::busy());
    }
    if super::queued::clear(&state.store, id)? {
        state.pool_flows.replica(id, None, &row.state);
    }
    Ok(())
}

/// 來源恢復連線：把記下的提交推送出去，並通知結果。還是連不上、來源忙碌時留著下次再試；其他原因停下並寫明。
async fn deliver(state: &Arc<AppState>, id: &str) -> Result<(), PoolError> {
    use super::{notices, queued};
    let _guard = lock(&state.store, id).await?;
    let mut row = get(&state.store, id)?;
    let Some(waiting) = queued::waiting(&state.store, id) else {
        return Ok(());
    };
    let result = async {
        let (data, dest) = usable(&state.store, &row, false)?;
        let contains = |target: String| {
            let commit = waiting.commit.clone();
            let mut cmd = tool(&data, &dest);
            cmd.args(["merge-base", "--is-ancestor", &commit, &target]);
            async move {
                output(cmd, Duration::from_secs(5))
                    .await
                    .is_ok_and(|out| out.status.success())
            }
        };
        let branch = &waiting.branch;
        // CLI 或使用者已經自己推送過。
        if contains(format!("refs/remotes/origin/{branch}")).await {
            return Ok(None);
        }
        // 提交被改寫或撤掉：使用者已經不要這一版，不替他推送。
        if !contains(format!("refs/heads/{branch}")).await {
            return Err(PoolError::conflict(
                "changed",
                "等待期间本地的提交有变化，请重新推送",
            ));
        }
        source_on_branch(state, &mut row, &data, &dest, branch).await?;
        let sent = send_ref(state, &row, &data, &dest, &waiting.commit, branch).await;
        info(&data, &dest, &mut row).await;
        sent.map(Some)
    }
    .await;
    match &result {
        Err(err)
            if matches!(
                err.code,
                "server_disconnected" | "server_unreachable" | "busy" | "confirm_required"
            ) =>
        {
            return Ok(());
        }
        // 逾時的推送已在推送紀錄裡，之後核對結果。
        Err(err) if err.code != "timeout" => {
            queued::fail(&state.store, id, &err.message)?;
            notices::undelivered(state, &row, &err.message);
        }
        _ => {
            queued::clear(&state.store, id)?;
        }
    }
    if let Ok(Some(push)) = &result {
        notices::delivered(state, &row, push);
    }
    save(state, &row, true)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SwitchRequest {
    pub branch: String,
    #[serde(default)]
    pub session: Option<String>,
}

pub(super) struct SwitchOutcome {
    pub result: &'static str,
    pub files: u64,
    pub note: Option<&'static str>,
    pub archived_branch: Option<String>,
    pub archived_commits: Vec<ArchivedCommit>,
    pub archived_total: Option<u64>,
    pub reason: Option<String>,
}

impl SwitchOutcome {
    pub(super) fn to_value(&self) -> serde_json::Value {
        let mut out = serde_json::json!({
            "result": self.result,
            "files": self.files,
            "note": self.note,
        });
        if let Some(ref archived) = self.archived_branch {
            out["archivedBranch"] = serde_json::json!(archived);
        }
        if !self.archived_commits.is_empty() {
            out["archivedCommits"] = serde_json::json!(self.archived_commits);
        }
        if let Some(total) = self.archived_total {
            out["archivedTotal"] = serde_json::json!(total);
        }
        if let Some(ref reason) = self.reason {
            out["reason"] = serde_json::json!(reason);
        }
        out
    }
}

async fn validate_switch_branch(
    data: &Path,
    dir: &Path,
    branch: &str,
) -> Result<String, PoolError> {
    if branch.trim().is_empty() {
        return Err(PoolError::bad("invalid_request", "请输入分支名称"));
    }
    if !plausible_branch_name(branch) {
        return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
    }
    let mut check = tool(data, dir);
    check.args(["check-ref-format", "--branch"]).arg(branch);
    let out = output(check, Duration::from_secs(5)).await?;
    let echoed = String::from_utf8_lossy(&out.stdout);
    if !out.status.success() || echoed.trim() != branch {
        return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
    }
    let mut full = tool(data, dir);
    full.arg("check-ref-format")
        .arg(format!("refs/heads/{branch}"));
    if !output(full, Duration::from_secs(5)).await?.status.success() {
        return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
    }
    Ok(branch.to_owned())
}

async fn check_unfinished_git_operation(data: &Path, dir: &Path) -> Result<(), PoolError> {
    for (marker, is_dir, label) in [
        ("rebase-merge", true, "变基（rebase）"),
        ("rebase-apply", true, "变基（rebase）"),
        ("MERGE_HEAD", false, "合并（merge）"),
        ("CHERRY_PICK_HEAD", false, "拣选（cherry-pick）"),
        ("REVERT_HEAD", false, "还原（revert）"),
        ("BISECT_LOG", false, "二分查找（bisect）"),
    ] {
        let resolved = read_git(data, dir, &["rev-parse", "--git-path", marker])
            .await
            .map(|p| {
                let pb = PathBuf::from(p);
                if pb.is_absolute() {
                    pb
                } else {
                    dir.join(pb)
                }
            })
            .unwrap_or_else(|| dir.join(".git").join(marker));
        let active = if is_dir {
            resolved.is_dir()
        } else {
            resolved.is_file()
        };
        if active {
            return Err(PoolError::conflict(
                "operation_in_progress",
                format!("本地副本有尚未完成的{label}，请先完成或中止后再切换分支"),
            ));
        }
    }
    Ok(())
}

fn path_inside_replica(candidate: &Path, dest_canon: &Path, replica_path: &str) -> bool {
    #[cfg(windows)]
    {
        let cand_str = candidate.to_string_lossy();
        if crate::winpath::starts_with(&cand_str, replica_path)
            || crate::winpath::starts_with(&cand_str, &dest_canon.to_string_lossy())
        {
            return true;
        }
        canonical_plain(candidate).is_ok_and(|c| {
            crate::winpath::starts_with(&c.to_string_lossy(), &dest_canon.to_string_lossy())
        })
    }
    #[cfg(not(windows))]
    {
        candidate.starts_with(replica_path)
            || candidate.starts_with(dest_canon)
            || canonical_plain(candidate).is_ok_and(|c| c.starts_with(dest_canon))
    }
}

fn replica_running_runtimes(
    state: &AppState,
    row: &Replica,
    dest: &Path,
) -> Result<Vec<(Arc<crate::sessions::Runtime>, crate::storage::SessionInfo)>, PoolError> {
    let dest_canon = canonical_plain(dest).unwrap_or_else(|_| dest.to_path_buf());
    let project = replica_project(&state.store, &row.path)?;
    let projects = state.store.projects().unwrap_or_default();
    let runtimes = state.sessions.live_runtimes();

    let session_touches =
        |info: &crate::storage::SessionInfo, pending_dir: Option<&Path>| -> bool {
            info.pool_replica_id.as_deref() == Some(row.id.as_str())
                || project.as_ref().is_some_and(|p| info.project_id == p.id)
                || crate::worktree::cli_dir(info, &projects)
                    .is_some_and(|d| path_inside_replica(Path::new(&d), &dest_canon, &row.path))
                || state
                    .sessions
                    .work_dir(&info.id)
                    .ok()
                    .flatten()
                    .is_some_and(|d| path_inside_replica(&d, &dest_canon, &row.path))
                || pending_dir.is_some_and(|d| path_inside_replica(d, &dest_canon, &row.path))
        };

    let mut matched = Vec::new();
    for runtime in &runtimes {
        let info = runtime.info.lock().unwrap().clone();
        if info.status != "running" {
            continue;
        }
        let pending_dir = runtime.reconnect.lock().unwrap().directory.clone();
        let mut touches = session_touches(&info, pending_dir.as_deref());
        if !touches {
            if let Some(ref parent_id) = info.parent {
                if let Some(parent_rt) = runtimes
                    .iter()
                    .find(|rt| rt.info.lock().unwrap().id == *parent_id)
                {
                    let parent_info = parent_rt.info.lock().unwrap().clone();
                    let parent_pending = parent_rt.reconnect.lock().unwrap().directory.clone();
                    touches = session_touches(&parent_info, parent_pending.as_deref());
                } else if let Ok(parent_info) = state.store.session(parent_id) {
                    touches = session_touches(&parent_info, None);
                }
            }
        }
        if touches {
            matched.push((Arc::clone(runtime), info));
        }
    }
    Ok(matched)
}

fn count_active_replica_sessions(
    state: &AppState,
    row: &Replica,
    dest: &Path,
) -> Result<u64, PoolError> {
    Ok(replica_running_runtimes(state, row, dest)?.len() as u64)
}

fn check_no_blocking_sessions(
    state: &AppState,
    row: &Replica,
    dest: &Path,
    asking_session: Option<&str>,
) -> Result<(), PoolError> {
    for (runtime, info) in replica_running_runtimes(state, row, dest)? {
        // 發問的會話只有在不是附屬終端、且 AI 確定處於閒置（沿用 input_state == Idle 且無傳送中／排隊訊息）時才豁免。
        if asking_session == Some(info.id.as_str())
            && info.parent.is_none()
            && crate::queue::input_state(&state.sessions, &runtime) == crate::queue::CliState::Idle
            && runtime.sending.load(std::sync::atomic::Ordering::Relaxed) == 0
            && runtime.queue.lock().unwrap().is_empty()
        {
            continue;
        }
        let message = if info.parent.is_some() {
            "本地副本有正在运行的附属终端，请先关闭后再切换分支"
        } else if asking_session == Some(info.id.as_str()) {
            "当前会话正在运行或等待处理，请等待完成后再切换分支"
        } else {
            "本地副本有其他正在运行的会话，请先结束或等待完成后再切换分支"
        };
        return Err(PoolError::conflict("busy_session", message));
    }
    Ok(())
}

async fn list_local_branches(data: &Path, dir: &Path) -> Vec<(String, Option<String>)> {
    let Some(raw) = read_raw(
        data,
        dir,
        &[
            "for-each-ref",
            "--format=%(refname:lstrip=2)%00%(worktreepath)",
            "refs/heads",
        ],
    )
    .await
    else {
        return Vec::new();
    };
    let text = String::from_utf8_lossy(&raw);
    text.lines()
        .filter_map(|line| {
            let (name, wt) = line.split_once('\0')?;
            if name.is_empty() {
                return None;
            }
            Some((name.to_owned(), (!wt.is_empty()).then(|| wt.to_owned())))
        })
        .collect()
}

async fn check_not_in_other_worktree(
    data: &Path,
    dest: &Path,
    target: &str,
) -> Result<(), PoolError> {
    let dest_canon = canonical_plain(dest).unwrap_or_else(|_| dest.to_path_buf());
    for (name, wt) in list_local_branches(data, dest).await {
        if name != target {
            continue;
        }
        if let Some(wt_path) = wt {
            #[cfg(windows)]
            let same = canonical_plain(Path::new(&wt_path))
                .map(|p| {
                    crate::winpath::comparison_key(&p.to_string_lossy())
                        == crate::winpath::comparison_key(&dest_canon.to_string_lossy())
                })
                .unwrap_or_else(|_| {
                    crate::winpath::comparison_key(&wt_path)
                        == crate::winpath::comparison_key(&dest.to_string_lossy())
                });
            #[cfg(not(windows))]
            let same = canonical_plain(Path::new(&wt_path))
                .map(|p| p == dest_canon)
                .unwrap_or_else(|_| Path::new(&wt_path) == dest);
            if !same {
                return Err(PoolError::conflict(
                    "worktree_in_use",
                    format!("分支 {target} 已在另一个工作树中使用，无法切换"),
                ));
            }
        }
    }
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RenameIntent {
    replica_id: String,
    from: String,
    to: String,
}

fn rename_intent_path(parent: &Path, replica_id: &str) -> PathBuf {
    parent.join(format!(".rename-{replica_id}.json"))
}

fn save_rename_intent(parent: &Path, intent: &RenameIntent) -> Result<(), PoolError> {
    let bytes = serde_json::to_vec_pretty(intent)
        .map_err(|e| PoolError::internal(format!("序列化副本改名记录失败：{e}")))?;
    shadow::write_file_atomic(
        &rename_intent_path(parent, &intent.replica_id),
        &bytes,
        0o600,
    )
}

#[cfg(test)]
static RENAME_INTERRUPT_AFTER_MOVE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[cfg(test)]
fn take_rename_interrupt_after_move() -> bool {
    RENAME_INTERRUPT_AFTER_MOVE.swap(false, std::sync::atomic::Ordering::SeqCst)
}

/// 判斷副本是否停在「本地 `main` 已以 `git branch -m` 改名為 `cur`，但尚未完成 `--set-upstream-to=origin/<cur>`」的中間態：
/// 同時認 `.rename-<id>.json` 意圖檔與磁碟上 `git branch -m main <cur>` 留下的設定（`branch.<cur>.remote == "origin"` 且
/// `branch.<cur>.merge == "refs/heads/main"`，而 `origin/main` 已撤下、`origin/<cur>` 已存在）。
async fn is_interrupted_main_rename(
    data: &Path,
    parent: &Path,
    replica_id: &str,
    dest: &Path,
    cur: &str,
) -> bool {
    if cur == "main" {
        return false;
    }
    let intent_matches = fs::read(rename_intent_path(parent, replica_id))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<RenameIntent>(&bytes).ok())
        .is_some_and(|intent| intent.replica_id == replica_id && intent.to == cur);
    if intent_matches {
        return true;
    }
    let configured_upstream = read_git(
        data,
        dest,
        &[
            "for-each-ref",
            "--format=%(upstream:short)",
            &format!("refs/heads/{cur}"),
        ],
    )
    .await;
    if configured_upstream.as_deref() == Some(&format!("origin/{cur}")) {
        return false;
    }
    let remote_cfg = read_git(
        data,
        dest,
        &[
            "config",
            "--local",
            "--get",
            &format!("branch.{cur}.remote"),
        ],
    )
    .await;
    let merge_cfg = read_git(
        data,
        dest,
        &["config", "--local", "--get", &format!("branch.{cur}.merge")],
    )
    .await;
    remote_cfg.as_deref() == Some("origin")
        && merge_cfg.as_deref() == Some("refs/heads/main")
        && remote_oid(data, dest, "main").await.is_none()
        && remote_oid(data, dest, cur).await.is_some()
}

async fn settle_pending_branch_rename(
    state: &AppState,
    data: &Path,
    parent: &Path,
    row: &mut Replica,
    dest: &Path,
) -> Result<bool, PoolError> {
    let intent_file = rename_intent_path(parent, &row.id);
    let Some(cur) = head_branch(data, dest).await else {
        return Ok(false);
    };
    if cur == "main" {
        if intent_file.exists() {
            let _ = fs::remove_file(&intent_file);
        }
        return Ok(false);
    }
    if !is_interrupted_main_rename(data, parent, &row.id, dest, &cur).await {
        return Ok(false);
    }
    let configured_upstream = read_git(
        data,
        dest,
        &[
            "for-each-ref",
            "--format=%(upstream:short)",
            &format!("refs/heads/{cur}"),
        ],
    )
    .await;
    let expected_upstream = format!("origin/{cur}");
    if configured_upstream.as_deref() != Some(expected_upstream.as_str()) {
        if remote_oid(data, dest, &cur).await.is_none() {
            return Ok(false);
        }
        let mut track_cmd = tool(data, dest);
        track_cmd
            .arg("branch")
            .arg(format!("--set-upstream-to=refs/remotes/origin/{cur}"))
            .arg("--")
            .arg(&cur);
        let track_out = output(track_cmd, Duration::from_secs(15)).await?;
        if !track_out.status.success() {
            return Err(classify_switch_failure(data, dest, &cur, &track_out).await);
        }
    }
    let _ = fs::remove_file(&intent_file);
    info(data, dest, row).await;
    let _ = save(state, row, false);
    Ok(true)
}

/// 精確查詢完整引用（如 `refs/remotes/origin/main` 或 `refs/heads/<X>`）：
/// `git for-each-ref` 退出非 0 或逾時一律傳回 `Err`，避免查詢失敗時誤判為引用不存在或已撤下。
async fn exact_ref_oid(
    data: &Path,
    dest: &Path,
    full_ref: &str,
) -> Result<Option<String>, PoolError> {
    let mut cmd = tool(data, dest);
    cmd.args(["for-each-ref", "--format=%(refname)%00%(objectname)"])
        .arg(full_ref);
    let out = output(cmd, Duration::from_secs(10)).await?;
    if !out.status.success() {
        return Err(unreadable());
    }
    let text = String::from_utf8(out.stdout).map_err(|_| unreadable())?;
    for line in text.lines() {
        let Some((name, oid)) = line.split_once('\0') else {
            continue;
        };
        if name == full_ref {
            if !frame::valid_oid(oid) {
                return Err(unreadable());
            }
            return Ok(Some(oid.to_owned()));
        }
    }
    Ok(None)
}

async fn list_local_branches_strict(
    data: &Path,
    dir: &Path,
) -> Result<Vec<(String, Option<String>)>, PoolError> {
    let mut cmd = tool(data, dir);
    cmd.args([
        "for-each-ref",
        "--format=%(refname:lstrip=2)%00%(worktreepath)",
        "refs/heads",
    ]);
    let out = output(cmd, Duration::from_secs(10)).await?;
    if !out.status.success() {
        return Err(unreadable());
    }
    let text = String::from_utf8_lossy(&out.stdout);
    Ok(text
        .lines()
        .filter_map(|line| {
            let (name, wt) = line.split_once('\0')?;
            if name.is_empty() {
                return None;
            }
            Some((name.to_owned(), (!wt.is_empty()).then(|| wt.to_owned())))
        })
        .collect())
}

async fn check_no_branch_path_conflict_except(
    data: &Path,
    dest: &Path,
    target: &str,
    ignored_existing: Option<&str>,
) -> Result<(), PoolError> {
    let target_prefix = format!("{target}/");
    for (existing, _) in list_local_branches_strict(data, dest).await? {
        if existing == target || ignored_existing == Some(existing.as_str()) {
            continue;
        }
        if existing.starts_with(&target_prefix) || target.starts_with(&format!("{existing}/")) {
            return Err(PoolError::conflict(
                "branch_conflict",
                format!("本地分支名称冲突：本地已有分支「{existing}」，无法创建「{target}」"),
            ));
        }
    }
    Ok(())
}

async fn check_no_branch_path_conflict(
    data: &Path,
    dest: &Path,
    target: &str,
) -> Result<(), PoolError> {
    check_no_branch_path_conflict_except(data, dest, target, None).await
}

/// 檢查是否同時滿足「本地 `main` 加入 Git 後改名為 X」的四個條件：
/// 1. 本地在 `main`（且 `target != "main"`）；
/// 2. `origin/main` 已撤下；
/// 3. `main` 與 `origin/<target>` 有共同祖先；
/// 4. 本地沒有 `<target>`。
/// 任一查詢失敗即傳回 `Err`，絕不改名。
async fn should_rename_local_main_to_target(
    data: &Path,
    dest: &Path,
    current_branch: &str,
    target: &str,
) -> Result<Option<(String, String)>, PoolError> {
    if current_branch != "main" || target == "main" {
        return Ok(None);
    }
    if exact_ref_oid(data, dest, "refs/remotes/origin/main")
        .await?
        .is_some()
    {
        return Ok(None);
    }
    if exact_ref_oid(data, dest, &format!("refs/heads/{target}"))
        .await?
        .is_some()
    {
        return Ok(None);
    }
    let Some(main_oid) = exact_ref_oid(data, dest, "refs/heads/main").await? else {
        return Ok(None);
    };
    let Some(remote_target_oid) =
        exact_ref_oid(data, dest, &format!("refs/remotes/origin/{target}")).await?
    else {
        return Ok(None);
    };
    if !has_common_history(data, dest, &main_oid, &remote_target_oid).await? {
        return Ok(None);
    }
    Ok(Some((main_oid, remote_target_oid)))
}

async fn classify_switch_failure(
    data: &Path,
    dest: &Path,
    target: &str,
    out: &std::process::Output,
) -> PoolError {
    #[cfg(windows)]
    if let Some(err) = long_path_error(&out.stderr) {
        return err;
    }
    let stderr = String::from_utf8_lossy(&out.stderr);
    if stderr.contains("cannot lock ref") || stderr.contains("exists; cannot create") {
        return PoolError::conflict(
            "branch_conflict",
            format!("本地分支名称冲突：无法创建或切换到分支「{target}」"),
        );
    }
    if stderr.contains("cannot set up tracking information") {
        return PoolError::conflict(
            "tracking_failed",
            format!("无法为分支 {target} 设置上游追踪：remote.origin.fetch 已被修改，未包含该分支"),
        );
    }
    if stderr.contains("is already used by worktree")
        || stderr.contains("is already checked out at")
    {
        return PoolError::conflict(
            "worktree_in_use",
            format!("分支 {target} 已在另一个工作树中使用，无法切换"),
        );
    }
    if overwrites_local(&out.stderr) {
        if let Some(ignored) = ignored_collision_path(data, dest, &out.stderr).await {
            return PoolError::conflict(
                "ignored_conflict",
                format!(
                    "本地被忽略的文件（{ignored}）与分支 {target} 中的文件同名，为避免覆盖本地文件，未切换分支"
                ),
            );
        }
        return PoolError::conflict(
            "dirty",
            "本地有未提交或被忽略的文件与目标分支冲突，为避免覆盖本地文件，未切换分支",
        );
    }
    PoolError::conflict("git_failed", format!("无法切换到分支 {target}"))
}

/// 只有明確查到無共同歷史（`git merge-base` 退出碼 1）才回 true；逾時或讀取失敗時一律為 false，
/// 避免畫面誤報「來源已重新建立分支」（實際更新或切換時仍會再次檢查）。
async fn is_unrelated(data: &Path, dir: &Path, local_ref: &str, remote_ref: &str) -> bool {
    has_common_history(data, dir, local_ref, remote_ref)
        .await
        .map(|common| !common)
        .unwrap_or(false)
}

async fn has_common_history(
    data: &Path,
    dest: &Path,
    local_oid: &str,
    remote_oid: &str,
) -> Result<bool, PoolError> {
    if local_oid == remote_oid {
        return Ok(true);
    }
    let mut mb = tool(data, dest);
    mb.args(["merge-base", local_oid, remote_oid]);
    let out = output(mb, Duration::from_secs(10)).await?;
    match out.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err(unreadable()),
    }
}

async fn pick_archived_branch_name(
    data: &Path,
    dest: &Path,
    branch: &str,
) -> Result<String, PoolError> {
    let existing: std::collections::HashSet<String> = list_local_branches(data, dest)
        .await
        .into_iter()
        .map(|(n, _)| n)
        .collect();
    let base_sec = now() / 1000;
    for offset in 0..64u64 {
        let candidate = if offset == 0 {
            format!("{branch}-old-{base_sec}")
        } else {
            format!("{branch}-old-{}-{offset}", base_sec)
        };
        if !existing.contains(&candidate) {
            return Ok(candidate);
        }
    }
    Err(PoolError::busy())
}

async fn restore_previous_upstream(data: &Path, dest: &Path, target: &str, previous: Option<&str>) {
    let mut cmd = tool(data, dest);
    if let Some(prev) = previous {
        cmd.arg("branch")
            .arg(format!("--set-upstream-to={prev}"))
            .arg("--")
            .arg(target);
    } else {
        cmd.args(["branch", "--unset-upstream", "--"]).arg(target);
    }
    let _ = output(cmd, Duration::from_secs(10)).await;
}

/// 先以 `git branch --track` 建立追蹤引用（不觸碰工作樹與索引；若 `remote.origin.fetch` 自訂導致無法追蹤，
/// 會在此步直接拒絕且工作樹零改動），再以 `git switch --no-overwrite-ignore` 切換工作樹；若切換被擋下則刪除剛建立的新引用。
async fn create_and_switch_tracked_branch(
    data: &Path,
    dest: &Path,
    target: &str,
) -> Result<(), PoolError> {
    let target_ref = format!("refs/heads/{target}");
    let head_sym = read_git(data, dest, &["symbolic-ref", "--quiet", "HEAD"]).await;
    let existing_target = read_git(
        data,
        dest,
        &["rev-parse", "--verify", "--quiet", &target_ref],
    )
    .await;
    let was_unborn_target =
        head_sym.as_deref() == Some(target_ref.as_str()) && existing_target.is_none();
    let expected_remote_oid = remote_oid(data, dest, target).await;

    let mut br = tool(data, dest);
    br.args(["branch", "--quiet", "--track", "--"])
        .arg(target)
        .arg(format!("refs/remotes/origin/{target}"));
    let br_out = output(br, Duration::from_secs(15)).await?;
    if !br_out.status.success() {
        return Err(classify_switch_failure(data, dest, target, &br_out).await);
    }
    let mut sw = tool(data, dest);
    sw.args([
        "switch",
        "--quiet",
        "--no-guess",
        "--no-overwrite-ignore",
        "--end-of-options",
    ])
    .arg(target);
    let sw_out = output(sw, crate::git::cmd::SLOW).await?;
    if !sw_out.status.success() {
        if was_unborn_target {
            if let Some(ref oid) = expected_remote_oid {
                // 開始之前 HEAD 就是尚無提交的 `refs/heads/<target>`：`branch -D` 會拒絕刪除當前分支，
                // 帶上預期的舊值以 `update-ref -d <ref> <oid>` 精確還原未出生的 HEAD；其他情況保留引用。
                let mut rm_ref = tool(data, dest);
                rm_ref.args(["update-ref", "-d", &target_ref, oid]);
                let _ = output(rm_ref, Duration::from_secs(10)).await;
            }
        } else {
            let mut cleanup = tool(data, dest);
            cleanup.args(["branch", "-D", "--quiet", "--"]).arg(target);
            let _ = output(cleanup, Duration::from_secs(10)).await;
        }
        return Err(classify_switch_failure(data, dest, target, &sw_out).await);
    }
    Ok(())
}

async fn validate_windows_switch_target(
    data: &Path,
    dest: &Path,
    rev: &str,
) -> Result<(), PoolError> {
    #[cfg(windows)]
    {
        let expected_files = validate_windows_tree(data, dest, rev).await?;
        let dest_check = dest.to_path_buf();
        tokio::task::spawn_blocking(move || {
            crate::system::access::check_windows_short_name_collisions(&dest_check, &expected_files)
        })
        .await
        .map_err(PoolError::internal)?
        .map_err(|msg| PoolError::conflict("invalid_path", msg))?;
    }
    #[cfg(not(windows))]
    let _ = (data, dest, rev);
    Ok(())
}

async fn switch_locked(
    state: &Arc<AppState>,
    row: &mut Replica,
    request: &SwitchRequest,
) -> Result<SwitchOutcome, PoolError> {
    // 先做純字面分支名檢查，再讀副本與執行 git check-ref-format。
    if request.branch.trim().is_empty() {
        return Err(PoolError::bad("invalid_request", "请输入分支名称"));
    }
    if !plausible_branch_name(&request.branch) {
        return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
    }
    refresh_with(state, row, false).await?;
    let (data, dest) = usable(&state.store, row, false)?;
    let target = validate_switch_branch(&data, &dest, &request.branch).await?;

    // 1. `/check`：確認來源未暫停，且請求的分支仍是 A 目前的分支。
    let probe = probe_source(state, &row.server_id, &row.folder_id).await?;
    apply_probe_source(row, &probe);
    if row.source_paused == Some(true) {
        return Err(source_paused_error(row));
    }
    if matches!(
        probe,
        proxy::Probe::Known {
            branches: true,
            changed: None,
            ref source,
            ..
        } if source.sync_state == frame::SyncState::Unknown
    ) {
        return Err(PoolError::busy());
    }
    let current_source = effective_source_branch(row).to_owned();
    if target != current_source {
        return Err(PoolError::conflict(
            "changed",
            format!(
                "「{}」当前在分支 {current_source}，请重新确认后再切换",
                row.server_name
            ),
        ));
    }

    // 2. 抓取（升級未改過的舊預設 refspec，抓取所有遠端分支並 prune）。
    *row = fetch_checked(state, row.clone(), false).await?;

    switch_fetched_worktree(
        state,
        row,
        &data,
        &dest,
        &target,
        request.session.as_deref(),
    )
    .await
}

/// 已完成 `fetch --prune` 後的本地工作樹分支切換（含本地 `main` 改名接續與中斷補上游）。
async fn switch_fetched_worktree(
    state: &Arc<AppState>,
    row: &mut Replica,
    data: &Path,
    dest: &Path,
    target: &str,
    asking_session: Option<&str>,
) -> Result<SwitchOutcome, PoolError> {
    // 3. 檢查本地狀態：未完成的操作、是否在分支上。
    check_unfinished_git_operation(data, dest).await?;
    let Some(current_branch) = head_branch(data, dest).await else {
        return Err(PoolError::conflict(
            "detached",
            "本地副本当前不在任何分支上，请先检出一个分支后再切换",
        ));
    };
    let parent = dest.parent().unwrap_or(data);

    // 情況 A：上次改名接續中斷在「已改名為 target、尚未設上游」時，先補上上游（不要求工作樹乾淨），再走快進／分叉檢查。
    if current_branch == target
        && is_interrupted_main_rename(data, parent, &row.id, dest, target).await
    {
        check_no_blocking_sessions(state, row, dest, asking_session)?;
        settle_pending_branch_rename(state, data, parent, row, dest).await?;
        let local_oid = exact_ref_oid(data, dest, &format!("refs/heads/{target}"))
            .await?
            .ok_or_else(unreadable)?;
        let remote_tip = exact_ref_oid(data, dest, &format!("refs/remotes/origin/{target}"))
            .await?
            .ok_or_else(|| {
                PoolError::conflict(
                    "changed",
                    format!("来源上找不到分支 {target}，请重新确认后再切换"),
                )
            })?;
        return finish_aligned_branch_switch(
            state,
            row,
            data,
            dest,
            target,
            Some(local_oid.as_str()),
            local_oid.clone(),
            remote_tip,
            true,
        )
        .await;
    }

    // 情況 B：本地 `main` 加入 Git 後改名為 X（四個條件全部成立時原地 `git branch -m`，保留髒檔與未推送提交，不封存）。
    if let Some((main_oid, remote_target_oid)) =
        should_rename_local_main_to_target(data, dest, &current_branch, target).await?
    {
        check_no_blocking_sessions(state, row, dest, asking_session)?;
        check_no_branch_path_conflict_except(data, dest, target, Some("main")).await?;
        validate_windows_switch_target(data, dest, &remote_target_oid).await?;
        save_rename_intent(
            parent,
            &RenameIntent {
                replica_id: row.id.clone(),
                from: "main".into(),
                to: target.to_owned(),
            },
        )?;
        let mut mv = tool(data, dest);
        mv.args(["branch", "-m", "--", "main"]).arg(target);
        let mv_out = output(mv, Duration::from_secs(15)).await?;
        if !mv_out.status.success() {
            let _ = fs::remove_file(rename_intent_path(parent, &row.id));
            return Err(classify_switch_failure(data, dest, target, &mv_out).await);
        }
        #[cfg(test)]
        if take_rename_interrupt_after_move() {
            return Err(PoolError::internal("模拟改名后尚未设置上游时中断"));
        }
        let mut track_cmd = tool(data, dest);
        track_cmd
            .arg("branch")
            .arg(format!("--set-upstream-to=refs/remotes/origin/{target}"))
            .arg("--")
            .arg(target);
        let track_out = output(track_cmd, Duration::from_secs(15)).await?;
        if !track_out.status.success() {
            let stderr = String::from_utf8_lossy(&track_out.stderr);
            if stderr.contains("cannot set up tracking information") {
                let mut rb = tool(data, dest);
                rb.args(["branch", "-m", "--"]).arg(target).arg("main");
                let _ = output(rb, Duration::from_secs(15)).await;
                let _ = fs::remove_file(rename_intent_path(parent, &row.id));
            }
            return Err(classify_switch_failure(data, dest, target, &track_out).await);
        }
        let _ = fs::remove_file(rename_intent_path(parent, &row.id));
        return finish_aligned_branch_switch(
            state,
            row,
            data,
            dest,
            target,
            Some(main_oid.as_str()),
            main_oid.clone(),
            remote_target_oid,
            true,
        )
        .await;
    }

    // 一般切換流程：要求工作樹乾淨且無阻擋會話。
    let st = status(data, dest).await.ok_or_else(unreadable)?;
    if st.dirty > 0 {
        return Err(PoolError::conflict(
            "dirty",
            format!(
                "本地副本有 {} 个未提交或未追踪的文件，请先提交或清理后再切换分支",
                st.dirty
            ),
        ));
    }
    check_no_blocking_sessions(state, row, dest, asking_session)?;

    let old_head = read_git(data, dest, &["rev-parse", "--verify", "--quiet", "HEAD"])
        .await
        .filter(|oid| frame::valid_oid(oid));
    let remote_tip = remote_oid(data, dest, target).await;
    let Some(remote_tip) = remote_tip else {
        // 來源完全沒有歷史時（尚無任何遠端分支與本地提交），直接把 HEAD 指到目標分支。
        let empty_origin = read_git(
            data,
            dest,
            &["for-each-ref", "--count=1", "refs/remotes/origin"],
        )
        .await
        .is_none();
        if empty_origin && old_head.is_none() {
            if current_branch == target {
                return Ok(SwitchOutcome {
                    result: "up_to_date",
                    files: 0,
                    note: None,
                    archived_branch: None,
                    archived_commits: Vec::new(),
                    archived_total: None,
                    reason: None,
                });
            }
            check_no_branch_path_conflict(data, dest, target).await?;
            configure_empty_clone_branch(data, dest, target).await?;
            return Ok(SwitchOutcome {
                result: "switched",
                files: 0,
                note: None,
                archived_branch: None,
                archived_commits: Vec::new(),
                archived_total: None,
                reason: None,
            });
        }
        return Err(PoolError::conflict(
            "changed",
            format!("来源上找不到分支 {target}，请重新确认后再切换"),
        ));
    };

    let local_tip = read_git(
        data,
        dest,
        &[
            "rev-parse",
            "--verify",
            "--quiet",
            &format!("refs/heads/{target}"),
        ],
    )
    .await
    .filter(|oid| frame::valid_oid(oid));

    // 4 & 5. Windows 檔名檢查與分支切換（一律加 `--no-overwrite-ignore`，不 stash、不 reset、不強制）。
    let Some(local_oid) = local_tip else {
        check_no_branch_path_conflict(data, dest, target).await?;
        validate_windows_switch_target(data, dest, &remote_tip).await?;
        create_and_switch_tracked_branch(data, dest, target).await?;
        let files = changed_files(data, dest, old_head.as_deref(), &remote_tip)
            .await
            .unwrap_or(0);
        return Ok(SwitchOutcome {
            result: "switched",
            files,
            note: None,
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
            reason: None,
        });
    };

    check_not_in_other_worktree(data, dest, target).await?;
    if !has_common_history(data, dest, &local_oid, &remote_tip).await? {
        validate_windows_switch_target(data, dest, &remote_tip).await?;
        let (archived_commits, archived_total) =
            collect_replay_commits_between(data, dest, &local_oid, &remote_tip).await;
        let archived = pick_archived_branch_name(data, dest, target).await?;
        let mut mv = tool(data, dest);
        mv.args(["branch", "-m", "--"]).arg(target).arg(&archived);
        let mv_out = output(mv, Duration::from_secs(15)).await?;
        if !mv_out.status.success() {
            return Err(classify_switch_failure(data, dest, target, &mv_out).await);
        }
        if let Err(err) = create_and_switch_tracked_branch(data, dest, target).await {
            // 建立或切換新分支失敗時，把剛改名的舊分支完整還原回原名（若原本就在該分支上，HEAD 也會一併還原）。
            let mut rollback = tool(data, dest);
            rollback
                .args(["branch", "-m", "--"])
                .arg(&archived)
                .arg(target);
            let _ = output(rollback, Duration::from_secs(15)).await;
            return Err(err);
        }
        let files = changed_files(data, dest, old_head.as_deref(), &remote_tip)
            .await
            .unwrap_or(0);
        return Ok(SwitchOutcome {
            result: "switched",
            files,
            note: None,
            archived_branch: Some(archived),
            archived_commits,
            archived_total,
            reason: None,
        });
    }

    // 已有同名的本地分支且與 origin/<分支> 有共同歷史。
    let configured_upstream = read_git(
        data,
        dest,
        &[
            "for-each-ref",
            "--format=%(upstream:short)",
            &format!("refs/heads/{target}"),
        ],
    )
    .await;
    let expected_upstream = format!("origin/{target}");
    let changed_upstream = configured_upstream.as_deref() != Some(expected_upstream.as_str());
    if changed_upstream {
        let mut track_cmd = tool(data, dest);
        track_cmd
            .arg("branch")
            .arg(format!("--set-upstream-to=refs/remotes/origin/{target}"))
            .arg("--")
            .arg(target);
        let track_out = output(track_cmd, Duration::from_secs(15)).await?;
        if !track_out.status.success() {
            return Err(classify_switch_failure(data, dest, target, &track_out).await);
        }
    }

    let switched_branch = current_branch != target;
    if switched_branch {
        if let Err(err) = validate_windows_switch_target(data, dest, &local_oid).await {
            restore_previous_upstream(data, dest, target, configured_upstream.as_deref()).await;
            return Err(err);
        }
        let mut sw = tool(data, dest);
        sw.args([
            "switch",
            "--quiet",
            "--no-guess",
            "--no-overwrite-ignore",
            "--end-of-options",
        ])
        .arg(target);
        let sw_out = output(sw, crate::git::cmd::SLOW).await?;
        if !sw_out.status.success() {
            if changed_upstream {
                restore_previous_upstream(data, dest, target, configured_upstream.as_deref()).await;
            }
            return Err(classify_switch_failure(data, dest, target, &sw_out).await);
        }
    }

    finish_aligned_branch_switch(
        state,
        row,
        data,
        dest,
        target,
        old_head.as_deref(),
        local_oid,
        remote_tip,
        switched_branch,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn finish_aligned_branch_switch(
    state: &Arc<AppState>,
    row: &mut Replica,
    data: &Path,
    dest: &Path,
    target: &str,
    old_head: Option<&str>,
    local_oid: String,
    remote_tip: String,
    switched_branch: bool,
) -> Result<SwitchOutcome, PoolError> {
    let track = Tracking {
        branch: target.to_owned(),
        local: Some(local_oid.clone()),
        upstream: Some(remote_tip.clone()),
    };
    let (ahead, behind) = counts(data, dest, &track).await.ok_or_else(unreadable)?;
    let switch_files = if switched_branch {
        changed_files(data, dest, old_head, &local_oid)
            .await
            .unwrap_or(0)
    } else {
        0
    };
    match (ahead, behind) {
        (0, 0) => Ok(SwitchOutcome {
            result: if switched_branch {
                "switched"
            } else {
                "up_to_date"
            },
            files: switch_files,
            note: None,
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
            reason: None,
        }),
        (_, 0) => Ok(SwitchOutcome {
            result: if switched_branch {
                "switched"
            } else {
                "up_to_date"
            },
            files: switch_files,
            note: Some("ahead"),
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
            reason: None,
        }),
        (0, _) => match fast_forward(state, row, data, dest, &track, &remote_tip).await {
            Ok(_) => {
                let total_files = changed_files(data, dest, old_head, &remote_tip)
                    .await
                    .unwrap_or(0);
                Ok(SwitchOutcome {
                    result: "switched",
                    files: total_files,
                    note: None,
                    archived_branch: None,
                    archived_commits: Vec::new(),
                    archived_total: None,
                    reason: None,
                })
            }
            Err(err) if switched_branch => Ok(SwitchOutcome {
                result: "switched",
                files: switch_files,
                note: Some("update_failed"),
                archived_branch: None,
                archived_commits: Vec::new(),
                archived_total: None,
                reason: Some(err.message),
            }),
            Err(err) => Err(err),
        },
        (_, _) => Ok(SwitchOutcome {
            result: if switched_branch {
                "switched"
            } else {
                "up_to_date"
            },
            files: switch_files,
            note: Some("diverged"),
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
            reason: None,
        }),
    }
}

async fn switch_in_lock(
    state: &Arc<AppState>,
    row: &mut Replica,
    request: &SwitchRequest,
) -> Result<SwitchOutcome, PoolError> {
    let result = switch_locked(state, row, request).await;
    // 不論成功或失敗，都重讀副本狀態、存檔並通知頁面。
    if let Ok((data, dest)) = locations(&state.store, row, false) {
        if clone_marker(&dest, row) == Some(row.epoch) {
            info(&data, &dest, row).await;
        }
    }
    let _ = save(state, row, true);
    result
}

pub(super) async fn switch(
    state: &Arc<AppState>,
    id: &str,
    request: SwitchRequest,
) -> Result<(Replica, SwitchOutcome), PoolError> {
    if request.branch.trim().is_empty() {
        return Err(PoolError::bad("invalid_request", "请输入分支名称"));
    }
    if !plausible_branch_name(&request.branch) {
        return Err(PoolError::bad("invalid_request", "分支名称格式有误"));
    }
    let row = get(&state.store, id)?;
    let _guard = lock(&state.store, &row.id).await?;
    let mut row = get(&state.store, id)?;
    let outcome = switch_in_lock(state, &mut row, &request).await?;
    Ok((row, outcome))
}

pub(crate) fn check_session_directory(store: &Store, dir: &Path) -> Result<(), PoolError> {
    if !super::b_available() {
        return Ok(());
    }
    let root = canonical_plain(&shares::data_dir(store)?)?
        .join("pool")
        .join("replicas");
    #[cfg(windows)]
    let under_root = crate::winpath::starts_with(&dir.to_string_lossy(), &root.to_string_lossy());
    #[cfg(not(windows))]
    let under_root = dir.starts_with(&root);
    if !under_root {
        return Ok(());
    }
    if let Some(row) = list(store)?.into_iter().find(|row| {
        #[cfg(windows)]
        {
            crate::winpath::starts_with(&dir.to_string_lossy(), &row.path)
        }
        #[cfg(not(windows))]
        {
            dir.starts_with(&row.path)
        }
    }) {
        if row.state == "revoked" {
            return Err(PoolError::new(
                StatusCode::FORBIDDEN,
                "not_shared",
                "来源内核已撤销此共享文件夹的访问授权",
            ));
        }
        if row.cloned_at.is_none() || clone_marker(Path::new(&row.path), &row) != Some(row.epoch) {
            return Err(PoolError::conflict(
                "not_cloned",
                "请先取得共享文件夹，再发送消息",
            ));
        }
    }
    Ok(())
}

/// 持有副本鎖時直接讀磁碟上的本地分支與 `expected_branch` 核對；不同或不在任何分支上回 409 `changed`。
async fn verify_disk_branch(
    store: &Store,
    row: &Replica,
    expected_branch: &str,
) -> Result<(), PoolError> {
    if expected_branch.trim().is_empty() || expected_branch.chars().any(char::is_control) {
        return Err(PoolError::bad("invalid_request", "副本分支名称格式有误"));
    }
    let (data, dest) = locations(store, row, false)?;
    if row.cloned_at.is_none() || clone_marker(&dest, row) != Some(row.epoch) {
        return Err(PoolError::conflict(
            "not_cloned",
            "请先取得共享文件夹，再发送消息",
        ));
    }
    let actual = head_branch(&data, &dest).await;
    if actual.as_deref() != Some(expected_branch) {
        let current_desc = actual
            .as_deref()
            .map(|b| format!("分支 {b}"))
            .unwrap_or_else(|| "游离状态".to_string());
        return Err(PoolError::conflict(
            "changed",
            format!(
                "本地副本当前在{current_desc}（预期为分支 {expected_branch}），请重新确认后再启动会话"
            ),
        ));
    }
    Ok(())
}

/// 路徑 3（`POST /sessions` 只帶 `projectId`）：若項目對應共享副本則取得副本鎖（上限 20 秒，逾時回 503 `busy`），
/// 取得鎖後重讀副本資料列、檢查撤銷授權並核對 `poolBranch`（若提供）；非副本項目帶了 `poolBranch` 回 400。
pub(crate) async fn prepare_project_launch(
    state: &AppState,
    project_id: &str,
    pool_branch: Option<&str>,
) -> Result<Option<(Replica, OwnedMutexGuard<()>)>, PoolError> {
    let not_replica_err = || PoolError::bad("invalid_request", "非共享副本的会话不能指定副本分支");
    if !super::b_available() || project_id.trim().is_empty() {
        return if pool_branch.is_some() {
            Err(not_replica_err())
        } else {
            Ok(None)
        };
    }
    let Some(project) = state
        .store
        .projects()
        .ok()
        .and_then(|list| list.into_iter().find(|p| p.id == project_id))
    else {
        return if pool_branch.is_some() {
            Err(not_replica_err())
        } else {
            Ok(None)
        };
    };
    let dir = Path::new(&project.path);
    let root = canonical_plain(&shares::data_dir(&state.store)?)?
        .join("pool")
        .join("replicas");
    #[cfg(windows)]
    let under_root = crate::winpath::starts_with(&dir.to_string_lossy(), &root.to_string_lossy());
    #[cfg(not(windows))]
    let under_root = dir.starts_with(&root);
    if !under_root {
        return if pool_branch.is_some() {
            Err(not_replica_err())
        } else {
            Ok(None)
        };
    }
    let Some(initial) = list(&state.store)?.into_iter().find(|row| {
        #[cfg(windows)]
        {
            crate::winpath::starts_with(&dir.to_string_lossy(), &row.path)
        }
        #[cfg(not(windows))]
        {
            dir.starts_with(&row.path)
        }
    }) else {
        return if pool_branch.is_some() {
            Err(not_replica_err())
        } else {
            Ok(None)
        };
    };

    let guard = lock_with(
        &state.store,
        &initial.id,
        project_launch_lock_timeout(),
        project_launch_busy,
    )
    .await?;

    let current = state
        .store
        .0
        .lock()
        .unwrap()
        .query_row(
            &format!("SELECT {COLUMNS} FROM pool_replicas WHERE id=?1"),
            [&initial.id],
            read,
        )
        .optional()
        .map_err(PoolError::internal)?;
    let Some(mut row) = current else {
        return if pool_branch.is_some() {
            Err(not_replica_err())
        } else {
            Ok(None)
        };
    };
    if let Some(ref owner_bid) = row.source_backend {
        if super::reverse::is_folder_granted_by_connected_owner(state, owner_bid, &row.folder_id)
            == Some(false)
        {
            row.state = "revoked".into();
            row.error = Some("来源内核已撤销共享授权".into());
            row.needs_confirmation |= row.cloned_at.is_some();
            let _ = save(state, &row, true);
        }
    }
    if row.state == "revoked" {
        return Err(PoolError::new(
            StatusCode::FORBIDDEN,
            "not_shared",
            "来源内核已撤销此共享文件夹的访问授权",
        ));
    }
    if let Some(expected_branch) = pool_branch {
        verify_disk_branch(&state.store, &row, expected_branch).await?;
    }
    Ok(Some((row, guard)))
}

/// 副本目錄對應的項目（沒有時是 None，不新增）。
fn replica_project(
    store: &Store,
    replica_path: &str,
) -> Result<Option<crate::storage::Project>, PoolError> {
    Ok(store
        .projects()
        .map_err(PoolError::internal)?
        .into_iter()
        .find(|p| {
            #[cfg(windows)]
            {
                crate::winpath::comparison_key(&p.path)
                    == crate::winpath::comparison_key(replica_path)
            }
            #[cfg(not(windows))]
            {
                p.path == replica_path
            }
        }))
}

fn find_or_add_project(
    store: &Store,
    replica_path: &str,
    preferred_name: &str,
) -> Result<crate::storage::Project, PoolError> {
    match replica_project(store, replica_path)? {
        Some(p) => Ok(p),
        None => {
            let trimmed = preferred_name.trim();
            let safe_name: String = if trimmed.is_empty() {
                "共享副本".to_string()
            } else {
                trimmed.chars().take(100).collect()
            };
            store
                .add_project(&safe_name, replica_path)
                .map_err(PoolError::internal)
        }
    }
}

pub(crate) async fn prepare_launch(
    state: &Arc<AppState>,
    id: &str,
    pool_branch: Option<&str>,
    archive_confirm: Option<&ArchiveConfirm>,
) -> Result<
    (
        String,
        Replica,
        OwnedMutexGuard<()>,
        Option<Presync>,
        Option<ArchiveReport>,
    ),
    PoolError,
> {
    if let Some(c) = archive_confirm {
        c.validate()?;
    }
    let row = get(&state.store, id)?;
    let guard = lock(&state.store, &row.id).await?;
    let mut row = get(&state.store, id)?;
    let (data, dest) = locations(&state.store, &row, true)?;
    let settled = settle_archive_intent(state, &data, &mut row).await?;
    if let Some(ref owner_bid) = row.source_backend {
        if super::reverse::is_folder_granted_by_connected_owner(state, owner_bid, &row.folder_id)
            == Some(false)
        {
            row.state = "revoked".into();
            row.error = Some("来源内核已撤销共享授权".into());
            row.needs_confirmation |= row.cloned_at.is_some();
            save(state, &row, true)?;
        }
    }
    if row.cloned_at.is_some() && !matches!(row.state.as_str(), "disconnected" | "revoked") {
        let _ = refresh_with(state, &mut row, false).await;
    }
    if row.state == "revoked" {
        return Err(PoolError::new(
            StatusCode::FORBIDDEN,
            "not_shared",
            "来源内核已撤销此共享文件夹的访问授权",
        ));
    }
    let expected = row.source_epoch.unwrap_or(row.epoch);
    let reused = row.cloned_at.is_some()
        && clone_marker(&dest, &row) == Some(expected)
        && row.state != "rebuilt";
    let (mut row, reused, archived) = if reused {
        let receipt = settled.or_else(|| {
            archive_confirm.and_then(|_| load_archive_receipt(&state.store, &row.id, expected))
        });
        (row, true, receipt)
    } else {
        let outcome = obtain(state, row, archive_confirm).await?;
        (outcome.replica, false, outcome.archived.or(settled))
    };
    let project = find_or_add_project(&state.store, &row.path, &row.name)?;
    // 剛取得的副本已是最新；沿用的副本先檢查一次來源。
    let presync = if reused {
        presync(state, &mut row, &project.id).await
    } else {
        None
    };
    if let Some(expected_branch) = pool_branch {
        verify_disk_branch(&state.store, &row, expected_branch).await?;
    }
    Ok((project.id, row, guard, presync, archived))
}

fn by_owner_and_folder(
    store: &Store,
    owner_backend_id: &str,
    folder_id: &str,
) -> Result<Option<Replica>, PoolError> {
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            &format!(
                "SELECT {COLUMNS} FROM pool_replicas
                 WHERE (source_backend = ?1 OR server_id = ?1) AND folder_id = ?2
                 ORDER BY created_at ASC, id ASC LIMIT 1"
            ),
            params![owner_backend_id, folder_id],
            read,
        )
        .optional()
        .map_err(PoolError::internal)
}

/// `ensure` 正在取得的那一份的鍵（副本還沒登記時沒有）。
pub(super) fn ensure_transfer(store: &Store, input: &EnsureReplica) -> Option<String> {
    by_owner_and_folder(store, &input.owner_backend_id, &input.folder_id)
        .ok()
        .flatten()
        .map(|row| row.id)
}

/// Core-to-Core 冪等確保執行端 `B` 上的副本與本地項目已建立並同步首次工作樹（`POST /pool/replicas/ensure`）。
pub(super) async fn ensure(
    state: &Arc<AppState>,
    credential: &crate::storage::Credential,
    input: EnsureReplica,
) -> Result<EnsureOutcome, PoolError> {
    if !frame::valid_id(&input.owner_backend_id) || !frame::valid_id(&input.folder_id) {
        return Err(PoolError::bad("invalid_request", "副本标识格式有误"));
    }
    if let Some(ref choice) = input.branch_choice {
        choice.validate()?;
    }
    if let Some(ref confirm) = input.archive_confirm {
        confirm.validate()?;
    }
    let owner_name =
        super::reverse::verify_owner_device(&state.store, &input.owner_backend_id, &credential.id)?;
    let Some(session) = super::reverse::owner_session(state, &input.owner_backend_id) else {
        return Err(PoolError::new(
            StatusCode::BAD_GATEWAY,
            "server_unreachable",
            "反向通道尚未连接，请稍后重试",
        ));
    };
    let requested = session.stamp();
    let remote = match session.find_share(&input.folder_id) {
        Some(share) => share,
        None => {
            let refreshed = super::reverse::rpc_available(&session).await?;
            refreshed
                .into_iter()
                .find(|s| s.id == input.folder_id)
                .ok_or_else(|| {
                    PoolError::new(
                        StatusCode::FORBIDDEN,
                        "not_shared",
                        "此共享文件夹未授权给当前执行内核",
                    )
                })?
        }
    };

    super::activate(state);

    let row = match by_owner_and_folder(&state.store, &input.owner_backend_id, &input.folder_id)? {
        Some(existing) => existing,
        None => {
            let servers = sources(&state.store)?;
            let initial_device = expected_source_device(
                state,
                &servers,
                &input.owner_backend_id,
                Some(&credential.id),
            );
            let id = uuid::Uuid::new_v4().to_string();
            let path = canonical_plain(&shares::data_dir(&state.store)?)?
                .join("pool")
                .join("replicas")
                .join(&id);
            let at = now();
            let initial = remote_state(&remote.state, false);
            {
                let conn = state.store.0.lock().unwrap();
                conn.execute(
                    "INSERT OR IGNORE INTO pool_replicas (
                        id, server_id, folder_id, name, path, state, epoch, created_at, checked_at,
                        source_name, source_backend, source_device, source_epoch, remote_head,
                        source_branch, source_versioned
                    ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?8, ?9, ?2, ?10, ?7, ?11, ?12, ?13)",
                    params![
                        id,
                        input.owner_backend_id,
                        input.folder_id,
                        remote.name,
                        path.to_string_lossy(),
                        initial,
                        remote.epoch,
                        at,
                        owner_name,
                        initial_device,
                        remote.head,
                        remote.source.branch,
                        remote.source.versioned
                    ],
                )
                .map_err(PoolError::internal)?;
            }
            let row = by_owner_and_folder(&state.store, &input.owner_backend_id, &input.folder_id)?
                .ok_or_else(gone)?;
            if row.id == id {
                state.pool_flows.replica(&id, None, &row.state);
            }
            row
        }
    };

    let _guard = lock(&state.store, &row.id).await?;
    if !super::reverse::owner_session(state, &input.owner_backend_id)
        .is_some_and(|current| Arc::ptr_eq(&current, &session))
    {
        return Err(PoolError::busy());
    }
    let remote = if session.stamp() == requested {
        remote
    } else {
        session
            .find_share(&input.folder_id)
            .ok_or_else(PoolError::not_shared)?
    };
    let mut row = get(&state.store, &row.id)?;
    let (data, dest) = locations(&state.store, &row, true)?;
    let settled = settle_archive_intent(state, &data, &mut row).await?;
    if let Some(ref choice) = input.branch_choice {
        validate_switch_branch(&data, &data, &choice.branch).await?;
    }
    let before_ensure = summary(&row);
    let servers = sources(&state.store)?;
    let device_changed = sync_source_device(state, &servers, &mut row, Some(&credential.id));
    row.source_backend = Some(input.owner_backend_id.clone());
    row.server_name = owner_name;
    row.source_epoch = Some(remote.epoch);
    row.remote_head = remote.head.clone();
    row.name = remote.name.clone();
    let confirm_in_ensure = row.needs_confirmation || remote.state != "active";
    sync_available_source(state, &mut row, &remote, confirm_in_ensure).await;
    if row.state == "revoked" && (row.cloned_at.is_none() || row.epoch == remote.epoch) {
        row.state = remote_state(&remote.state, row.cloned_at.is_some()).into();
        if !device_changed {
            row.needs_confirmation = false;
        }
        row.error = None;
        save(state, &row, true)?;
    } else if before_ensure != summary(&row) {
        save(state, &row, true)?;
    }

    let expected = remote.epoch;
    let reused = row.cloned_at.is_some()
        && clone_marker(&dest, &row) == Some(expected)
        && row.state != "rebuilt";
    let preferred_name = input
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&row.name)
        .to_owned();

    let (project_id, presync, switched_outcome, source_known, archived) = if !reused {
        let obtained = obtain(state, row, input.archive_confirm.as_ref()).await?;
        row = obtained.replica;
        let project = find_or_add_project(&state.store, &row.path, &preferred_name)?;
        let disk_branch = head_branch(&data, &dest).await;
        if let Some(ref choice) = input.branch_choice {
            if disk_branch.as_deref() != Some(choice.branch.as_str()) {
                return Err(PoolError::conflict(
                    "changed",
                    format!(
                        "新取得的副本位于{}（预期为分支 {}），请重新确认后再启动会话",
                        disk_branch
                            .as_deref()
                            .map(|b| format!("分支 {b}"))
                            .unwrap_or_else(|| "游离状态".to_string()),
                        choice.branch
                    ),
                ));
            }
        }
        (project.id, None, None, true, obtained.archived.or(settled))
    } else {
        if row.state != "ready" && remote.state == "active" {
            let preserved = has_pending_archive_intent(&state.store, &row.id)
                .then(|| row.error.clone())
                .flatten();
            row.state = "ready".into();
            row.error = preserved;
            save(state, &row, true)?;
        }
        let receipt = settled.or_else(|| {
            input
                .archive_confirm
                .as_ref()
                .and_then(|_| load_archive_receipt(&state.store, &row.id, expected))
        });
        let project = find_or_add_project(&state.store, &row.path, &preferred_name)?;
        match input.branch_choice.as_ref() {
            Some(choice) if choice.mode == "follow" => {
                let before_br = head_branch(&data, &dest).await;
                let parent = dest.parent().unwrap_or(&data);
                let pending_rename =
                    is_interrupted_main_rename(&data, parent, &row.id, &dest, &choice.branch).await;
                if before_br.as_deref() == Some(choice.branch.as_str()) && !pending_rename {
                    // 副本實際分支已經是 choice.branch（例如前次 follow 已切換並啟動會話，但回應遺失後重送）：
                    // 不再執行 switch_locked，改走與 keep 相同的 presync_with_source；若來源已又切到別處回 409 changed。
                    let (ps, known) = presync_with_source(state, &mut row, &project.id).await;
                    if let Some(Presync::SourceSwitched {
                        ref source_branch, ..
                    }) = ps
                    {
                        return Err(PoolError::conflict(
                            "changed",
                            format!(
                                "「{}」当前在分支 {source_branch}，请重新确认后再切换",
                                row.server_name
                            ),
                        ));
                    }
                    if matches!(ps, Some(Presync::SourcePaused)) {
                        return Err(source_paused_error(&row));
                    }
                    let outcome = SwitchOutcome {
                        result: "up_to_date",
                        files: 0,
                        note: None,
                        archived_branch: None,
                        archived_commits: Vec::new(),
                        archived_total: None,
                        reason: None,
                    };
                    (project.id, ps, Some(outcome), known, receipt)
                } else {
                    // 在同一次副本鎖內直接執行 switch_locked，不放開鎖再重取，切換後不再跑 presync。
                    let sw_req = SwitchRequest {
                        branch: choice.branch.clone(),
                        session: None,
                    };
                    let outcome = switch_in_lock(state, &mut row, &sw_req).await?;
                    (project.id, None, Some(outcome), true, receipt)
                }
            }
            Some(choice) => {
                let before_br = head_branch(&data, &dest).await;
                if before_br.as_deref() != Some(choice.branch.as_str()) {
                    return Err(PoolError::conflict(
                        "changed",
                        format!(
                            "本地副本当前在{}（预期为分支 {}），请重新确认后再启动会话",
                            before_br
                                .as_deref()
                                .map(|b| format!("分支 {b}"))
                                .unwrap_or_else(|| "游离状态".to_string()),
                            choice.branch
                        ),
                    ));
                }
                let (mut ps, known) = presync_with_source(state, &mut row, &project.id).await;
                if matches!(ps, Some(Presync::SourceSwitched { .. })) {
                    ps = None;
                }
                (project.id, ps, None, known, receipt)
            }
            None => {
                let (ps, known) = presync_with_source(state, &mut row, &project.id).await;
                (project.id, ps, None, known, receipt)
            }
        }
    };

    // 在 presync 或切換完成之後，直接讀磁碟上實際的本地分支，不使用資料庫裡的舊值。
    let disk_branch = head_branch(&data, &dest).await;
    if let Some(ref choice) = input.branch_choice {
        if disk_branch.as_deref() != Some(choice.branch.as_str()) {
            return Err(PoolError::conflict(
                "changed",
                format!(
                    "本地副本当前在{}（预期为分支 {}），请重新确认后再启动会话",
                    disk_branch
                        .as_deref()
                        .map(|b| format!("分支 {b}"))
                        .unwrap_or_else(|| "游离状态".to_string()),
                    choice.branch
                ),
            ));
        }
    }
    if row.branch != disk_branch {
        row.branch = disk_branch.clone();
        let _ = save(state, &row, true);
    }
    let from_source = match disk_branch.as_deref() {
        Some(br) => branch_from_source(&data, &dest, &row, br).await,
        None => false,
    };
    let switched =
        detect_source_switched(&data, &dest, &row, disk_branch.as_deref(), source_known).await;
    let paused = source_known && row.source_paused == Some(true);
    let branches = EnsureBranches {
        replica: disk_branch,
        source: effective_source_branch(&row).to_owned(),
        switched,
        paused,
        from_source,
    };
    Ok(EnsureOutcome {
        replica: row,
        project_id,
        presync,
        branches,
        switched: switched_outcome,
        archived,
    })
}

pub(super) enum CatalogStep {
    Complete,
    Superseded,
    Busy(Vec<Arc<AsyncMutex<()>>>),
}

pub(super) async fn reconcile_reverse_catalog(
    state: &Arc<AppState>,
    session: &Arc<super::reverse::InboundOwnerSession>,
    revision: u64,
    shares: &[Available],
    completed: &mut HashSet<String>,
) -> Result<CatalogStep, PoolError> {
    let owner_backend_id = session.owner_backend_id.as_str();
    if !super::reverse::owner_session(state, owner_backend_id)
        .is_some_and(|s| Arc::ptr_eq(&s, session))
    {
        return Err(PoolError::busy());
    }
    if session.stamp().1 != revision {
        return Ok(CatalogStep::Superseded);
    }
    let device_id = session.device_id();
    let owner_name = session.owner_name();
    let all = list(&state.store)?;
    let servers = sources(&state.store)?;
    let mut busy_gates = Vec::new();
    for original in all {
        if original.source_backend.as_deref() != Some(owner_backend_id)
            && original.server_id != owner_backend_id
        {
            continue;
        }
        if completed.contains(&original.id) {
            continue;
        }
        let _guard = match try_lock_or_gate(&state.store, &original.id)? {
            Ok(guard) => guard,
            Err(gate) => {
                // 忙碌的副本先略過並記為待補，不阻塞整條反向通道與其他副本；鎖釋放後由呼叫者立即補上最新清單。
                busy_gates.push(gate);
                continue;
            }
        };
        // 舊連線拿到鎖時，新連線可能已經寫完；不能再寫回舊清單。
        if !super::reverse::owner_session(state, owner_backend_id)
            .is_some_and(|s| Arc::ptr_eq(&s, session))
        {
            return Err(PoolError::busy());
        }
        // 處理期間收到的更新是完整快照，直接交回套用者取最新一份。
        if session.stamp().1 != revision {
            return Ok(CatalogStep::Superseded);
        }
        let mut row = match get(&state.store, &original.id) {
            Ok(row) => row,
            Err(e) if e.code == "replica_not_found" => {
                completed.insert(original.id);
                continue;
            }
            Err(e) => return Err(e),
        };
        let before = (
            row.state.clone(),
            row.name.clone(),
            row.server_name.clone(),
            row.error.clone(),
            row.remote_head.clone(),
            row.needs_confirmation,
            row.has_update,
            row.source_changed,
            row.source_branch.clone(),
            row.source_versioned,
            row.source_paused,
            row.source_state.clone(),
        );
        let cloned = row.cloned_at.is_some();
        let preserved_archive_error = has_pending_archive_intent(&state.store, &row.id)
            .then(|| row.error.clone())
            .flatten();
        let device_changed = sync_source_device(state, &servers, &mut row, Some(&device_id));
        row.server_name = owner_name.to_string();
        row.source_backend = Some(owner_backend_id.to_string());

        if let Some(share) = shares.iter().find(|s| s.id == row.folder_id) {
            row.name = share.name.clone();
            row.source_epoch = Some(share.epoch);
            if !cloned {
                row.epoch = share.epoch;
            }
            if row.state == "revoked" && (!cloned || row.epoch == share.epoch) && !device_changed {
                row.needs_confirmation = false;
            }
            row.remote_head = share.head.clone();
            row.state = if cloned && row.epoch != share.epoch && share.state == "active" {
                "rebuilt"
            } else {
                remote_state(&share.state, cloned)
            }
            .into();
            row.error = if let Some(prev) = preserved_archive_error {
                Some(prev)
            } else if matches!(row.state.as_str(), "ready" | "not_cloned") {
                None
            } else {
                Some(status_error(&row).message)
            };
            sync_available_source(state, &mut row, share, true).await;
            row.checked_at = Some(now());
            if cloned {
                if let Ok((data, dest)) = locations(&state.store, &row, false) {
                    if clone_marker(&dest, &row) == Some(row.epoch) {
                        info(&data, &dest, &mut row).await;
                    }
                }
            }
            let notify = before
                != (
                    row.state.clone(),
                    row.name.clone(),
                    row.server_name.clone(),
                    row.error.clone(),
                    row.remote_head.clone(),
                    row.needs_confirmation,
                    row.has_update,
                    row.source_changed,
                    row.source_branch.clone(),
                    row.source_versioned,
                    row.source_paused,
                    row.source_state.clone(),
                );
            save(state, &row, notify)?;
            let _ = super::pushes::recheck(state, &row).await;
        } else {
            row.state = "revoked".into();
            row.error = Some("来源内核已撤销共享授权".into());
            row.needs_confirmation |= cloned;
            row.checked_at = Some(now());
            let notify = before
                != (
                    row.state.clone(),
                    row.name.clone(),
                    row.server_name.clone(),
                    row.error.clone(),
                    row.remote_head.clone(),
                    row.needs_confirmation,
                    row.has_update,
                    row.source_changed,
                    row.source_branch.clone(),
                    row.source_versioned,
                    row.source_paused,
                    row.source_state.clone(),
                );
            save(state, &row, notify)?;
        }
        completed.insert(original.id);
    }
    if busy_gates.is_empty() {
        Ok(CatalogStep::Complete)
    } else {
        Ok(CatalogStep::Busy(busy_gates))
    }
}

pub(super) async fn on_reverse_owner_disconnected(
    state: &Arc<AppState>,
    owner_backend_id: &str,
    owner_name: &str,
) {
    let Ok(all) = list(&state.store) else {
        return;
    };
    for original in all {
        if original.source_backend.as_deref() != Some(owner_backend_id)
            && original.server_id != owner_backend_id
        {
            continue;
        }
        let Ok(_guard) = lock(&state.store, &original.id).await else {
            continue;
        };
        if super::reverse::owner_session(state, owner_backend_id).is_some() {
            return;
        }
        let Ok(mut row) = get(&state.store, &original.id) else {
            continue;
        };
        if matches!(row.state.as_str(), "revoked" | "disabled") {
            continue;
        }
        let before = (row.state.clone(), row.error.clone());
        row.state = "disconnected".into();
        row.error = Some(format!("与「{owner_name}」的连接已断开"));
        row.checked_at = Some(now());
        let notify = before != (row.state.clone(), row.error.clone());
        let _ = save(state, &row, notify);
    }
}

pub(super) fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut stop = state.shutdown.subscribe();
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        let mut next = tokio::time::Instant::now();
        let mut revision = None;
        loop {
            tokio::select! { _=stop.wait_for(|stop|*stop)=>break, _=tick.tick()=>() }
            let rev = state.servers.revision();
            if revision == Some(rev) && tokio::time::Instant::now() < next {
                continue;
            }
            let fetch = tokio::time::Instant::now() >= next;
            if fetch {
                next = tokio::time::Instant::now() + interval();
            }
            revision = Some(rev);
            tokio::select! {
                _=stop.wait_for(|stop|*stop)=>break,
                _=poll(&state,fetch)=>(),
            }
        }
    });
}

async fn poll(state: &Arc<AppState>, fetch: bool) {
    use futures_util::StreamExt;
    let Ok(rows) = list(&state.store) else {
        return;
    };
    let Ok(servers) = sources(&state.store) else {
        return;
    };
    let mut grouped: HashMap<String, Vec<Replica>> = HashMap::new();
    for row in rows {
        grouped.entry(row.server_id.clone()).or_default().push(row);
    }
    let servers = &servers;
    futures_util::stream::iter(grouped)
        .for_each_concurrent(4, |(id, rows)| async move {
            // 這份查詢跨越副本鎖。等待期間若已收到新清單或換線，不能蓋回查詢當時的資料。
            let stamp = || super::reverse::resolve_owner(state, &id).map(|session| session.stamp());
            let requested = stamp();
            let inventory = proxy::available(state, &id).await;
            for original in rows {
                let Ok(_guard) = lock(&state.store, &original.id).await else {
                    continue;
                };
                if requested != stamp() {
                    break;
                }
                let Ok(mut row) = get(&state.store, &original.id) else {
                    continue;
                };
                let remote = inventory
                    .as_ref()
                    .map(|list| list.iter().find(|room| room.id == row.folder_id));
                let will_check_source = fetch
                    && row.cloned_at.is_some()
                    && !row.needs_confirmation
                    && remote.is_ok_and(|s| {
                        s.is_some_and(|share| share.state == "active" && row.epoch == share.epoch)
                    });
                if observe(state, &mut row, servers, remote, !will_check_source)
                    .await
                    .is_err()
                {
                    continue;
                }
                if inventory.is_ok() {
                    let _ = super::pushes::recheck(state, &row).await;
                    // 這裡拿著副本的鎖：另外排，等這一輪放掉。
                    if matches!(row.state.as_str(), "ready" | "rebuilt" | "revoked")
                        && super::queued::waiting(&state.store, &row.id).is_some()
                    {
                        let (state, id) = (state.clone(), row.id.clone());
                        state
                            .clone()
                            .pool_flows
                            .jobs
                            .run(&deliver_key(&row.id), async move {
                                deliver(&state, &id).await?;
                                Ok((StatusCode::OK, serde_json::Value::Null))
                            });
                    }
                }
                if fetch && row.state == "ready" && !row.needs_confirmation {
                    let _ = check_source(state, row).await;
                } else if fetch && row.cloned_at.is_some() {
                    // 離線仍觀察工作樹的本地分支與提交，完全不連來源。
                    if let Ok((data, dest)) = locations(&state.store, &row, false) {
                        if clone_marker(&dest, &row) == Some(row.epoch) {
                            let old = (row.branch.clone(), row.head.clone(), row.has_update);
                            info(&data, &dest, &mut row).await;
                            let changed =
                                old != (row.branch.clone(), row.head.clone(), row.has_update);
                            if changed {
                                let _ = save(state, &row, true);
                            }
                        }
                    }
                }
            }
        })
        .await;
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 有輸出就一直等，停住才中止；取消馬上結束；留下的錯誤訊息不含進度行。
    #[cfg(unix)]
    #[tokio::test]
    async fn a_transfer_stops_only_when_stalled_or_cancelled() {
        let jobs = super::super::jobs::Jobs::default();
        let transfer = jobs.transfer("copy");
        let sh = |script: &str| {
            let mut cmd = Command::new("sh");
            cmd.args(["-c", script]).kill_on_drop(true);
            cmd
        };
        let stall = Duration::from_millis(700);
        // 總共比 stall 久，但中間一直有進展。
        let steady = "for n in 1 2 3 4 5 6; do printf 'Receiving objects:  %s0%% (1/2), 2.00 KiB\\r' $n >&2; sleep .2; done; echo 'fatal: end' >&2; exit 3";
        let out = output_with_progress(sh(steady), &transfer, stall)
            .await
            .unwrap();
        assert_eq!(out.status.code(), Some(3));
        assert_eq!(String::from_utf8_lossy(&out.stderr).trim(), "fatal: end");
        let progress = transfer.progress();
        assert_eq!((progress.percent, progress.bytes), (Some(60), Some(2048)));

        let error = output_with_progress(sh("exec sleep 30"), &transfer, stall)
            .await
            .unwrap_err();
        assert_eq!(error.code, "timeout");

        let started = std::time::Instant::now();
        let (result, _) = tokio::join!(
            output_with_progress(sh("exec sleep 30"), &transfer, Duration::from_secs(30)),
            async {
                tokio::time::sleep(Duration::from_millis(100)).await;
                transfer.cancel();
            }
        );
        assert_eq!(result.unwrap_err().code, "cancelled");
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    fn sample_replica() -> Replica {
        Replica {
            id: "00000000-0000-0000-0000-000000000001".into(),
            server_id: "00000000-0000-0000-0000-000000000002".into(),
            folder_id: "00000000-0000-0000-0000-000000000003".into(),
            name: "demo".into(),
            path: "/tmp/demo".into(),
            state: "ready".into(),
            epoch: 1,
            created_at: 1,
            cloned_at: Some(1),
            checked_at: Some(1),
            server_name: "source-a".into(),
            source_backend: None,
            source_device: None,
            source_epoch: Some(1),
            remote_head: None,
            branch: Some("main".into()),
            head: None,
            has_update: false,
            error: None,
            needs_confirmation: false,
            source_changed: false,
            source_branch: None,
            source_versioned: None,
            source_paused: None,
            source_state: None,
        }
    }

    #[test]
    fn effective_source_branch_and_probe_state_transitions() {
        let mut row = sample_replica();
        assert_eq!(effective_source_branch(&row), "main");

        // Unsupported 與 Unknown 都不改動三個來源分支欄位。
        apply_probe_source(&mut row, &proxy::Probe::Unsupported);
        assert_eq!(
            (
                row.source_branch.as_deref(),
                row.source_versioned,
                row.source_paused
            ),
            (None, None, None)
        );
        apply_probe_source(
            &mut row,
            &proxy::Probe::Known {
                source: frame::BranchInfo {
                    branch: Some("ignored".into()),
                    versioned: Some(true),
                    sync_state: frame::SyncState::Unknown,
                },
                branches: true,
                head: None,
                changed: None,
            },
        );
        assert_eq!(row.source_branch, None);

        // Active 寫入實際分支、versioned 與 source_paused=false。
        apply_probe_source(
            &mut row,
            &proxy::Probe::Known {
                source: frame::BranchInfo {
                    branch: Some("feature/x".into()),
                    versioned: Some(true),
                    sync_state: frame::SyncState::Active,
                },
                branches: true,
                head: None,
                changed: Some(false),
            },
        );
        assert_eq!(effective_source_branch(&row), "feature/x");
        assert_eq!(row.source_versioned, Some(true));
        assert_eq!(row.source_paused, Some(false));

        // Paused（detached / rebase）保留上次已知的 source_branch，只把 source_paused 設為 true。
        for sync_state in [
            frame::SyncState::PausedDetached,
            frame::SyncState::PausedRebase,
        ] {
            apply_probe_source(
                &mut row,
                &proxy::Probe::Known {
                    source: frame::BranchInfo {
                        branch: None,
                        versioned: Some(true),
                        sync_state,
                    },
                    branches: true,
                    head: None,
                    changed: Some(false),
                },
            );
            assert_eq!(row.source_branch.as_deref(), Some("feature/x"));
            assert_eq!(row.source_paused, Some(true));
        }

        // Unknown 仍不覆蓋既有的三個欄位。
        apply_probe_source(
            &mut row,
            &proxy::Probe::Known {
                source: frame::BranchInfo::default(),
                branches: true,
                head: None,
                changed: None,
            },
        );
        assert_eq!(row.source_branch.as_deref(), Some("feature/x"));
        assert_eq!(row.source_paused, Some(true));
    }

    #[test]
    fn plausible_switch_branch_rejects_options_and_special_refs() {
        for valid in ["main", "feature-a", "feature/sub/v1", "rel_1.0"] {
            assert!(plausible_branch_name(valid), "{valid}");
        }
        for invalid in [
            "",
            "-f",
            "--orphan",
            "HEAD",
            "@",
            "@{-1}",
            "feat@{0}",
            "/leading",
            "trailing/",
            "double//slash",
            "up..down",
            "with space",
            "ctrl\x07char",
        ] {
            assert!(!plausible_branch_name(invalid), "{invalid:?}");
        }
    }

    #[tokio::test]
    async fn branch_from_source_and_local_unrelated_detection() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("data");
        let repo = tmp.path().join("repo");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&repo).unwrap();

        let git = |args: &[&str]| {
            let (bin, path) = shadow::git_binary_and_path();
            let out = std::process::Command::new(bin)
                .args(["-c", "init.defaultBranch=main"])
                .args(["-c", "user.name=Test", "-c", "user.email=test@test.invalid"])
                .args(args)
                .current_dir(&repo)
                .env("PATH", path)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        git(&["init", "-q"]);
        fs::write(repo.join("a.txt"), "base\n").unwrap();
        git(&["add", "a.txt"]);
        git(&["commit", "-q", "-m", "base"]);
        let base_oid = git(&["rev-parse", "HEAD"]);
        git(&["update-ref", "refs/remotes/origin/main", &base_oid]);

        let mut row = sample_replica();
        row.source_branch = Some("main".into());

        // 自建分支 fix-1（無 origin/fix-1）：不算來自來源。
        git(&["checkout", "-q", "-b", "fix-1"]);
        assert!(!branch_from_source(&data, &repo, &row, "fix-1").await);
        // main 有 origin/main：即使來源切到 feature-b 也算來自來源。
        row.source_branch = Some("feature-b".into());
        assert!(branch_from_source(&data, &repo, &row, "main").await);

        // 切回 main 測 local_status 的 unrelated：一致時為 false。
        git(&["checkout", "-q", "main"]);
        let st_clean = local_status(&data, &repo, "main").await.unwrap();
        assert!(!st_clean.unrelated);

        // 有共同歷史的分叉（ahead=1, behind=1）：unrelated 為 false。
        fs::write(repo.join("local.txt"), "l\n").unwrap();
        git(&["add", "local.txt"]);
        git(&["commit", "-q", "-m", "local"]);
        git(&["checkout", "-q", "-b", "tmp-remote", &base_oid]);
        fs::write(repo.join("remote.txt"), "r\n").unwrap();
        git(&["add", "remote.txt"]);
        git(&["commit", "-q", "-m", "remote"]);
        let diverged_remote = git(&["rev-parse", "HEAD"]);
        git(&["checkout", "-q", "main"]);
        git(&["branch", "-D", "tmp-remote"]);
        git(&["update-ref", "refs/remotes/origin/main", &diverged_remote]);
        let st_diverged = local_status(&data, &repo, "main").await.unwrap();
        assert_eq!((st_diverged.ahead, st_diverged.behind), (1, 1));
        assert!(!st_diverged.unrelated);

        // 無共同歷史的分叉：unrelated 為 true。
        git(&["checkout", "-q", "--orphan", "tmp-orphan"]);
        git(&["rm", "-rf", "-q", "."]);
        fs::write(repo.join("reborn.txt"), "new-root\n").unwrap();
        git(&["add", "reborn.txt"]);
        git(&["commit", "-q", "-m", "new-root"]);
        let orphan_remote = git(&["rev-parse", "HEAD"]);
        git(&["checkout", "-q", "main"]);
        git(&["branch", "-D", "tmp-orphan"]);
        git(&["update-ref", "refs/remotes/origin/main", &orphan_remote]);
        let st_unrelated = local_status(&data, &repo, "main").await.unwrap();
        assert!(st_unrelated.ahead > 0 && st_unrelated.behind > 0);
        assert!(st_unrelated.unrelated);

        // merge-base 查詢失敗（例如逾時或引用無法讀取）時，is_unrelated 必須為 false，不可誤報為無共同歷史。
        assert!(
            has_common_history(&data, &repo, "refs/heads/missing-ref", &orphan_remote)
                .await
                .is_err()
        );
        assert!(!is_unrelated(&data, &repo, "refs/heads/missing-ref", &orphan_remote).await);
    }

    #[test]
    fn directory_rename_errors_classify_per_platform_and_preserve_dest() {
        let tmp = tempfile::tempdir().unwrap();
        let parent = tmp.path();
        let rep_id = "00000000-0000-0000-0000-000000000001";
        let dest = parent.join(rep_id);
        fs::create_dir_all(&dest).unwrap();
        fs::write(dest.join("work.txt"), "precious\n").unwrap();

        let make_intent = || ArchiveIntent {
            replica_id: rep_id.into(),
            old_epoch: 1,
            new_epoch: 2,
            stage_path: parent.join(".clone-test").to_string_lossy().into_owned(),
            archive_path: parent
                .join(format!("{rep_id}.old-1000"))
                .to_string_lossy()
                .into_owned(),
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
        };

        #[cfg(unix)]
        {
            for in_use_err in [
                std::io::Error::new(std::io::ErrorKind::PermissionDenied, "access denied"),
                std::io::Error::from_raw_os_error(rustix::io::Errno::BUSY.raw_os_error()),
            ] {
                let mut intent = make_intent();
                let mut err_opt = Some(in_use_err);
                let err =
                    move_old_replica_to_archive_with(parent, &dest, &mut intent, |_, _, _| {
                        Err(err_opt.take().unwrap())
                    })
                    .expect_err("Unix EBUSY / PermissionDenied 必須回 directory_in_use");
                assert_eq!(err.code, "directory_in_use");
                assert_eq!(err.status, StatusCode::CONFLICT);
                assert_eq!(
                    fs::read_to_string(dest.join("work.txt")).unwrap(),
                    "precious\n"
                );
            }
            // Unix 的 errno 5 是 EIO（讀寫錯誤），不可誤判成 directory_in_use。
            let mut intent = make_intent();
            let mut eio = Some(std::io::Error::from_raw_os_error(
                rustix::io::Errno::IO.raw_os_error(),
            ));
            let err = move_old_replica_to_archive_with(parent, &dest, &mut intent, |_, _, _| {
                Err(eio.take().unwrap())
            })
            .expect_err("Unix EIO 必須回 internal_error");
            assert_eq!(err.code, "internal_error");
        }

        #[cfg(windows)]
        {
            for in_use_err in [
                std::io::Error::new(std::io::ErrorKind::PermissionDenied, "access denied"),
                std::io::Error::from_raw_os_error(5), // ERROR_ACCESS_DENIED
                std::io::Error::from_raw_os_error(32), // ERROR_SHARING_VIOLATION
                std::io::Error::from_raw_os_error(33), // ERROR_LOCK_VIOLATION
            ] {
                let mut intent = make_intent();
                let mut err_opt = Some(in_use_err);
                let err =
                    move_old_replica_to_archive_with(parent, &dest, &mut intent, |_, _, _| {
                        Err(err_opt.take().unwrap())
                    })
                    .expect_err("Windows 5/32/33 / PermissionDenied 必須回 directory_in_use");
                assert_eq!(err.code, "directory_in_use");
                assert_eq!(err.status, StatusCode::CONFLICT);
                assert_eq!(
                    fs::read_to_string(dest.join("work.txt")).unwrap(),
                    "precious\n"
                );
            }
        }
    }

    #[tokio::test]
    async fn old_moved_recovery_rolls_back_archive_to_dest_when_stage_is_missing_across_two_restarts(
    ) {
        let tmp = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(tmp.path()));
        let data = canonical_plain(&shares::data_dir(&state.store).unwrap()).unwrap();
        let parent = data.join("pool").join("replicas");
        private_folder(&data.join("pool"), true).unwrap();
        private_folder(&parent, true).unwrap();

        let rep_id = "00000000-0000-0000-0000-000000000099";
        let dest = parent.join(rep_id);
        let archive_dir = parent.join(format!("{rep_id}.old-777"));
        private_folder(&archive_dir, true).unwrap();
        private_folder(&archive_dir.join(".git"), true).unwrap();
        fs::write(archive_dir.join("user-work.txt"), "safe-old-copy\n").unwrap();
        save_marker(
            &archive_dir.join(".git").join("tap-pool-replica.json"),
            &Marker {
                id: rep_id.into(),
                server: "00000000-0000-0000-0000-000000000002".into(),
                folder: "00000000-0000-0000-0000-000000000003".into(),
                epoch: 1,
            },
        )
        .unwrap();

        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO pool_replicas (
                    id, server_id, folder_id, name, path, state, epoch, created_at, cloned_at,
                    checked_at, source_name, source_epoch
                ) VALUES (?1, ?2, ?3, 'demo', ?4, 'cloning', 1, 1, 1, 1, 'srv-a', 2)",
                params![
                    rep_id,
                    "00000000-0000-0000-0000-000000000002",
                    "00000000-0000-0000-0000-000000000003",
                    dest.to_string_lossy(),
                ],
            )
            .unwrap();
        }

        // 寫入 old_moved 後暫存目錄遺失的意圖：兩次啟動恢復都必須把封存目錄退回原位，絕不兩邊都空。
        let intent = ArchiveIntent {
            replica_id: rep_id.into(),
            old_epoch: 1,
            new_epoch: 2,
            stage_path: parent.join(".clone-missing").to_string_lossy().into_owned(),
            archive_path: archive_dir.to_string_lossy().into_owned(),
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
        };
        save_archive_intent(&parent, &intent).unwrap();

        for pass in 1..=2 {
            recover_at_startup(&state).await;
            assert!(dest.is_dir(), "pass {pass}: 原位目錄必須完整退回");
            assert!(
                !archive_dir.exists(),
                "pass {pass}: 退回後封存目錄不應重複存在"
            );
            assert!(!archive_intent_path(&parent, rep_id).exists());
            assert_eq!(
                fs::read_to_string(dest.join("user-work.txt")).unwrap(),
                "safe-old-copy\n"
            );
            let row = get(&state.store, rep_id).unwrap();
            assert_eq!(row.state, "rebuilt");
            assert_eq!(row.epoch, 1);
        }
    }

    #[tokio::test]
    async fn place_new_and_first_rollback_both_fail_preserves_intent_until_recovery_restores_dest()
    {
        let tmp = tempfile::tempdir().unwrap();
        let state = Arc::new(AppState::for_test(tmp.path()));
        let data = canonical_plain(&shares::data_dir(&state.store).unwrap()).unwrap();
        let parent = data.join("pool").join("replicas");
        private_folder(&data.join("pool"), true).unwrap();
        private_folder(&parent, true).unwrap();

        let rep_id = "00000000-0000-0000-0000-000000000088";
        let dest = parent.join(rep_id);
        let stage = parent.join(".clone-stage-88");
        let archive_dir = parent.join(format!("{rep_id}.old-888"));
        private_folder(&stage, true).unwrap();
        private_folder(&archive_dir, true).unwrap();
        private_folder(&archive_dir.join(".git"), true).unwrap();
        fs::write(archive_dir.join("precious.txt"), "old-v1\n").unwrap();
        save_marker(
            &archive_dir.join(".git").join("tap-pool-replica.json"),
            &Marker {
                id: rep_id.into(),
                server: "00000000-0000-0000-0000-000000000002".into(),
                folder: "00000000-0000-0000-0000-000000000003".into(),
                epoch: 1,
            },
        )
        .unwrap();

        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "INSERT INTO pool_replicas (
                    id, server_id, folder_id, name, path, state, epoch, created_at, cloned_at,
                    checked_at, source_name, source_epoch
                ) VALUES (?1, ?2, ?3, 'demo88', ?4, 'cloning', 1, 1, 1, 1, 'srv-a', 2)",
                params![
                    rep_id,
                    "00000000-0000-0000-0000-000000000002",
                    "00000000-0000-0000-0000-000000000003",
                    dest.to_string_lossy(),
                ],
            )
            .unwrap();
        }

        let intent = ArchiveIntent {
            replica_id: rep_id.into(),
            old_epoch: 1,
            new_epoch: 2,
            stage_path: stage.to_string_lossy().into_owned(),
            archive_path: archive_dir.to_string_lossy().into_owned(),
            archived_branch: None,
            archived_commits: Vec::new(),
            archived_total: None,
        };
        save_archive_intent(&parent, &intent).unwrap();

        // 模擬換上新目錄（stage -> dest）與第一次退回（archive_dir -> dest）皆因目錄被佔用失敗：
        // 必須保留封存意圖、不清除 stage，並在錯誤訊息寫明舊副本目前所在的封存位置。
        let mut active_stage = Some(stage.clone());
        let mut calls = 0usize;
        let err = place_new_or_rollback_with(
            &parent,
            rep_id,
            &stage,
            &dest,
            &archive_dir,
            &mut active_stage,
            |_, _, _| {
                calls += 1;
                Err(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "locked",
                ))
            },
        )
        .expect_err("換上與退回都失敗時必須回傳錯誤");
        assert_eq!(calls, 2);
        assert_eq!(err.code, "directory_in_use");
        assert!(
            err.message
                .contains(&archive_dir.to_string_lossy().into_owned()),
            "錯誤訊息必須寫明舊副本目前的位置：{}",
            err.message
        );
        assert!(
            active_stage.is_none(),
            "不可讓外層錯誤路徑把待恢復的 stage 清掉"
        );
        assert!(
            archive_intent_path(&parent, rep_id).is_file(),
            "退回失敗時絕對不可刪除封存意圖"
        );
        assert!(!dest.exists());
        assert_eq!(
            fs::read_to_string(archive_dir.join("precious.txt")).unwrap(),
            "old-v1\n"
        );

        // 即使此時暫存目錄已失效（無新標記），下一次啟動恢復仍能憑保留下來的意圖把封存目錄完整退回原位。
        recover_at_startup(&state).await;
        assert!(dest.is_dir(), "下次恢復後舊副本必須回到原位");
        assert_eq!(
            fs::read_to_string(dest.join("precious.txt")).unwrap(),
            "old-v1\n"
        );
        assert!(!archive_dir.exists());
        assert!(!archive_intent_path(&parent, rep_id).exists());

        // 若原位目錄（舊世代）與封存目錄同時存在，`settle_archive_intent` 必須保留意圖並回錯，不可刪除意圖。
        private_folder(&archive_dir, true).unwrap();
        save_archive_intent(&parent, &intent).unwrap();
        let mut row = get(&state.store, rep_id).unwrap();
        assert!(settle_archive_intent(&state, &data, &mut row)
            .await
            .is_err());
        assert!(
            archive_intent_path(&parent, rep_id).is_file(),
            "原位與封存同時存在時必須保留意圖"
        );
    }

    #[tokio::test]
    async fn conditional_unborn_head_cleanup_only_deletes_when_head_started_unborn() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("data");
        let repo = tmp.path().join("repo");
        fs::create_dir_all(&data).unwrap();
        fs::create_dir_all(&repo).unwrap();

        let git = |dir: &Path, args: &[&str]| {
            let (bin, path) = shadow::git_binary_and_path();
            let out = std::process::Command::new(bin)
                .args(["-c", "init.defaultBranch=main"])
                .args(["-c", "user.name=Test", "-c", "user.email=test@test.invalid"])
                .args(args)
                .current_dir(dir)
                .env("PATH", path)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        // 建立一個遠端裸倉庫，含 main 分支（有 tracked.log 檔案），讓本地未出生 HEAD 因本地被忽略的同名檔切換失敗。
        let remote_src = tmp.path().join("remote-src");
        fs::create_dir_all(&remote_src).unwrap();
        git(&remote_src, &["init", "-q"]);
        fs::write(remote_src.join("tracked.log"), "from-remote\n").unwrap();
        git(&remote_src, &["add", "tracked.log"]);
        git(&remote_src, &["commit", "-q", "-m", "remote init"]);
        let remote_oid_val = git(&remote_src, &["rev-parse", "HEAD"]);

        // 以 bundle 檔當遠端：Windows 上從本機路徑 fetch 要有 `sh`，隔離的 PATH 裡沒有。
        let bundle = tmp.path().join("remote.bundle");
        let bundle = bundle.to_str().unwrap();
        git(&remote_src, &["bundle", "create", "-q", bundle, "main"]);

        git(&repo, &["init", "-q"]);
        git(&repo, &["remote", "add", "origin", bundle]);
        git(&repo, &["fetch", "-q", "origin"]);
        assert_eq!(
            remote_oid(&data, &repo, "main").await.as_deref(),
            Some(remote_oid_val.as_str())
        );

        // 本地放入被忽略的 tracked.log，此時 HEAD 是未出生的 refs/heads/main：切換失敗後必須以 update-ref -d 精確刪回未出生狀態。
        fs::write(repo.join(".git/info/exclude"), "*.log\n").unwrap();
        fs::write(repo.join("tracked.log"), "local-ignored\n").unwrap();
        let err = create_and_switch_tracked_branch(&data, &repo, "main")
            .await
            .expect_err("被忽略同名檔必須擋下切換");
        assert_eq!(err.code, "ignored_conflict");
        assert!(
            read_git(
                &data,
                &repo,
                &["rev-parse", "--verify", "--quiet", "refs/heads/main"]
            )
            .await
            .is_none(),
            "未出生的 HEAD 失敗後必須還原為尚無 refs/heads/main 引用"
        );
        assert_eq!(
            fs::read_to_string(repo.join("tracked.log")).unwrap(),
            "local-ignored\n"
        );
    }

    #[test]
    fn sync_state_variants_unknown_fallback_paused_reasons_and_legacy_db_upgrade() {
        // 1. SyncState 與 BranchInfo 反序列化：無欄位為 Unknown、paused_no_git 正確、未知字串落入 PausedOther（序列化為 paused_other）。
        let empty: frame::BranchInfo = serde_json::from_str("{}").unwrap();
        assert_eq!(empty.sync_state, frame::SyncState::Unknown);
        assert_eq!(serde_json::to_value(&empty).unwrap(), serde_json::json!({}));

        let no_git: frame::BranchInfo =
            serde_json::from_str(r#"{"versioned":true,"syncState":"paused_no_git"}"#).unwrap();
        assert_eq!(no_git.sync_state, frame::SyncState::PausedNoGit);
        assert_eq!(
            serde_json::to_value(&no_git).unwrap(),
            serde_json::json!({"versioned": true, "syncState": "paused_no_git"})
        );

        let future: frame::BranchInfo =
            serde_json::from_str(r#"{"versioned":true,"syncState":"paused_future_kind"}"#).unwrap();
        assert_eq!(future.sync_state, frame::SyncState::PausedOther);
        assert_eq!(
            serde_json::to_value(&future).unwrap(),
            serde_json::json!({"versioned": true, "syncState": "paused_other"})
        );

        // 2. apply_probe_source 與 source_paused_error 三種文案及舊版無 sourceState 省略欄位。
        let mut row = sample_replica();
        assert!(serde_json::to_value(&row)
            .unwrap()
            .get("sourceState")
            .is_none());

        apply_probe_source(
            &mut row,
            &proxy::Probe::Known {
                source: frame::BranchInfo {
                    branch: Some("feature-1".into()),
                    versioned: Some(true),
                    sync_state: frame::SyncState::Active,
                },
                branches: true,
                head: None,
                changed: Some(false),
            },
        );
        assert_eq!(row.source_paused, Some(false));
        assert_eq!(row.source_state.as_deref(), Some("active"));
        assert_eq!(
            serde_json::to_value(&row).unwrap()["sourceState"],
            serde_json::json!("active")
        );

        for (st, expected_str, expected_msg) in [
            (
                frame::SyncState::PausedDetached,
                "paused_detached",
                "「source-a」当前不在任何分支上，已暂停同步",
            ),
            (
                frame::SyncState::PausedRebase,
                "paused_rebase",
                "「source-a」当前不在任何分支上，已暂停同步",
            ),
            (
                frame::SyncState::PausedNoGit,
                "paused_no_git",
                "「source-a」未找到原 Git 仓库，已暂停同步",
            ),
            (
                frame::SyncState::PausedOther,
                "paused_other",
                "「source-a」已暂停同步",
            ),
        ] {
            apply_probe_source(
                &mut row,
                &proxy::Probe::Known {
                    source: frame::BranchInfo {
                        branch: None,
                        versioned: Some(true),
                        sync_state: st,
                    },
                    branches: true,
                    head: None,
                    changed: Some(false),
                },
            );
            assert_eq!(row.source_branch.as_deref(), Some("feature-1"));
            assert_eq!(row.source_paused, Some(true));
            assert_eq!(row.source_state.as_deref(), Some(expected_str));
            assert_eq!(source_paused_error(&row).message, expected_msg);
        }

        // 3. 舊資料庫（pool_replicas 沒有 source_state 欄位）升級：Store::open 自動補欄位，舊資料列 sourceState 為空不輸出，更新後可讀回。
        let tmp = tempfile::tempdir().unwrap();
        let data_dir = tmp.path().join("data");
        fs::create_dir_all(&data_dir).unwrap();
        let db_path = data_dir.join("tap-code.sqlite3");
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch(
                "CREATE TABLE pool_replicas (
                    id TEXT PRIMARY KEY,
                    server_id TEXT NOT NULL,
                    folder_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    path TEXT NOT NULL,
                    state TEXT NOT NULL DEFAULT 'not_cloned',
                    epoch INTEGER NOT NULL DEFAULT 0,
                    created_at INTEGER NOT NULL,
                    cloned_at INTEGER,
                    checked_at INTEGER,
                    source_name TEXT NOT NULL DEFAULT '',
                    source_branch TEXT,
                    source_versioned INTEGER,
                    source_paused INTEGER,
                    source_backend TEXT,
                    source_device TEXT,
                    source_epoch INTEGER,
                    remote_head TEXT,
                    branch TEXT,
                    head TEXT,
                    has_update INTEGER NOT NULL DEFAULT 0,
                    error TEXT,
                    needs_confirmation INTEGER NOT NULL DEFAULT 0,
                    source_changed INTEGER NOT NULL DEFAULT 0
                );
                INSERT INTO pool_replicas (id, server_id, folder_id, name, path, state, epoch, created_at, source_name)
                VALUES ('00000000-0000-0000-0000-000000000091', '00000000-0000-0000-0000-000000000092',
                        '00000000-0000-0000-0000-000000000093', 'legacy-rep', '/tmp/legacy-rep', 'ready', 1, 100, 'srv-old');",
            )
            .unwrap();
        }
        let state = AppState::for_test(tmp.path());
        let mut upgraded = get(&state.store, "00000000-0000-0000-0000-000000000091").unwrap();
        assert_eq!(upgraded.source_state, None);
        assert!(serde_json::to_value(&upgraded)
            .unwrap()
            .get("sourceState")
            .is_none());
        upgraded.source_paused = Some(true);
        upgraded.source_state = Some("paused_no_git".into());
        save(&state, &upgraded, false).unwrap();
        let reloaded = get(&state.store, "00000000-0000-0000-0000-000000000091").unwrap();
        assert_eq!(reloaded.source_state.as_deref(), Some("paused_no_git"));
    }

    #[tokio::test]
    async fn branch_from_source_after_main_withdrawn_and_versioned_change_on_main() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let data = canonical_plain(&shares::data_dir(&state.store).unwrap()).unwrap();
        let pool_dir = data.join("pool");
        let parent = pool_dir.join("replicas");
        private_folder(&pool_dir, true).unwrap();
        private_folder(&parent, true).unwrap();

        let id = "00000000-0000-0000-0000-000000000051";
        let dest = parent.join(id);
        private_folder(&dest, true).unwrap();

        let git = |args: &[&str]| {
            let (bin, path) = shadow::git_binary_and_path();
            let out = std::process::Command::new(bin)
                .args(["-c", "init.defaultBranch=main"])
                .args(["-c", "user.name=Test", "-c", "user.email=test@test.invalid"])
                .args(args)
                .current_dir(&dest)
                .env("PATH", path)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        git(&["init", "-q"]);
        fs::write(dest.join("hello.txt"), "local-v1\n").unwrap();
        git(&["add", "hello.txt"]);
        git(&["commit", "-q", "-m", "local main"]);
        let l_oid = git(&["rev-parse", "HEAD"]);
        git(&["config", "--local", "branch.main.remote", "origin"]);
        git(&["config", "--local", "branch.main.merge", "refs/heads/main"]);
        git(&["update-ref", "refs/remotes/origin/main", &l_oid]);

        let mut row = sample_replica();
        row.id = id.into();
        row.path = dest.to_string_lossy().into_owned();
        row.branch = Some("main".into());
        row.source_branch = Some("main".into());
        row.source_versioned = Some(false);
        save_marker(
            &dest.join(".git/tap-pool-replica.json"),
            &Marker {
                id: row.id.clone(),
                server: row.server_id.clone(),
                folder: row.folder_id.clone(),
                epoch: row.epoch,
            },
        )
        .unwrap();

        // 1. 本地 main 加入 Git 而分支仍是 main（versioned: false -> true）：只更新標籤，不提示切換。
        apply_probe_source(
            &mut row,
            &proxy::Probe::Known {
                source: frame::BranchInfo {
                    branch: Some("main".into()),
                    versioned: Some(true),
                    sync_state: frame::SyncState::Active,
                },
                branches: true,
                head: Some(l_oid.clone()),
                changed: Some(false),
            },
        );
        assert_eq!(row.source_versioned, Some(true));
        assert!(!detect_source_switched(&data, &dest, &row, Some("main"), true).await);
        let (local_same, from_src_same) = local_and_from_source(&state.store, &row).await;
        assert!(local_same.is_some());
        assert!(from_src_same);

        // 2. A 撤下公開的 main 並以 L 為父發布 master（模擬 fetch --prune 移除 origin/main）：
        //    停在本地 main 的副本 local 為 None，但 branchFromSource 必須為 true，且提示切換。
        git(&["update-ref", "-d", "refs/remotes/origin/main"]);
        git(&["update-ref", "refs/remotes/origin/master", &l_oid]);
        row.source_branch = Some("master".into());
        let (local_withdrawn, from_src_withdrawn) = local_and_from_source(&state.store, &row).await;
        assert!(local_withdrawn.is_none());
        assert!(from_src_withdrawn);
        assert!(detect_source_switched(&data, &dest, &row, Some("main"), true).await);

        // 3. 使用者自建分支（未設 origin/<同名> 上游）：branchFromSource 為 false。
        git(&["checkout", "-q", "-b", "user-own"]);
        let (local_own, from_src_own) = local_and_from_source(&state.store, &row).await;
        assert!(local_own.is_none());
        assert!(!from_src_own);
    }

    #[tokio::test]
    async fn rename_local_main_adopt_conditions_dirty_preservation_boundary_and_interrupt_recovery()
    {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let data = canonical_plain(&shares::data_dir(&state.store).unwrap()).unwrap();
        let pool_dir = data.join("pool");
        let parent = pool_dir.join("replicas");
        private_folder(&pool_dir, true).unwrap();
        private_folder(&parent, true).unwrap();

        let git_in = |cwd: &Path, args: &[&str]| {
            let (bin, path) = shadow::git_binary_and_path();
            let out = std::process::Command::new(bin)
                .args(["-c", "init.defaultBranch=main"])
                .args(["-c", "user.name=Test", "-c", "user.email=test@test.invalid"])
                .args(args)
                .current_dir(cwd)
                .env("PATH", path)
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .env("GIT_CONFIG_GLOBAL", "/dev/null")
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{args:?} in {}: {}",
                cwd.display(),
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        let setup_replica = |suffix: u8| {
            let id = format!("00000000-0000-0000-0000-0000000001{suffix:02}");
            let dest = parent.join(&id);
            private_folder(&dest, true).unwrap();
            git_in(&dest, &["init", "-q"]);
            fs::write(dest.join("base.txt"), "base-v1\n").unwrap();
            fs::write(dest.join("edit.txt"), "orig\n").unwrap();
            git_in(&dest, &["add", "."]);
            git_in(&dest, &["commit", "-q", "-m", "local main tip"]);
            let l_oid = git_in(&dest, &["rev-parse", "HEAD"]);
            git_in(
                &dest,
                &[
                    "config",
                    "--local",
                    "remote.origin.url",
                    "https://example.invalid/r.git",
                ],
            );
            git_in(
                &dest,
                &[
                    "config",
                    "--local",
                    "remote.origin.fetch",
                    ALL_HEADS_REFSPEC,
                ],
            );
            git_in(
                &dest,
                &["config", "--local", "branch.main.remote", "origin"],
            );
            git_in(
                &dest,
                &["config", "--local", "branch.main.merge", "refs/heads/main"],
            );

            // 建立以 L 為父的遠端分支提交 C_X（與 A 接續本地 main 後發布 X 一致）。
            git_in(&dest, &["checkout", "-q", "-b", "_build_remote", &l_oid]);
            fs::write(dest.join("remote_added.txt"), "from-a-adopt\n").unwrap();
            git_in(&dest, &["add", "remote_added.txt"]);
            git_in(&dest, &["commit", "-q", "-m", "adopt commit"]);
            let adopt_oid = git_in(&dest, &["rev-parse", "HEAD"]);
            git_in(&dest, &["checkout", "-q", "main"]);
            git_in(&dest, &["branch", "-D", "-q", "_build_remote"]);

            let mut row = sample_replica();
            row.id = id.clone();
            row.path = dest.to_string_lossy().into_owned();
            row.branch = Some("main".into());
            row.source_branch = Some("master".into());
            row.source_versioned = Some(true);
            save_marker(
                &dest.join(".git/tap-pool-replica.json"),
                &Marker {
                    id: row.id.clone(),
                    server: row.server_id.clone(),
                    folder: row.folder_id.clone(),
                    epoch: row.epoch,
                },
            )
            .unwrap();
            state
                .store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO pool_replicas (
                        id, server_id, folder_id, name, path, state, epoch, created_at, cloned_at, checked_at,
                        source_name, source_epoch, branch, source_branch, source_versioned
                    ) VALUES (?1, ?2, ?3, ?4, ?5, 'ready', 1, 1, 1, 1, ?6, 1, 'main', 'master', 1)",
                    params![
                        row.id,
                        row.server_id,
                        row.folder_id,
                        row.name,
                        row.path,
                        row.server_name
                    ],
                )
                .unwrap();
            (row, dest, l_oid, adopt_oid)
        };

        // Case 1：四個條件全部成立 + 領先提交 + 暫存 + 未暫存 + 未追蹤：
        //         原地 `git branch -m main master`、設上游 `origin/master`、保留所有改動與提交、不封存，回 note="diverged" 提示合併。
        {
            let (mut row, dest, _l_oid, adopt_oid) = setup_replica(1);
            // origin/main 已撤下，origin/master 指向 adopt_oid。
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            fs::write(dest.join("ahead.txt"), "local-ahead\n").unwrap();
            git_in(&dest, &["add", "ahead.txt"]);
            git_in(&dest, &["commit", "-q", "-m", "local ahead on main"]);
            let ahead_oid = git_in(&dest, &["rev-parse", "HEAD"]);

            fs::write(dest.join("staged.txt"), "staged-content\n").unwrap();
            git_in(&dest, &["add", "staged.txt"]);
            fs::write(dest.join("edit.txt"), "unstaged-edit\n").unwrap();
            fs::write(dest.join("untracked.txt"), "untracked-keep\n").unwrap();

            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            assert_eq!(out.note, Some("diverged"));
            assert!(out.archived_branch.is_none(), "不得封存舊分支");
            assert_eq!(git_in(&dest, &["branch", "--show-current"]), "master");
            assert_eq!(git_in(&dest, &["rev-parse", "HEAD"]), ahead_oid);
            assert!(
                exact_ref_oid(&data, &dest, "refs/heads/main")
                    .await
                    .unwrap()
                    .is_none(),
                "舊名 main 應已改名為 master"
            );
            assert_eq!(
                git_in(
                    &dest,
                    &[
                        "for-each-ref",
                        "--format=%(upstream:short)",
                        "refs/heads/master"
                    ]
                ),
                "origin/master"
            );
            assert_eq!(
                fs::read_to_string(dest.join("staged.txt")).unwrap(),
                "staged-content\n"
            );
            assert_eq!(
                git_in(&dest, &["show", ":staged.txt"]),
                "staged-content",
                "暫存區內容必須完整保留"
            );
            assert_eq!(
                fs::read_to_string(dest.join("edit.txt")).unwrap(),
                "unstaged-edit\n"
            );
            assert_eq!(
                fs::read_to_string(dest.join("untracked.txt")).unwrap(),
                "untracked-keep\n"
            );
        }

        // Case 2：改名後單純落後 origin/X（ahead=0, behind=1）：自動快進，且不衝突的未追蹤與暫存檔照常保留；
        //         若未追蹤檔與快進新增檔同名衝突，仍完成改名與上游設定並回 note="update_failed"。
        {
            let (mut row, dest, _l_oid, adopt_oid) = setup_replica(2);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            fs::write(dest.join("keep_untracked.txt"), "safe\n").unwrap();

            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            assert_eq!(out.note, None);
            assert_eq!(out.files, 1);
            assert_eq!(git_in(&dest, &["branch", "--show-current"]), "master");
            assert_eq!(git_in(&dest, &["rev-parse", "HEAD"]), adopt_oid);
            assert_eq!(
                fs::read_to_string(dest.join("remote_added.txt")).unwrap(),
                "from-a-adopt\n"
            );
            assert_eq!(
                fs::read_to_string(dest.join("keep_untracked.txt")).unwrap(),
                "safe\n"
            );

            // 未追蹤檔與 origin/X 新增檔同名衝突：完成改名與上游設定、不覆寫本地檔，回 update_failed。
            let (mut row_c, dest_c, l_oid_c, adopt_oid_c) = setup_replica(3);
            git_in(
                &dest_c,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid_c],
            );
            fs::write(dest_c.join("remote_added.txt"), "local-collision\n").unwrap();
            let out_c = switch_fetched_worktree(&state, &mut row_c, &data, &dest_c, "master", None)
                .await
                .unwrap();
            assert_eq!(out_c.result, "switched");
            assert_eq!(out_c.note, Some("update_failed"));
            assert_eq!(git_in(&dest_c, &["branch", "--show-current"]), "master");
            assert_eq!(git_in(&dest_c, &["rev-parse", "HEAD"]), l_oid_c);
            assert_eq!(
                git_in(
                    &dest_c,
                    &[
                        "for-each-ref",
                        "--format=%(upstream:short)",
                        "refs/heads/master"
                    ]
                ),
                "origin/master"
            );
            assert_eq!(
                fs::read_to_string(dest_c.join("remote_added.txt")).unwrap(),
                "local-collision\n"
            );
        }

        // Case 3：四個條件各自不成立 + 查詢失敗：皆不得把 main 改名。
        // 3a. 本地不在 main（在 feature-local）：有髒檔時回 409 dirty，main 原封不動。
        {
            let (mut row, dest, _l_oid, adopt_oid) = setup_replica(4);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            git_in(&dest, &["checkout", "-q", "-b", "feature-local"]);
            fs::write(dest.join("dirty.txt"), "d\n").unwrap();
            let err = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .err()
                .expect("不在 main 時有髒檔必須被擋下");
            assert_eq!(err.code, "dirty");
            assert!(exact_ref_oid(&data, &dest, "refs/heads/main")
                .await
                .unwrap()
                .is_some());
        }
        // 3b. origin/main 尚未撤下：不改名（有髒檔回 409 dirty；乾淨時新建 master 並保留 main）。
        {
            let (mut row, dest, l_oid, adopt_oid) = setup_replica(5);
            git_in(&dest, &["update-ref", "refs/remotes/origin/main", &l_oid]);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            fs::write(dest.join("dirty.txt"), "d\n").unwrap();
            let err = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .err()
                .expect("origin/main 未撤下時不得帶髒檔改名");
            assert_eq!(err.code, "dirty");
            fs::remove_file(dest.join("dirty.txt")).unwrap();
            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            assert!(
                exact_ref_oid(&data, &dest, "refs/heads/main")
                    .await
                    .unwrap()
                    .is_some(),
                "origin/main 存在時必須保留本地 main 分支"
            );
        }
        // 3c. main 與 origin/X 沒有共同祖先（獨立根）：不改名。
        {
            let (mut row, dest, _l_oid, _adopt_oid) = setup_replica(6);
            git_in(&dest, &["checkout", "--orphan", "_indep"]);
            git_in(&dest, &["rm", "-rf", "-q", "."]);
            fs::write(dest.join("indep.txt"), "independent-root\n").unwrap();
            git_in(&dest, &["add", "indep.txt"]);
            git_in(&dest, &["commit", "-q", "-m", "independent root"]);
            let indep_oid = git_in(&dest, &["rev-parse", "HEAD"]);
            git_in(&dest, &["checkout", "-q", "main"]);
            git_in(&dest, &["branch", "-D", "-q", "_indep"]);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &indep_oid],
            );

            fs::write(dest.join("dirty.txt"), "d\n").unwrap();
            let err = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .err()
                .expect("無共同祖先時不得帶髒檔改名");
            assert_eq!(err.code, "dirty");
            fs::remove_file(dest.join("dirty.txt")).unwrap();
            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            assert!(
                exact_ref_oid(&data, &dest, "refs/heads/main")
                    .await
                    .unwrap()
                    .is_some(),
                "無共同祖先時不得把 main 改名掉"
            );
        }
        // 3d. 本地已有同名分支 X（名稱已占用）：不把 main 改名為 X。
        {
            let (mut row, dest, l_oid, adopt_oid) = setup_replica(7);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            git_in(&dest, &["branch", "master", &l_oid]);
            fs::write(dest.join("dirty.txt"), "d\n").unwrap();
            let err = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .err()
                .expect("本地已有 master 時不得帶髒檔改名");
            assert_eq!(err.code, "dirty");
            fs::remove_file(dest.join("dirty.txt")).unwrap();
            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            assert!(
                exact_ref_oid(&data, &dest, "refs/heads/main")
                    .await
                    .unwrap()
                    .is_some(),
                "名稱已占用時 main 必須保留"
            );
        }
        // 3e. Git 查詢失敗（例如 origin/X 指向不存在／損壞的物件導致 merge-base 退出非 0/1）：不改名並回傳錯誤。
        {
            let (mut row, dest, _l_oid, _adopt_oid) = setup_replica(8);
            let missing_oid = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";
            fs::create_dir_all(dest.join(".git/refs/remotes/origin")).unwrap();
            fs::write(
                dest.join(".git/refs/remotes/origin/master"),
                format!("{missing_oid}\n"),
            )
            .unwrap();
            let err = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .err()
                .expect("merge-base 查詢失敗時不得改名");
            assert_eq!(err.code, "internal_error");
            assert_eq!(git_in(&dest, &["branch", "--show-current"]), "main");
        }

        // Case 4（第 2 項邊界）：B 離線期間 A 先接續成 X、又真的建立全新的 main（獨立根）：
        // origin/main 存在但與本地 main 無共同歷史 -> 走現有的「沒有共同歷史」封存分支流程，不走改名接續。
        {
            let (mut row, dest, l_oid, adopt_oid) = setup_replica(9);
            git_in(&dest, &["checkout", "--orphan", "_new_main"]);
            git_in(&dest, &["rm", "-rf", "-q", "."]);
            fs::write(dest.join("real_main.txt"), "brand-new-main\n").unwrap();
            git_in(&dest, &["add", "real_main.txt"]);
            git_in(&dest, &["commit", "-q", "-m", "real git main"]);
            let new_main_oid = git_in(&dest, &["rev-parse", "HEAD"]);
            git_in(&dest, &["checkout", "-q", "main"]);
            git_in(&dest, &["branch", "-D", "-q", "_new_main"]);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/main", &new_main_oid],
            );
            row.source_branch = Some("main".into());

            let out = switch_fetched_worktree(&state, &mut row, &data, &dest, "main", None)
                .await
                .unwrap();
            assert_eq!(out.result, "switched");
            let archived_name = out
                .archived_branch
                .expect("origin/main 無共同歷史時必須改名封存舊 main");
            assert!(archived_name.starts_with("main-old-"), "{archived_name}");
            assert_eq!(
                exact_ref_oid(&data, &dest, &format!("refs/heads/{archived_name}"))
                    .await
                    .unwrap()
                    .as_deref(),
                Some(l_oid.as_str())
            );
            assert_eq!(git_in(&dest, &["rev-parse", "HEAD"]), new_main_oid);
        }

        // Case 5：中斷在「已改名、未設上游」：
        // 5a. 注入中斷點（留下 .rename-<id>.json 且工作樹有髒檔）-> 下次切換自動補上上游並完成快進，不因髒檔拒絕。
        {
            let (mut row, dest, _l_oid, adopt_oid) = setup_replica(10);
            git_in(
                &dest,
                &["update-ref", "refs/remotes/origin/master", &adopt_oid],
            );
            fs::write(dest.join("keep_dirty.txt"), "still-here\n").unwrap();

            RENAME_INTERRUPT_AFTER_MOVE.store(true, std::sync::atomic::Ordering::SeqCst);
            let interrupted =
                switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None).await;
            assert!(interrupted.is_err());
            assert!(rename_intent_path(&parent, &row.id).is_file());
            assert_eq!(git_in(&dest, &["branch", "--show-current"]), "master");
            assert_eq!(
                git_in(
                    &dest,
                    &["config", "--local", "--get", "branch.master.merge"]
                ),
                "refs/heads/main",
                "中斷當下上游仍指向舊名 main"
            );

            // 下次切換（帶髒檔）自動補上 origin/master 上游、清除意圖檔並快進到 adopt_oid。
            let resumed = switch_fetched_worktree(&state, &mut row, &data, &dest, "master", None)
                .await
                .unwrap();
            assert_eq!(resumed.result, "switched");
            assert!(!rename_intent_path(&parent, &row.id).exists());
            assert_eq!(
                git_in(
                    &dest,
                    &[
                        "for-each-ref",
                        "--format=%(upstream:short)",
                        "refs/heads/master"
                    ]
                ),
                "origin/master"
            );
            assert_eq!(git_in(&dest, &["rev-parse", "HEAD"]), adopt_oid);
            assert_eq!(
                fs::read_to_string(dest.join("keep_dirty.txt")).unwrap(),
                "still-here\n"
            );
        }

        // 5b. 直接以 `git branch -m main feature/adopt` 模擬無意圖檔的中間態 -> `recover_at_startup` 自動補上上游並同步資料庫分支名。
        {
            let (row, dest, _l_oid, adopt_oid) = setup_replica(11);
            git_in(
                &dest,
                &[
                    "update-ref",
                    "refs/remotes/origin/feature/adopt",
                    &adopt_oid,
                ],
            );
            git_in(&dest, &["branch", "-m", "--", "main", "feature/adopt"]);
            assert_eq!(
                git_in(
                    &dest,
                    &["config", "--local", "--get", "branch.feature/adopt.merge"]
                ),
                "refs/heads/main"
            );
            assert!(!rename_intent_path(&parent, &row.id).exists());

            recover_at_startup(&state).await;

            assert_eq!(
                git_in(
                    &dest,
                    &[
                        "for-each-ref",
                        "--format=%(upstream:short)",
                        "refs/heads/feature/adopt"
                    ]
                ),
                "origin/feature/adopt"
            );
            let updated_row = get(&state.store, &row.id).unwrap();
            assert_eq!(updated_row.branch.as_deref(), Some("feature/adopt"));
        }
    }
}
