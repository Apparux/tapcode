//! A 端共享資料夾管理：建立、預覽、查詢、更新（排除規則／名稱／對象／暫停／重新關聯）、停止、重建歷史與快照入口
//! 。

#[cfg(all(test, unix))]
use super::history::Target;
use super::shadow::{
    acquire_existing_folder_lock, acquire_folder_lock, check_git_version, init_shadow_repo,
    maybe_schedule_repack, SharePaths, DEFAULT_LOCK_TIMEOUT,
};
use super::snapshot::{
    preview_directory, probe_root_identity, validate_excludes, PreviewResult, RootIdentity,
    SnapshotAuthor, SnapshotOutcome,
};
use super::{local_name, Limits, PoolError};
use crate::storage::{now, Store};
use crate::AppState;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};

const SHARE_NAME_MAX: usize = 60;

/// 資料庫中一筆 `pool_shares` 紀錄。
#[derive(Clone, Debug)]
pub struct ShareRecord {
    pub source: super::frame::BranchInfo,
    pub format: u64,
    pub id: String,
    pub name: String,
    pub path: String,
    pub root_dev: u64,
    pub root_ino: u64,
    pub root_ino_hi: u64,
    pub excludes: Vec<String>,
    pub use_gitignore: bool,
    pub state: String,
    pub epoch: u64,
    pub head: Option<String>,
    pub applied_commit: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

impl ShareRecord {
    pub fn identity(&self) -> RootIdentity {
        RootIdentity {
            dev: self.root_dev,
            ino: self.root_ino,
            ino_hi: self.root_ino_hi,
        }
    }
}

/// 對外回傳的共享資料夾檢視。
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareView {
    #[serde(flatten)]
    pub source: crate::pool::frame::BranchInfo,
    pub id: String,
    pub name: String,
    pub path: String,
    pub state: String,
    pub excludes: Vec<String>,
    pub use_gitignore: bool,
    pub epoch: u64,
    pub peers: Vec<String>,
    pub head: Option<String>,
    pub applied_commit: Option<String>,
    pub blocked_tx: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

/// 一筆接收寫回事務摘要（`pool_transactions`，供 `GET /pool/shares/{id}` 回傳最近 20 筆）。
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransactionSummary {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub id: String,
    pub share_id: String,
    pub state: String,
    pub resolution: Option<String>,
    pub old: Option<String>,
    pub new: Option<String>,
    pub backend_id: Option<String>,
    pub device_id: Option<String>,
    pub session: Option<String>,
    pub stream: Option<String>,
    pub items: Value,
    pub message: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareDetail {
    #[serde(flatten)]
    pub share: ShareView,
    pub transactions: Vec<TransactionSummary>,
    pub writable: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewInput {
    pub path: String,
    #[serde(default)]
    pub excludes: Vec<String>,
    #[serde(default = "default_true")]
    pub use_gitignore: bool,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateShareInput {
    pub path: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub excludes: Vec<String>,
    #[serde(default = "default_true")]
    pub use_gitignore: bool,
    #[serde(default)]
    pub peers: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PatchShareInput {
    pub name: Option<String>,
    pub excludes: Option<Vec<String>>,
    pub use_gitignore: Option<bool>,
    pub peers: Option<Vec<String>>,
    pub state: Option<String>,
    pub path: Option<String>,
    pub confirm: Option<bool>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthorizeShareInput {
    pub path: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub excludes: Option<Vec<String>>,
    #[serde(default)]
    pub use_gitignore: Option<bool>,
    #[serde(default)]
    pub grant: Vec<String>,
    #[serde(default)]
    pub revoke: Vec<String>,
}

/// 由 SQLite 主資料庫路徑反推後端資料目錄（不需更動 `Store` 或 `AppState` 結構）。
pub fn data_dir(store: &Store) -> Result<PathBuf, PoolError> {
    let conn = store.0.lock().unwrap_or_else(|e| e.into_inner());
    let db_path: String = conn
        .query_row(
            "SELECT file FROM pragma_database_list WHERE name = 'main'",
            [],
            |row| row.get(0),
        )
        .map_err(|e| PoolError::internal(format!("无法确定数据目录：{e}")))?;
    Path::new(&db_path)
        .parent()
        .map(Path::to_path_buf)
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| PoolError::internal("数据目录路径无效"))
}

pub(super) fn server_program_path() -> PathBuf {
    crate::sessions::server_program()
        .or_else(|| std::env::current_exe().ok())
        .unwrap_or_else(|| PathBuf::from("tap-code-server"))
}

pub(super) fn snapshot_author(state: &AppState) -> SnapshotAuthor {
    let backend_id = state
        .store
        .backend_id()
        .unwrap_or_else(|_| "local".to_string());
    SnapshotAuthor {
        name: local_name(state),
        backend_id,
    }
}

/// 檢查共享狀態是否允許快照或新連線：`blocked`、`paused`、`missing` 一律拒絕。
pub fn ensure_allows_snapshot(share: &ShareRecord, local: &str) -> Result<(), PoolError> {
    match share.state.as_str() {
        "active" => Ok(()),
        "paused" => Err(PoolError::paused(local)),
        "blocked" => Err(PoolError::blocked(local)),
        "missing" => Err(PoolError::missing(local)),
        other => Err(PoolError::internal(format!("未知的共享状态：{other}"))),
    }
}

fn clean_share_name(raw: Option<&str>, fallback_path: &Path) -> Result<String, PoolError> {
    let chosen = match raw.map(str::trim).filter(|s| !s.is_empty()) {
        Some(s) => s.to_string(),
        None => fallback_path
            .file_name()
            .and_then(|s| s.to_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("共享文件夹")
            .to_string(),
    };
    if chosen.chars().any(|c| c.is_control()) {
        return Err(PoolError::bad("invalid_name", "名称不能包含换行或控制字符"));
    }
    if chosen.chars().count() > SHARE_NAME_MAX {
        return Err(PoolError::bad(
            "invalid_name",
            format!("名称不能超过 {SHARE_NAME_MAX} 个字符"),
        ));
    }
    Ok(chosen)
}

fn clean_peers(raw: &[String]) -> Result<Vec<String>, PoolError> {
    let mut out = Vec::new();
    for item in raw {
        let id = item.trim();
        if id.is_empty() || id.chars().any(|c| c.is_control()) || id.len() > 128 {
            return Err(PoolError::bad("invalid_peers", "共享对象标识格式有误"));
        }
        if !out.iter().any(|existing| existing == id) {
            out.push(id.to_string());
        }
    }
    Ok(out)
}

fn normalize_single_peer(state: &AppState, raw: &str) -> Result<String, PoolError> {
    let id = raw.trim();
    if id.is_empty() || id.chars().any(|c| c.is_control()) || id.len() > 128 {
        return Err(PoolError::bad("invalid_peers", "共享对象标识格式有误"));
    }
    let stored_servers = crate::servers::pool_all_stored(state);
    if let Some(server) = stored_servers
        .into_iter()
        .find(|s| s.id == id || s.backend_id.as_deref() == Some(id))
    {
        return server.backend_id.ok_or_else(|| {
            PoolError::bad(
                "invalid_peers",
                format!(
                    "尚未取得服务器「{}」的内核标识，请先确认该服务器在线",
                    server.name
                ),
            )
        });
    }
    Ok(id.to_string())
}

fn normalize_peers(state: &AppState, raw: &[String]) -> Result<Vec<String>, PoolError> {
    let cleaned = clean_peers(raw)?;
    let mut out = Vec::with_capacity(cleaned.len());
    for item in cleaned {
        let resolved = normalize_single_peer(state, &item)?;
        if !out.iter().any(|existing| existing == &resolved) {
            out.push(resolved);
        }
    }
    Ok(out)
}

pub(super) fn find_share_by_path(
    store: &Store,
    raw_path: &str,
) -> Result<Option<ShareRecord>, PoolError> {
    let canonical = fs::canonicalize(raw_path.trim())
        .map_err(|_| PoolError::bad("invalid_path", "找不到该项目目录"))?;
    #[cfg(windows)]
    let canonical =
        PathBuf::from(crate::winpath::strip_verbatim(&canonical.to_string_lossy()).into_owned());
    let shares = load_all_shares(store)?;
    for share in shares {
        let share_canon =
            fs::canonicalize(&share.path).unwrap_or_else(|_| PathBuf::from(&share.path));
        #[cfg(windows)]
        let matches_path = crate::winpath::comparison_key(&share_canon.to_string_lossy())
            == crate::winpath::comparison_key(&canonical.to_string_lossy());
        #[cfg(not(windows))]
        let matches_path = share_canon == canonical;
        if matches_path {
            return Ok(Some(share));
        }
    }
    Ok(None)
}

/// 核對目錄路徑合法性（非空、絕對路徑、非系統根 `/`、非使用者主目錄根、非符號連結且真實存在）。
fn validate_share_path(raw: &str) -> Result<(PathBuf, PathBuf, RootIdentity), PoolError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(PoolError::bad("invalid_path", "请选择要共享的文件夹"));
    }
    if trimmed.chars().any(|c| c.is_control()) {
        return Err(PoolError::bad("invalid_path", "路径不能包含换行或控制字符"));
    }
    let path = PathBuf::from(trimmed);
    if !path.is_absolute() {
        return Err(PoolError::bad("invalid_path", "请提供文件夹的绝对路径"));
    }
    let ident = probe_root_identity(&path, None, "")?;
    let canonical = fs::canonicalize(&path)
        .map_err(|_| PoolError::bad("invalid_path", "找不到该文件夹，请重新选择"))?;
    #[cfg(windows)]
    let canonical =
        PathBuf::from(crate::winpath::strip_verbatim(&canonical.to_string_lossy()).into_owned());
    #[cfg(not(windows))]
    if canonical == Path::new("/") {
        return Err(PoolError::bad("invalid_path", "不能共享系统根目录"));
    }
    #[cfg(windows)]
    {
        if canonical.parent().is_none() {
            return Err(PoolError::bad("invalid_path", "不能共享磁盘根目录"));
        }
        if let Some(home) = std::env::var_os("USERPROFILE")
            .map(PathBuf::from)
            .and_then(|p| fs::canonicalize(p).ok())
        {
            if crate::winpath::comparison_key(&canonical.to_string_lossy())
                == crate::winpath::comparison_key(&home.to_string_lossy())
            {
                return Err(PoolError::bad(
                    "invalid_path",
                    "不能共享用户主目录，请选择其中的子文件夹",
                ));
            }
        }
    }
    #[cfg(not(windows))]
    if let Some(home) = std::env::var_os("HOME")
        .map(PathBuf::from)
        .and_then(|p| fs::canonicalize(p).ok())
    {
        if canonical == home {
            return Err(PoolError::bad(
                "invalid_path",
                "不能共享用户主目录，请选择其中的子文件夹",
            ));
        }
    }
    Ok((path, canonical, ident))
}

fn paths_overlap(a: &Path, b: &Path) -> bool {
    #[cfg(windows)]
    {
        let a_s = a.to_string_lossy();
        let b_s = b.to_string_lossy();
        crate::winpath::starts_with(&a_s, &b_s) || crate::winpath::starts_with(&b_s, &a_s)
    }
    #[cfg(not(windows))]
    {
        a == b || a.starts_with(b) || b.starts_with(a)
    }
}

pub(super) fn check_share_boundary(store: &Store, path: &Path) -> Result<(), PoolError> {
    let data = data_dir(store)?;
    let data = fs::canonicalize(&data).unwrap_or(data);
    let real = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    if paths_overlap(&real, &data) {
        return Err(PoolError::bad(
            "invalid_path",
            "不能共享执行内核的数据目录或包含该目录的文件夹",
        ));
    }
    if [path, &real].iter().any(|path| {
        path.components().any(|component| {
            component
                .as_os_str()
                .to_string_lossy()
                .eq_ignore_ascii_case(".git")
        })
    }) {
        return Err(PoolError::bad("invalid_path", "不能共享 Git 内部目录"));
    }
    Ok(())
}

fn check_no_overlap(
    store: &Store,
    canonical: &Path,
    exclude_share_id: Option<&str>,
) -> Result<(), PoolError> {
    check_share_boundary(store, canonical)?;
    let existing = load_all_shares(store)?;
    for share in existing {
        if exclude_share_id == Some(share.id.as_str()) {
            continue;
        }
        let other = fs::canonicalize(&share.path).unwrap_or_else(|_| PathBuf::from(&share.path));
        if paths_overlap(canonical, &other) {
            return Err(PoolError::conflict(
                "path_conflict",
                "该目录已在共享列表中，或与现有共享目录存在包含关系",
            ));
        }
    }
    Ok(())
}

fn row_to_share(row: &rusqlite::Row<'_>) -> rusqlite::Result<ShareRecord> {
    let excludes_raw: String = row.get(6)?;
    let excludes: Vec<String> = serde_json::from_str(&excludes_raw).unwrap_or_default();
    Ok(ShareRecord {
        source: super::frame::BranchInfo {
            branch: row.get(14)?,
            versioned: row.get(15)?,
            ..Default::default()
        },
        format: row.get(16)?,
        id: row.get(0)?,
        name: row.get(1)?,
        path: row.get(2)?,
        root_dev: row.get::<_, i64>(3)? as u64,
        root_ino: row.get::<_, i64>(4)? as u64,
        root_ino_hi: row.get::<_, i64>(5)? as u64,
        excludes,
        use_gitignore: row.get::<_, i64>(7)? != 0,
        state: row.get(8)?,
        epoch: row.get::<_, i64>(9)?.max(0) as u64,
        head: row.get(10)?,
        applied_commit: row.get(11)?,
        created_at: row.get::<_, i64>(12)?.max(0) as u64,
        updated_at: row.get::<_, i64>(13)?.max(0) as u64,
    })
}

pub fn load_share(store: &Store, id: &str) -> Result<Option<ShareRecord>, PoolError> {
    let conn = store.0.lock().unwrap_or_else(|e| e.into_inner());
    conn.query_row(
        "SELECT id, name, path, root_dev, root_ino, root_ino_hi, excludes, use_gitignore, state, epoch, head, applied_commit, created_at, updated_at, branch, versioned, format
         FROM pool_shares WHERE id = ?1",
        [id],
        row_to_share,
    )
    .optional()
    .map_err(|e| PoolError::internal(format!("读取共享目录失败：{e}")))
}

pub fn load_all_shares(store: &Store) -> Result<Vec<ShareRecord>, PoolError> {
    let conn = store.0.lock().unwrap_or_else(|e| e.into_inner());
    let mut stmt = conn
        .prepare(
            "SELECT id, name, path, root_dev, root_ino, root_ino_hi, excludes, use_gitignore, state, epoch, head, applied_commit, created_at, updated_at, branch, versioned, format
             FROM pool_shares
             ORDER BY CASE WHEN state = 'blocked' THEN 0 ELSE 1 END, created_at DESC, id ASC",
        )
        .map_err(|e| PoolError::internal(format!("查询共享列表失败：{e}")))?;
    let rows = stmt
        .query_map([], row_to_share)
        .map_err(|e| PoolError::internal(format!("读取共享列表失败：{e}")))?;
    rows.collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|e| PoolError::internal(format!("读取共享列表失败：{e}")))
}

fn load_share_peers(conn: &rusqlite::Connection, share_id: &str) -> Result<Vec<String>, PoolError> {
    let mut stmt = conn
        .prepare("SELECT backend_id FROM pool_grants WHERE share_id = ?1 ORDER BY created_at ASC, backend_id ASC")
        .map_err(|e| PoolError::internal(format!("查询共享对象失败：{e}")))?;
    let rows = stmt
        .query_map([share_id], |r| r.get::<_, String>(0))
        .map_err(|e| PoolError::internal(format!("读取共享对象失败：{e}")))?;
    rows.collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|e| PoolError::internal(format!("读取共享对象失败：{e}")))
}

fn load_blocked_tx(
    conn: &rusqlite::Connection,
    share_id: &str,
) -> Result<Option<String>, PoolError> {
    conn.query_row(
        "SELECT id FROM pool_transactions
         WHERE share_id = ?1 AND state = 'recovery_required'
         ORDER BY updated_at DESC, created_at DESC LIMIT 1",
        [share_id],
        |r| r.get::<_, String>(0),
    )
    .optional()
    .map_err(|e| PoolError::internal(format!("查询冲突事务失败：{e}")))
}

/// 來源忙碌或不在該分支而沒有收下的推送：帶說明、沒有項目的 `aborted`。對方重試會連續產生，列出來會把真正的寫回
/// 擠掉，所以清單不列；以傳輸標識仍查得到原因（`transactions::status`），過了保留期由 `retention` 刪除。
pub(super) const REFUSED: &str = "(state='aborted' AND message IS NOT NULL AND items='[]')";

fn load_recent_transactions(
    conn: &rusqlite::Connection,
    share_id: &str,
    limit: usize,
) -> Result<Vec<TransactionSummary>, PoolError> {
    let mut stmt = conn
        .prepare(&format!(
            "SELECT id, share_id, state, resolution, old, new, backend_id, device_id, session, stream, items, message, created_at, updated_at, branch
             FROM pool_transactions
             WHERE share_id = ?1 AND NOT {REFUSED}
             ORDER BY created_at DESC, id DESC
             LIMIT ?2"
        ))
        .map_err(|e| PoolError::internal(format!("查询写回记录失败：{e}")))?;
    let rows = stmt
        .query_map(params![share_id, limit as i64], transaction_row)
        .map_err(|e| PoolError::internal(format!("读取写回记录失败：{e}")))?;
    rows.collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|e| PoolError::internal(format!("读取写回记录失败：{e}")))
}

pub(super) fn transaction_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<TransactionSummary> {
    let items_raw: String = r.get(10)?;
    let items = serde_json::from_str(&items_raw).unwrap_or_else(|_| Value::Array(vec![]));
    Ok(TransactionSummary {
        branch: r.get(14)?,
        id: r.get(0)?,
        share_id: r.get(1)?,
        state: r.get(2)?,
        resolution: r.get(3)?,
        old: r.get(4)?,
        new: r.get(5)?,
        backend_id: r.get(6)?,
        device_id: r.get(7)?,
        session: r.get(8)?,
        stream: r.get(9)?,
        items,
        message: r.get(11)?,
        created_at: r.get::<_, i64>(12)?.max(0) as u64,
        updated_at: r.get::<_, i64>(13)?.max(0) as u64,
    })
}

fn build_share_view(store: &Store, share: ShareRecord) -> Result<ShareView, PoolError> {
    #[cfg(any(unix, windows))]
    let marker_blocked = data_dir(store).ok().is_some_and(|data| {
        super::recover::has_block_marker(&SharePaths::for_share(&data, &share.id))
    });
    #[cfg(not(any(unix, windows)))]
    let marker_blocked = false;
    let state = if share.state == "blocked" || marker_blocked {
        "blocked".to_string()
    } else {
        share.state
    };
    let (peers, blocked_tx) = {
        let conn = store.0.lock().unwrap_or_else(|e| e.into_inner());
        let peers = load_share_peers(&conn, &share.id)?;
        let blocked_tx = if state == "blocked" {
            load_blocked_tx(&conn, &share.id)?
        } else {
            None
        };
        (peers, blocked_tx)
    };
    #[cfg(any(unix, windows))]
    let source = {
        match data_dir(store).and_then(|data| {
            let paths = SharePaths::for_share(&data, &share.id);
            let obs = super::branch::observe(Path::new(&share.path), &paths.git_home)?;
            super::history::ObservedSource::from_observation(&obs, Some(&paths))
                .map(|seen| seen.since(share.source.versioned))
        }) {
            Ok(resolved) => resolved.branch_info(),
            Err(_) => super::frame::BranchInfo {
                branch: share.source.branch,
                versioned: share.source.versioned,
                sync_state: super::frame::SyncState::Unknown,
            },
        }
    };
    #[cfg(not(any(unix, windows)))]
    let source = share.source;
    Ok(ShareView {
        source,
        id: share.id,
        name: share.name,
        path: share.path,
        state,
        excludes: share.excludes,
        use_gitignore: share.use_gitignore,
        epoch: share.epoch,
        peers,
        head: share.head,
        applied_commit: share.applied_commit,
        blocked_tx,
        created_at: share.created_at,
        updated_at: share.updated_at,
    })
}

fn mark_share_missing(store: &Store, share_id: &str) {
    #[cfg(any(unix, windows))]
    if let Ok(data) = data_dir(store) {
        if super::recover::has_block_marker(&SharePaths::for_share(&data, share_id)) {
            return;
        }
    }
    if let Ok(conn) = store.0.lock() {
        let _ = conn.execute(
            "UPDATE pool_shares SET state = 'missing', updated_at = ?2 WHERE id = ?1 AND state != 'blocked'",
            params![share_id, now() as i64],
        );
    }
}

/// 預覽一個即將共享的資料夾（只讀，不建紀錄、不寫影子倉庫）。
pub fn preview(input: PreviewInput, limits: Limits) -> Result<PreviewResult, PoolError> {
    let (path, _, _) = validate_share_path(&input.path)?;
    preview_directory(&path, &input.excludes, input.use_gitignore, limits)
}

/// 列出 A 端所有共享資料夾。
pub fn list(state: &AppState) -> Result<Vec<ShareView>, PoolError> {
    let shares = load_all_shares(&state.store)?;
    let mut out = Vec::with_capacity(shares.len());
    for share in shares {
        out.push(build_share_view(&state.store, share)?);
    }
    out.sort_by(|a, b| {
        (a.state != "blocked")
            .cmp(&(b.state != "blocked"))
            .then_with(|| b.created_at.cmp(&a.created_at))
            .then_with(|| a.id.cmp(&b.id))
    });
    Ok(out)
}

/// 讀取單一共享資料夾與最近 20 筆事務。
pub fn get(state: &AppState, share_id: &str, writable: bool) -> Result<ShareDetail, PoolError> {
    let Some(share) = load_share(&state.store, share_id)? else {
        return Err(PoolError::not_shared());
    };
    let view = build_share_view(&state.store, share)?;
    let transactions = {
        let conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        load_recent_transactions(&conn, share_id, 20)?
    };
    Ok(ShareDetail {
        share: view,
        transactions,
        writable,
    })
}

/// 照目前觀測到的分支建立影子倉庫與第一個提交；建立共享與重建歷史共用。不寫資料庫，失敗時由呼叫者清掉 `paths`
/// 的影子倉庫。來源不在任何分支上時拒絕，不改用別的分支。
#[cfg(any(unix, windows))]
pub(super) fn first_snapshot(
    state: &AppState,
    share: &ShareRecord,
    epoch: u64,
    paths: &SharePaths,
    limits: Limits,
) -> Result<(super::history::ObservedSource, SnapshotOutcome), PoolError> {
    let paused = || {
        PoolError::conflict(
            "paused",
            "来源文件夹当前不在任何分支上，请先切换到分支后再试",
        )
    };
    let root = Path::new(&share.path);
    let local = local_name(state);
    // 先認身分再觀測：資料夾不在時要說找不到，不是無法確認分支。
    probe_root_identity(root, Some(share.identity()), &local)?;
    let seen = super::branch::observe(root, &paths.git_home)?;
    let super::history::ObservedSource::Active { branch, .. } =
        super::history::ObservedSource::from_observation(&seen, None)?
    else {
        return Err(paused());
    };
    init_shadow_repo(
        &branch,
        &paths.shadow_git,
        &paths.git_home,
        &data_dir(&state.store)?,
        &share.id,
        &server_program_path(),
    )?;
    match super::snapshot::take_observed_snapshot(
        &share.id,
        epoch,
        root,
        share.identity(),
        &share.excludes,
        share.use_gitignore,
        paths,
        &snapshot_author(state),
        &local,
        limits,
        Default::default(),
    )? {
        super::snapshot::ObservedSnapshot::Active {
            resolved, outcome, ..
        } => Ok((resolved, outcome)),
        _ => Err(paused()),
    }
}

/// 建立新共享並立即產生第一次快照（`POST /pool/shares`）。
pub fn create(
    state: &AppState,
    input: CreateShareInput,
    limits: Limits,
) -> Result<ShareView, PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    check_git_version()?;
    let (path, canonical, ident) = validate_share_path(&input.path)?;
    check_share_boundary(&state.store, &path)?;
    let name = clean_share_name(input.name.as_deref(), &canonical)?;
    let excludes = validate_excludes(&input.excludes)?;
    let peers = normalize_peers(state, &input.peers)?;
    check_no_overlap(&state.store, &canonical, None)?;

    let data = data_dir(&state.store)?;
    let share_id = uuid::Uuid::new_v4().to_string();
    let paths = SharePaths::for_share(&data, &share_id);
    paths.ensure_dirs(&data)?;

    let _guard = acquire_folder_lock(&share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;
    #[cfg(not(any(unix, windows)))]
    return Err(PoolError::unsupported_platform());

    #[cfg(any(unix, windows))]
    let (resolved, outcome) = {
        let draft = ShareRecord {
            source: Default::default(),
            format: 1,
            id: share_id.clone(),
            name: name.clone(),
            path: path.to_string_lossy().into_owned(),
            root_dev: ident.dev,
            root_ino: ident.ino,
            root_ino_hi: ident.ino_hi,
            excludes: excludes.clone(),
            use_gitignore: input.use_gitignore,
            state: "active".into(),
            epoch: 1,
            head: None,
            applied_commit: None,
            created_at: 0,
            updated_at: 0,
        };
        match first_snapshot(state, &draft, 1, &paths, limits) {
            Ok(pair) => pair,
            Err(err) => {
                let _ = super::shadow::remove_dir_safe(&paths.root);
                return Err(err);
            }
        }
    };

    let at = now();
    let excludes_json = serde_json::to_string(&excludes)
        .map_err(|e| PoolError::internal(format!("序列化排除规则失败：{e}")))?;
    let canonical_str = canonical.to_string_lossy().into_owned();

    {
        let mut conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction()
            .map_err(|e| PoolError::internal(format!("开启数据库事务失败：{e}")))?;
        tx.execute(
            "INSERT INTO pool_shares (id, name, path, root_dev, root_ino, root_ino_hi, excludes, use_gitignore, state, epoch, head, applied_commit, created_at, updated_at, format)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'active', 1, ?9, ?9, ?10, ?10, 1)",
            params![
                share_id,
                name,
                canonical_str,
                ident.dev as i64,
                ident.ino as i64,
                ident.ino_hi as i64,
                excludes_json,
                i64::from(input.use_gitignore),
                outcome.head,
                at as i64,
            ],
        )
        .map_err(|e| PoolError::internal(format!("保存共享记录失败：{e}")))?;
        if let Some(tip) = &outcome.head {
            let target = resolved
                .target(&share_id, 1)
                .ok_or_else(|| PoolError::internal("新建共享缺少目标分支"))?;
            target.project(&tx, tip, at)?;
        }
        for peer in &peers {
            tx.execute(
                "INSERT OR IGNORE INTO pool_grants (share_id, backend_id, created_at) VALUES (?1, ?2, ?3)",
                params![share_id, peer, at as i64],
            )
            .map_err(|e| PoolError::internal(format!("保存共享对象失败：{e}")))?;
        }
        tx.commit()
            .map_err(|e| PoolError::internal(format!("提交共享记录失败：{e}")))?;
    }

    #[cfg(any(unix, windows))]
    super::recover::snapshot_committed(&paths)?;
    drop(_guard);
    maybe_schedule_repack(share_id.clone(), paths);
    super::reverse_notify_catalog(state, None);

    let saved = load_share(&state.store, &share_id)?
        .ok_or_else(|| PoolError::internal("共享记录刚写入即丢失"))?;
    build_share_view(&state.store, saved)
}

/// 觸發一個共享的即時快照（供連線握手或批次 3/4/5 呼叫）。
/// 功能開關未啟用時不執行，直接回傳 `disabled`。
pub fn snapshot_share(
    state: &AppState,
    share_id: &str,
    limits: Limits,
) -> Result<SnapshotOutcome, PoolError> {
    let local = local_name(state);
    if !super::enabled() {
        return Err(PoolError::disabled(&local));
    }
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    snapshot_share_inner(state, share_id, limits)
}

/// 不再重複檢查環境開關的內部快照執行（供已通過入口檢查的操作與單元測試使用）。
pub(crate) fn snapshot_share_inner(
    state: &AppState,
    share_id: &str,
    limits: Limits,
) -> Result<SnapshotOutcome, PoolError> {
    snapshot_for_read(state, share_id, limits, None, || Ok(()))
}

/// `stream` 是觸發這次快照的傳輸；舊共享要先升級時不取消它，讓它收到 `rebuilt`。
pub(super) fn snapshot_for_read(
    state: &AppState,
    share_id: &str,
    limits: Limits,
    stream: Option<&str>,
    authorize: impl FnOnce() -> Result<(), PoolError>,
) -> Result<SnapshotOutcome, PoolError> {
    let local = local_name(state);
    let Some(pre) = load_share(&state.store, share_id)? else {
        return Err(PoolError::not_shared());
    };
    ensure_allows_snapshot(&pre, &local)?;

    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    let _guard = acquire_existing_folder_lock(share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;

    // 拿到目錄鎖後重新讀取狀態，確保期間若已被暫停、封鎖或刪除絕不誤做快照。
    let Some(share) = load_share(&state.store, share_id)? else {
        return Err(PoolError::not_shared());
    };
    ensure_allows_snapshot(&share, &local)?;
    authorize()?;

    let (outcome, _) =
        snapshot_locked_mode(state, &share, &paths, limits, Caller::Read { stream })?;
    drop(_guard);
    if outcome.changed {
        maybe_schedule_repack(share_id.to_string(), paths);
    }
    Ok(outcome)
}

/// 雙方都能按分支同步後才宣告能力，舊請求與未啟用時維持空查詢。
#[derive(Default, Serialize, Deserialize)]
pub(super) struct CheckQuery {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub branches: bool,
}

/// 背景檢查的回應（`GET /pool/shares/{id}/check`）：`head` 是影子倉庫的 `main`；`changed` 為 null 表示不確定。
#[derive(Clone, Debug, Serialize)]
pub struct Probe {
    #[serde(flatten)]
    pub source: crate::pool::frame::BranchInfo,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub branches: bool,
    pub head: Option<String>,
    pub changed: Option<bool>,
}

fn notify_if_missing(state: &AppState, share_id: &str, error: &PoolError) {
    if error.code == "missing" {
        mark_share_missing(&state.store, share_id);
        super::reverse_notify_catalog(state, None);
    }
}

/// 集中判斷 B 是否具備同步此共享所需的分支能力（直連與反向通道的讀取、推送、`/check` 皆呼叫此處，其他地方不自行判斷）。
///
/// - `client_branches == true`：直接通過，不多做任何查詢（`peer_name` 也不會被呼叫）。
/// - `client_branches == false`：唯讀觀測來源（還沒升級的舊共享也一樣，升級會讓舊版 B 讀不到任何內容）；未使用 Git（`State::Local`）照 `main` 放行，
///   Git 專案（含分支上、`detached`、`rebase` 暫停狀態）才呼叫 `peer_name` 並回 `409 unsupported_version`：「请先更新「<B>」的执行内核」；
///   觀測失敗（如倉庫損壞、`index.lock` 存在、目錄遺失）原樣傳回該錯誤（目錄遺失時照舊標記 `missing` 並通知），不可當成未使用 Git 放行。
#[cfg(any(unix, windows))]
pub(super) fn ensure_branch_capability(
    state: &AppState,
    share_id: &str,
    client_branches: bool,
    peer_name: impl FnOnce() -> String,
) -> Result<(), PoolError> {
    if client_branches {
        return Ok(());
    }
    let share = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    check_share_boundary(&state.store, Path::new(&share.path))?;
    let local = local_name(state);
    probe_root_identity(Path::new(&share.path), Some(share.identity()), &local)
        .inspect_err(|error| notify_if_missing(state, &share.id, error))?;
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    let obs = super::branch::observe(Path::new(&share.path), &paths.git_home)?;
    match obs.state {
        // 找不到 `.git` 而暫停的共享，已有的歷史仍是照分支記錄的。
        super::branch::State::Local if share.source.versioned != Some(true) => Ok(()),
        super::branch::State::Local
        | super::branch::State::Branch(_)
        | super::branch::State::Detached
        | super::branch::State::Rebase => Err(PoolError::conflict(
            super::frame::codes::UNSUPPORTED_VERSION,
            format!("请先更新「{}」的执行内核", peer_name()),
        )),
    }
}

#[cfg(not(any(unix, windows)))]
pub(super) fn ensure_branch_capability(
    _state: &AppState,
    _share_id: &str,
    _client_branches: bool,
    _peer_name: impl FnOnce() -> String,
) -> Result<(), PoolError> {
    Err(PoolError::unsupported_platform())
}

/// 給已登記的 B 背景檢查來源有沒有尚未快照的改動：照快照的規則掃描、與 `main` 比對，但不產生提交、
/// 不改 `main`、不寫快照意圖檔。
///
/// 目錄鎖只試一次、不排隊：快照、接收、寫回或處理衝突正在用時回「不確定」，不讓它們等這次檢查；拿到鎖時持鎖
/// 掃描，看到的是 Tap-Code 自己沒有在寫的目錄。上一次快照的意圖還沒對帳時也回「不確定」，交給下一次真的快照。
#[cfg(any(unix, windows))]
pub(super) fn probe(
    state: &AppState,
    share_id: &str,
    client_branches: bool,
    peer_name: impl FnOnce() -> String,
    limits: Limits,
) -> Result<Probe, PoolError> {
    let local = local_name(state);
    let pre = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    ensure_allows_snapshot(&pre, &local)?;
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    super::recover::check_not_blocked(&paths)?;
    ensure_branch_capability(state, share_id, client_branches, peer_name)?;
    let unsure = |head, source| Probe {
        source,
        branches: true,
        head,
        changed: None,
    };
    let _guard = match acquire_existing_folder_lock(share_id, &paths, std::time::Duration::ZERO) {
        Ok(guard) => guard,
        Err(error) if error.code == "busy" => return Ok(unsure(pre.head, pre.source)),
        Err(error) => return Err(error),
    };
    let share = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    ensure_allows_snapshot(&share, &local)?;
    check_share_boundary(&state.store, Path::new(&share.path))?;
    #[cfg(any(unix, windows))]
    super::recover::check_not_blocked(&paths)?;
    if paths.snapshot_intent.try_exists().unwrap_or(true) {
        return Ok(unsure(share.head, share.source));
    }
    probe_root_identity(Path::new(&share.path), Some(share.identity()), &local)
        .inspect_err(|error| notify_if_missing(state, &share.id, error))?;
    let obs = match super::branch::observe(Path::new(&share.path), &paths.git_home) {
        Ok(obs) => obs,
        Err(error) if error.code == "busy" => return Ok(unsure(share.head, share.source)),
        Err(error) => return Err(error),
    };
    let resolved = super::history::ObservedSource::from_observation(&obs, Some(&paths))?
        .since(share.source.versioned);
    match &resolved {
        super::history::ObservedSource::Paused(_) => Ok(Probe {
            source: resolved.branch_info(),
            branches: true,
            head: share.head,
            changed: Some(false),
        }),
        super::history::ObservedSource::Active {
            branch, versioned, ..
        } => {
            let legacy = share.format == 0;
            if legacy && *versioned {
                // 還沒升級：手上的歷史不屬於任何分支，不能當成這個分支的提交回報。下一次開啟連線時重建。
                return Ok(Probe {
                    source: resolved.branch_info(),
                    branches: true,
                    head: None,
                    changed: Some(true),
                });
            }
            let head = super::shadow::read_head(&paths, branch)?;
            let meta_changed = share.head.is_none()
                || head.is_none()
                || !legacy
                    && (share.source.branch.as_deref() != Some(branch.as_str())
                        || share.source.versioned != Some(*versioned));
            let changed = if meta_changed {
                Some(true)
            } else {
                super::snapshot::probe(
                    branch,
                    Path::new(&share.path),
                    share.identity(),
                    &share.excludes,
                    share.use_gitignore,
                    &paths,
                    &local,
                    limits,
                )
                .inspect_err(|error| notify_if_missing(state, &share.id, error))?
            };
            Ok(Probe {
                source: resolved.branch_info(),
                branches: true,
                head,
                changed,
            })
        }
    }
}

pub(super) fn snapshot_locked(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
) -> Result<SnapshotOutcome, PoolError> {
    snapshot_locked_mode(state, share, paths, limits, Caller::Core).map(|(outcome, _)| outcome)
}

/// 快照由誰觸發：還沒升級的舊共享只在已授權的對方開啟連線時升級。
#[derive(Clone, Copy)]
enum Caller<'a> {
    /// 寫回完成後的複核；由 Git 管理的舊共享留給下一次連線升級。
    Core,
    Read {
        stream: Option<&'a str>,
    },
    /// 呼叫者另外持有 `receive.lock`。
    Receive {
        stream: &'a str,
    },
}

/// 這次快照觀測到的來源：接收的目標只取自這裡，不用 OPEN 之前的資料列。
#[cfg(any(unix, windows))]
pub(super) type Observed = (super::history::ObservedSource, super::branch::Observation);
#[cfg(not(any(unix, windows)))]
pub(super) type Observed = ();

/// 接收前的快照。呼叫者持有目錄鎖與 `receive.lock`。
pub(super) fn snapshot_for_receive(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
    stream: &str,
) -> Result<(SnapshotOutcome, Option<Observed>), PoolError> {
    snapshot_locked_mode(state, share, paths, limits, Caller::Receive { stream })
}

fn snapshot_locked_mode(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
    caller: Caller<'_>,
) -> Result<(SnapshotOutcome, Option<Observed>), PoolError> {
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (state, share, paths, limits, caller);
        return Err(PoolError::unsupported_platform());
    }
    #[cfg(any(unix, windows))]
    {
        check_share_boundary(&state.store, Path::new(&share.path))?;
        super::recover::check_not_blocked(paths)?;
        super::recover::checkpoint_snapshot(state, share, paths)?;
        let share = load_share(&state.store, &share.id)?.ok_or_else(PoolError::not_shared)?;
        let local = local_name(state);
        let author = snapshot_author(state);
        let observed = super::snapshot::take_observed_snapshot(
            &share.id,
            share.epoch,
            Path::new(&share.path),
            share.identity(),
            &share.excludes,
            share.use_gitignore,
            paths,
            &author,
            &local,
            limits,
            super::snapshot::Purpose {
                receiving: matches!(caller, Caller::Receive { .. }),
                last: Some(&share),
            },
        )
        .inspect_err(|error| notify_if_missing(state, &share.id, error))?;
        match observed {
            super::snapshot::ObservedSnapshot::Active {
                resolved,
                observation,
                outcome,
            } => {
                let target = resolved
                    .target(&share.id, share.epoch)
                    .ok_or_else(|| PoolError::internal("快照缺少目标分支"))?;
                let tip = outcome
                    .head
                    .as_deref()
                    .ok_or_else(|| PoolError::internal("快照缺少提交"))?;
                if outcome.changed || !target.is_current(state, tip)? {
                    target.commit(state, tip, now())?;
                    super::history::checkpoint("sqlite")?;
                    super::recover::snapshot_committed(paths)?;
                    super::reverse_notify_catalog(state, None);
                }
                Ok((outcome, observation.map(|obs| (resolved, *obs))))
            }
            super::snapshot::ObservedSnapshot::Paused(sync_state) => {
                if super::shadow::references(paths, "refs/heads")?.is_empty() {
                    return Err(super::snapshot::paused(&local, sync_state));
                }
                let outcome = SnapshotOutcome {
                    source: super::frame::BranchInfo {
                        branch: None,
                        versioned: Some(true),
                        sync_state,
                    },
                    head: share.head,
                    changed: false,
                    files: 0,
                    bytes: 0,
                };
                Ok((outcome, None))
            }
            super::snapshot::ObservedSnapshot::NeedsRebuild => Err(match caller {
                Caller::Core => PoolError::busy(),
                Caller::Read { stream } => {
                    let _receive = super::receive::receive_lock(paths, std::time::Duration::ZERO)?;
                    super::rebuild::upgrade(state, &share, paths, limits, stream)
                }
                Caller::Receive { stream } => {
                    super::rebuild::upgrade(state, &share, paths, limits, Some(stream))
                }
            }),
        }
    }
}

/// 測試用：直接指定目標分支。
#[cfg(all(test, unix))]
pub(super) fn snapshot_branch(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
    target: Target<'_>,
) -> Result<SnapshotOutcome, PoolError> {
    check_share_boundary(&state.store, Path::new(&share.path))?;
    {
        super::recover::check_not_blocked(paths)?;
        super::recover::checkpoint_snapshot(state, share, paths)?;
    }
    let local = local_name(state);
    let author = snapshot_author(state);
    let outcome = super::snapshot::take_snapshot(
        target,
        Path::new(&share.path),
        share.identity(),
        &share.excludes,
        share.use_gitignore,
        paths,
        &author,
        &local,
        limits,
    )
    .inspect_err(|error| notify_if_missing(state, &share.id, error))?;
    let tip = outcome
        .head
        .as_deref()
        .ok_or_else(|| PoolError::internal("快照缺少提交"))?;
    if outcome.changed || !target.is_current(state, tip)? {
        target.commit(state, tip, now())?;
        super::history::checkpoint("sqlite")?;
        super::recover::snapshot_committed(paths)?;
        super::reverse_notify_catalog(state, None);
    }
    Ok(outcome)
}

/// 更新共享設定：名稱、排除規則、共享對象、暫停／恢復、重新關聯目錄（`PATCH /pool/shares/{id}`）。
pub fn update(
    state: &AppState,
    share_id: &str,
    patch: PatchShareInput,
    limits: Limits,
) -> Result<ShareView, PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    let local = local_name(state);
    if !super::frame::valid_id(share_id) || load_share(&state.store, share_id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    // 先驗能獨立核對的欄位。修改路徑可能還要確認；不為尚未確認的重新關聯中止傳輸。
    let next_peers = patch
        .peers
        .as_deref()
        .map(|p| normalize_peers(state, p))
        .transpose()?;
    if let Some(excludes) = &patch.excludes {
        validate_excludes(excludes)?;
    }
    if let Some(next) = &patch.state {
        if !matches!(next.as_str(), "active" | "paused") {
            return Err(PoolError::bad(
                "invalid_state",
                "状态只能是 active 或 paused",
            ));
        }
    }
    if patch.path.is_none() {
        if let Some(previous) = load_share(&state.store, share_id)? {
            if let Some(name) = &patch.name {
                clean_share_name(Some(name), Path::new(&previous.path))?;
            }
            if previous.state == "active" {
                if patch.state.as_deref() == Some("paused") {
                    state
                        .pool_flows
                        .pending_share_change(share_id, None, "共享已暂停");
                } else if let Some(peers) = &next_peers {
                    state.pool_flows.pending_share_change(
                        share_id,
                        Some(peers),
                        super::flows::REVOKED,
                    );
                }
            }
        }
    }
    let _guard = acquire_existing_folder_lock(share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;

    let Some(mut share) = load_share(&state.store, share_id)? else {
        return Err(PoolError::not_shared());
    };

    #[cfg(any(unix, windows))]
    super::recover::check_not_blocked(&paths)?;
    if share.state == "blocked"
        && (patch.path.is_some() || patch.excludes.is_some() || patch.use_gitignore.is_some())
    {
        return Err(PoolError::blocked(&local));
    }
    #[cfg(any(unix, windows))]
    {
        super::recover::checkpoint_snapshot(state, &share, &paths)?;
        share = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    }
    if let Some(ref raw_name) = patch.name {
        share.name = clean_share_name(Some(raw_name), Path::new(&share.path))?;
    }
    if let Some(ref raw_excludes) = patch.excludes {
        share.excludes = validate_excludes(raw_excludes)?;
    }
    if let Some(use_gitignore) = patch.use_gitignore {
        share.use_gitignore = use_gitignore;
    }

    let mut relinked = false;
    if let Some(ref raw_path) = patch.path {
        let (raw, canonical, new_ident) = validate_share_path(raw_path)?;
        check_share_boundary(&state.store, &raw)?;
        check_no_overlap(&state.store, &canonical, Some(share_id))?;
        if new_ident != share.identity() && patch.confirm != Some(true) {
            return Err(PoolError::conflict(
                "confirm_required",
                "此目录与原来共享的内容不同，确认后以此目录为准",
            ));
        }
        share.path = canonical.to_string_lossy().into_owned();
        share.root_dev = new_ident.dev;
        share.root_ino = new_ident.ino;
        share.root_ino_hi = new_ident.ino_hi;
        if share.state == "missing" {
            share.state = "active".to_string();
        }
        let _ = fs::remove_file(&paths.stat_cache);
        relinked = true;
    }

    if let Some(ref next_state) = patch.state {
        match next_state.as_str() {
            "paused" => {
                if share.state == "blocked" {
                    return Err(PoolError::blocked(&local));
                }
                share.state = "paused".to_string();
            }
            "active" => {
                if share.state == "blocked" {
                    return Err(PoolError::blocked(&local));
                }
                if share.state == "missing" {
                    return Err(PoolError::missing(&local));
                }
                share.state = "active".to_string();
            }
            _ => {
                return Err(PoolError::bad(
                    "invalid_state",
                    "状态只能是 active 或 paused",
                ));
            }
        }
    }

    // 若重新關聯後處於 active，先拍一次快照反映新目錄內容。
    let mut schedule_repack = false;
    #[cfg(any(unix, windows))]
    let mut relink_resolved: Option<super::history::ObservedSource> = None;
    if relinked && share.state == "active" {
        let author = snapshot_author(state);
        // 還沒升級而新的資料夾由 Git 管理時不拍：舊歷史不能接上新資料夾，下一次連線時重建。
        #[cfg(any(unix, windows))]
        if let super::snapshot::ObservedSnapshot::Active {
            resolved, outcome, ..
        } = super::snapshot::take_observed_snapshot(
            &share.id,
            share.epoch,
            Path::new(&share.path),
            share.identity(),
            &share.excludes,
            share.use_gitignore,
            &paths,
            &author,
            &local,
            limits,
            super::snapshot::Purpose {
                receiving: false,
                last: Some(&share),
            },
        )? {
            share.head = outcome.head.clone();
            share.applied_commit = outcome.head;
            schedule_repack = outcome.changed;
            relink_resolved = Some(resolved);
        }
    }

    let at = now();
    let excludes_json = serde_json::to_string(&share.excludes)
        .map_err(|e| PoolError::internal(format!("序列化排除规则失败：{e}")))?;

    let mut removed_peers = Vec::new();
    {
        let mut conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction()
            .map_err(|e| PoolError::internal(format!("开启数据库事务失败：{e}")))?;
        tx.execute(
            "UPDATE pool_shares
             SET name = ?2, path = ?3, root_dev = ?4, root_ino = ?5, root_ino_hi = ?6, excludes = ?7,
                 use_gitignore = ?8, state = ?9, head = ?10, applied_commit = ?11, updated_at = ?12
             WHERE id = ?1",
            params![
                share.id,
                share.name,
                share.path,
                share.root_dev as i64,
                share.root_ino as i64,
                share.root_ino_hi as i64,
                excludes_json,
                i64::from(share.use_gitignore),
                share.state,
                share.head,
                share.applied_commit,
                at as i64,
            ],
        )
        .map_err(|e| PoolError::internal(format!("更新共享目录失败：{e}")))?;
        if relinked && share.state == "active" {
            if let Some(tip) = &share.head {
                #[cfg(any(unix, windows))]
                if let Some(target) = relink_resolved
                    .as_ref()
                    .and_then(|resolved| resolved.target(&share.id, share.epoch))
                {
                    target.project(&tx, tip, at)?;
                }
            }
        }
        if let Some(peers) = &next_peers {
            let old_peers = load_share_peers(&tx, &share.id)?;
            for old in old_peers {
                if !peers.contains(&old) {
                    removed_peers.push(old);
                }
            }
            tx.execute("DELETE FROM pool_grants WHERE share_id = ?1", [&share.id])
                .map_err(|e| PoolError::internal(format!("更新共享对象失败：{e}")))?;
            for peer in peers {
                tx.execute(
                    "INSERT OR IGNORE INTO pool_grants (share_id, backend_id, created_at) VALUES (?1, ?2, ?3)",
                    params![share.id, peer, at as i64],
                )
                .map_err(|e| PoolError::internal(format!("保存共享对象失败：{e}")))?;
            }
        }
        tx.commit()
            .map_err(|e| PoolError::internal(format!("提交共享更新失败：{e}")))?;
    }

    #[cfg(any(unix, windows))]
    if schedule_repack {
        super::recover::snapshot_committed(&paths)?;
    }
    if share.state == "paused" {
        state.pool_flows.share(share_id, "共享已暂停");
    } else if let Some(peers) = &next_peers {
        state.pool_flows.grants(share_id, peers);
    }
    drop(_guard);
    if schedule_repack {
        maybe_schedule_repack(share_id.to_string(), paths);
    }
    if removed_peers.is_empty() {
        super::reverse_notify_catalog(state, None);
    } else {
        for bid in &removed_peers {
            super::reverse_notify_catalog(state, Some(bid));
        }
    }

    let updated = load_share(&state.store, share_id)?.ok_or_else(|| PoolError::not_shared())?;
    build_share_view(&state.store, updated)
}

/// 停止共享：刪掉共享紀錄、授權與影子倉庫；`blocked` 時拒絕（`DELETE /pool/shares/{id}`）。
pub fn delete(state: &AppState, share_id: &str) -> Result<(), PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    if !super::frame::valid_id(share_id) || load_share(&state.store, share_id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    if load_share(&state.store, share_id)?.is_some_and(|share| share.state == "active") {
        state
            .pool_flows
            .pending_share_change(share_id, None, "共享已停止");
    }
    let _guard = acquire_existing_folder_lock(share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;

    if load_share(&state.store, share_id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    #[cfg(any(unix, windows))]
    let _receive = {
        let receive = super::receive::receive_lock(&paths, DEFAULT_LOCK_TIMEOUT)?;
        super::recover::ensure_can_exit_block(state, share_id, &paths)?;
        super::recover::clean_source_locks(&paths);
        super::retention::checked_dir(&paths, &paths.shadow_git)?;
        super::rebuild::check_artifacts_safe(&paths)?;
        receive
    };

    let old_peers = {
        let mut conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction()
            .map_err(|e| PoolError::internal(format!("开启数据库事务失败：{e}")))?;
        let old = load_share_peers(&tx, share_id)?;
        tx.execute("DELETE FROM pool_grants WHERE share_id = ?1", [share_id])
            .map_err(|e| PoolError::internal(format!("删除共享对象失败：{e}")))?;
        tx.execute("DELETE FROM pool_shares WHERE id = ?1", [share_id])
            .map_err(|e| PoolError::internal(format!("删除共享记录失败：{e}")))?;
        tx.commit()
            .map_err(|e| PoolError::internal(format!("提交删除共享失败：{e}")))?;
        old
    };

    state.pool_flows.share(share_id, "共享已停止");
    if old_peers.is_empty() {
        super::reverse_notify_catalog(state, None);
    } else {
        for bid in &old_peers {
            super::reverse_notify_catalog(state, Some(bid));
        }
    }
    // 留下私有目錄鎖與恢復紀錄供保留期掃描；來源資料夾從未用來產生刪除目標。
    #[cfg(any(unix, windows))]
    {
        let _ = super::recover::snapshot_committed(&paths);
        let _ = super::recover::lift_writeback_block(&paths);
        super::rebuild::clean_artifacts(&paths)?;
        super::retention::remove_tree(&paths, &paths.shadow_git)?;
        drop(_receive);
    }
    Ok(())
}

/// 重建共享歷史：以目前目錄內容與排除規則照目前的分支建立全新影子倉庫、`epoch` 加一、刪舊影子倉庫（`POST /pool/shares/{id}/rebuild`）。
#[cfg(any(unix, windows))]
pub fn rebuild(state: &AppState, share_id: &str, limits: Limits) -> Result<ShareView, PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    if !super::frame::valid_id(share_id) || load_share(&state.store, share_id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    check_git_version()?;
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, share_id);
    if load_share(&state.store, share_id)?.is_some_and(|share| share.state == "active") {
        state
            .pool_flows
            .pending_share_change(share_id, None, super::rebuild::REBUILT);
    }
    let _guard = acquire_existing_folder_lock(share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;

    let Some(mut share) = load_share(&state.store, share_id)? else {
        return Err(PoolError::not_shared());
    };
    let _receive = super::receive::receive_lock(&paths, std::time::Duration::ZERO)?;
    super::recover::clean_source_locks(&paths);
    if super::rebuild::file(&paths)
        .try_exists()
        .map_err(PoolError::internal)?
    {
        super::rebuild::resume(state, &share, &paths)?;
        share = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    }
    // 做完舊意圖之後仍要再重建：使用者可能正要清掉誤分享的內容，舊意圖拍的快照可能早於清理。
    super::rebuild::renew(state, &share, &paths, limits, None, false)
        .inspect_err(|error| notify_if_missing(state, share_id, error))?;
    drop(_guard);
    maybe_schedule_repack(share_id.to_string(), paths);

    let updated = load_share(&state.store, share_id)?.ok_or_else(|| PoolError::not_shared())?;
    build_share_view(&state.store, updated)
}

#[cfg(not(any(unix, windows)))]
pub fn rebuild(_: &AppState, _: &str, _: Limits) -> Result<ShareView, PoolError> {
    Err(PoolError::unsupported_platform())
}

/// 冪等建立或重用本地項目的共享紀錄，並原子增減遠端內核授權（`POST /pool/shares/authorize`）。
pub fn authorize(
    state: &AppState,
    input: AuthorizeShareInput,
    limits: Limits,
) -> Result<ShareView, PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    check_git_version()?;
    let (path, canonical, _) = validate_share_path(&input.path)?;
    check_share_boundary(&state.store, &path)?;
    let grant = normalize_peers(state, &input.grant)?;
    let revoke = normalize_peers(state, &input.revoke)?;

    let existing = load_all_shares(&state.store)?.into_iter().find(|s| {
        let other = fs::canonicalize(&s.path).unwrap_or_else(|_| PathBuf::from(&s.path));
        #[cfg(windows)]
        {
            crate::winpath::comparison_key(&other.to_string_lossy())
                == crate::winpath::comparison_key(&canonical.to_string_lossy())
        }
        #[cfg(not(windows))]
        {
            other == canonical
        }
    });

    let Some(existing) = existing else {
        let initial_peers: Vec<String> = grant
            .into_iter()
            .filter(|bid| !revoke.contains(bid))
            .collect();
        return create(
            state,
            CreateShareInput {
                path: input.path,
                name: input.name,
                excludes: input.excludes.unwrap_or_default(),
                use_gitignore: input.use_gitignore.unwrap_or(true),
                peers: initial_peers,
            },
            limits,
        );
    };

    let share_id = existing.id.clone();
    let local = local_name(state);
    let data = data_dir(&state.store)?;
    let paths = SharePaths::for_share(&data, &share_id);
    if existing.state == "active" && !revoke.is_empty() {
        // 先喚醒這個共享上被撤銷的流再等目錄鎖；不能按遠端內核整台取消，否則會連帶中斷它在其他共享上的同步。
        let revoked: Vec<String> = revoke
            .iter()
            .filter(|bid| !grant.contains(bid))
            .cloned()
            .collect();
        state.pool_flows.share_peers(&share_id, &revoked);
    }
    let _guard = acquire_existing_folder_lock(&share_id, &paths, DEFAULT_LOCK_TIMEOUT)?;
    let Some(mut share) = load_share(&state.store, &share_id)? else {
        return Err(PoolError::not_shared());
    };
    #[cfg(any(unix, windows))]
    super::recover::check_not_blocked(&paths)?;
    if share.state == "blocked" && (input.excludes.is_some() || input.use_gitignore.is_some()) {
        return Err(PoolError::blocked(&local));
    }

    if let Some(ref raw_name) = input.name {
        share.name = clean_share_name(Some(raw_name), Path::new(&share.path))?;
    }
    if let Some(ref raw_excludes) = input.excludes {
        share.excludes = validate_excludes(raw_excludes)?;
    }
    if let Some(use_gitignore) = input.use_gitignore {
        share.use_gitignore = use_gitignore;
    }

    let at = now();
    let excludes_json = serde_json::to_string(&share.excludes)
        .map_err(|e| PoolError::internal(format!("序列化排除规则失败：{e}")))?;

    let kept = {
        let mut conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction()
            .map_err(|e| PoolError::internal(format!("开启数据库事务失败：{e}")))?;
        tx.execute(
            "UPDATE pool_shares SET name = ?2, excludes = ?3, use_gitignore = ?4, updated_at = ?5 WHERE id = ?1",
            params![
                share.id,
                share.name,
                excludes_json,
                i64::from(share.use_gitignore),
                at as i64,
            ],
        )
        .map_err(|e| PoolError::internal(format!("更新共享记录失败：{e}")))?;
        for bid in &revoke {
            if !grant.contains(bid) {
                tx.execute(
                    "DELETE FROM pool_grants WHERE share_id = ?1 AND backend_id = ?2",
                    params![share.id, bid],
                )
                .map_err(|e| PoolError::internal(format!("撤销共享授权失败：{e}")))?;
            }
        }
        for bid in &grant {
            tx.execute(
                "INSERT OR IGNORE INTO pool_grants (share_id, backend_id, created_at) VALUES (?1, ?2, ?3)",
                params![share.id, bid, at as i64],
            )
            .map_err(|e| PoolError::internal(format!("保存共享授权失败：{e}")))?;
        }
        let kept = load_share_peers(&tx, &share.id)?;
        tx.commit()
            .map_err(|e| PoolError::internal(format!("提交共享授权失败：{e}")))?;
        kept
    };

    state.pool_flows.grants(&share_id, &kept);
    drop(_guard);

    let effective_revokes: Vec<&String> =
        revoke.iter().filter(|bid| !grant.contains(bid)).collect();
    if effective_revokes.is_empty() {
        super::reverse_notify_catalog(state, None);
    } else {
        for bid in effective_revokes {
            super::reverse_notify_catalog(state, Some(bid));
        }
    }

    let updated = load_share(&state.store, &share_id)?.ok_or_else(PoolError::not_shared)?;
    build_share_view(&state.store, updated)
}

/// 單獨撤銷某台遠端執行內核對指定共享的存取授權（`DELETE /pool/shares/{id}/grants/{target}`）。
pub fn revoke_grant(
    state: &AppState,
    share_id: &str,
    target: &str,
) -> Result<ShareView, PoolError> {
    if !super::a_available() {
        return Err(PoolError::unsupported_platform());
    }
    if !super::frame::valid_id(share_id) || load_share(&state.store, share_id)?.is_none() {
        return Err(PoolError::not_shared());
    }
    let backend_id = normalize_single_peer(state, target)?;
    let kept = {
        let mut conn = state.store.0.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction()
            .map_err(|e| PoolError::internal(format!("开启数据库事务失败：{e}")))?;
        tx.execute(
            "DELETE FROM pool_grants WHERE share_id = ?1 AND backend_id = ?2",
            params![share_id, backend_id],
        )
        .map_err(|e| PoolError::internal(format!("撤销共享授权失败：{e}")))?;
        let kept = load_share_peers(&tx, share_id)?;
        tx.commit()
            .map_err(|e| PoolError::internal(format!("提交撤销授权失败：{e}")))?;
        kept
    };
    state.pool_flows.grants(share_id, &kept);
    super::reverse_notify_catalog(state, Some(&backend_id));
    let updated = load_share(&state.store, share_id)?.ok_or_else(PoolError::not_shared)?;
    build_share_view(&state.store, updated)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::pool::shadow::{isolated_git_cmd, run_git_checked};

    #[test]
    fn own_core_data_and_git_internals_cannot_be_shared() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let own_data = data_dir(&state.store).unwrap();
        let gitmeta = tmp.path().join("project/.git/objects");
        fs::create_dir_all(&gitmeta).unwrap();
        for path in [tmp.path(), own_data.as_path(), gitmeta.as_path()] {
            let error = create(
                &state,
                CreateShareInput {
                    path: path.to_string_lossy().into(),
                    name: None,
                    excludes: vec![],
                    use_gitignore: true,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap_err();
            assert_eq!(error.code, "invalid_path");
        }
        assert!(!own_data.join("pool").exists());
    }

    #[test]
    fn unknown_or_escaping_share_ids_never_create_lock_directories() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let unknown = uuid::Uuid::new_v4().to_string();
        let data = data_dir(&state.store).unwrap();
        for id in [unknown.as_str(), "../../escaped"] {
            assert_eq!(
                update(&state, id, PatchShareInput::default(), Limits::default())
                    .unwrap_err()
                    .code,
                "not_shared"
            );
            assert_eq!(delete(&state, id).unwrap_err().code, "not_shared");
            assert_eq!(
                rebuild(&state, id, Limits::default()).unwrap_err().code,
                "not_shared"
            );
        }
        assert!(!data.join("pool/shares").exists());
        assert!(!data.join("escaped").exists());
    }

    #[test]
    fn share_lifecycle_states_relink_confirm_rebuild_and_disabled_gate() {
        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let share_dir = tmp.path().join("proj-a");
        fs::create_dir_all(&share_dir).unwrap();
        fs::write(share_dir.join("hello.txt"), "v1\n").unwrap();
        fs::write(share_dir.join("secret.key"), "leaked\n").unwrap();

        // 1. 建立共享並產生初始快照。
        let created = create(
            &state,
            CreateShareInput {
                path: share_dir.to_string_lossy().into_owned(),
                name: Some("项目 A".into()),
                excludes: vec!["*.log".into()],
                use_gitignore: true,
                peers: vec!["peer-b".into()],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(created.state, "active");
        assert_eq!(created.epoch, 1);
        assert_eq!(created.peers, vec!["peer-b".to_string()]);
        let head1 = created.head.clone().expect("初始快照必须生成 head");

        // 同路徑或子路徑重複建立被拒絕。
        let sub_dir = share_dir.join("sub");
        fs::create_dir_all(&sub_dir).unwrap();
        for dup in [&share_dir, &sub_dir] {
            let err = create(
                &state,
                CreateShareInput {
                    path: dup.to_string_lossy().into_owned(),
                    name: None,
                    excludes: vec![],
                    use_gitignore: true,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap_err();
            assert_eq!(err.code, "path_conflict");
        }

        // 功能開關關閉時 snapshot_share 不執行，回 disabled。
        if !crate::pool::enabled() {
            let err = snapshot_share(&state, &created.id, Limits::default()).unwrap_err();
            assert_eq!(err.code, "disabled");
        }

        // 2. 暫停後不可快照；加入排除規則並重建歷史（epoch=2，新歷史不含 secret.key 且只有 1 個提交）。
        let paused = update(
            &state,
            &created.id,
            PatchShareInput {
                state: Some("paused".into()),
                excludes: Some(vec!["*.log".into(), "*.key".into()]),
                ..Default::default()
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(paused.state, "paused");
        let err_paused = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap_err();
        assert_eq!(err_paused.code, "paused");

        let rebuilt = rebuild(&state, &created.id, Limits::default()).unwrap();
        assert_eq!(rebuilt.epoch, 2);
        assert_eq!(rebuilt.state, "paused", "重建历史不改变原本的暂停状态");
        let head2 = rebuilt.head.clone().unwrap();
        assert_ne!(head2, head1);
        let data = data_dir(&state.store).unwrap();
        let paths = SharePaths::for_share(&data, &created.id);
        let mut count_cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        count_cmd.args(["rev-list", "--count", "refs/heads/main"]);
        let cnt = String::from_utf8(run_git_checked(count_cmd, "rev-list").unwrap()).unwrap();
        assert_eq!(cnt.trim(), "1", "重建后的影子仓库只应保留新的唯一初始提交");

        // 恢復為 active。
        let resumed = update(
            &state,
            &created.id,
            PatchShareInput {
                state: Some("active".into()),
                ..Default::default()
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(resumed.state, "active");

        // 3. 模擬有待處理寫回衝突的 blocked 狀態：拒絕快照、拒絕取消暫停／恢復、拒絕停止與重建。
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "UPDATE pool_shares SET state = 'blocked' WHERE id = ?1",
                [&created.id],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO pool_transactions
                 (id, share_id, state, new, backend_id, device_id, items, created_at, updated_at)
                 VALUES ('tx-blocked-lifecycle', ?1, 'recovery_required', ?2, 'peer-b', 'dev-b', '[]', 1, 1)",
                params![created.id, head2],
            )
            .unwrap();
        }
        assert_eq!(
            snapshot_share_inner(&state, &created.id, Limits::default())
                .unwrap_err()
                .code,
            "blocked"
        );
        assert_eq!(delete(&state, &created.id).unwrap_err().code, "blocked");
        assert_eq!(
            rebuild(&state, &created.id, Limits::default())
                .unwrap_err()
                .code,
            "blocked"
        );
        assert_eq!(
            update(
                &state,
                &created.id,
                PatchShareInput {
                    state: Some("active".into()),
                    ..Default::default()
                },
                Limits::default(),
            )
            .unwrap_err()
            .code,
            "blocked"
        );

        // 還原為 active 後測試目錄移走 → missing → 重新關聯需 confirm。
        {
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "DELETE FROM pool_transactions WHERE id = 'tx-blocked-lifecycle'",
                [],
            )
            .unwrap();
            conn.execute(
                "UPDATE pool_shares SET state = 'active' WHERE id = ?1",
                [&created.id],
            )
            .unwrap();
        }
        let moved = tmp.path().join("proj-a-moved");
        fs::rename(&share_dir, &moved).unwrap();
        let err_missing = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap_err();
        assert_eq!(err_missing.code, "missing");
        assert_eq!(
            load_share(&state.store, &created.id)
                .unwrap()
                .unwrap()
                .state,
            "missing"
        );
        // missing 時再次快照仍直接回 missing。
        assert_eq!(
            snapshot_share_inner(&state, &created.id, Limits::default())
                .unwrap_err()
                .code,
            "missing"
        );

        // 重新關聯到不同 inode 的新目錄：未帶 confirm 必須回 409 confirm_required。
        let other_dir = tmp.path().join("proj-other");
        fs::create_dir_all(&other_dir).unwrap();
        fs::write(other_dir.join("fresh.txt"), "new dir\n").unwrap();
        let err_confirm = update(
            &state,
            &created.id,
            PatchShareInput {
                path: Some(other_dir.to_string_lossy().into_owned()),
                ..Default::default()
            },
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(err_confirm.code, "confirm_required");
        assert!(err_confirm.message.contains("确认后以此目录为准"));

        // 帶 confirm=true 重新關聯成功並恢復 active。
        let relinked = update(
            &state,
            &created.id,
            PatchShareInput {
                path: Some(other_dir.to_string_lossy().into_owned()),
                confirm: Some(true),
                ..Default::default()
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(relinked.state, "active");
        assert_ne!(relinked.head, rebuilt.head);

        // 4. 停止共享後紀錄與影子倉庫皆移除，但使用者目錄保持完整。
        delete(&state, &created.id).unwrap();
        assert!(load_share(&state.store, &created.id).unwrap().is_none());
        assert!(!paths.shadow_git.exists());
        assert!(other_dir.join("fresh.txt").is_file());
    }

    #[test]
    fn revoking_a_peer_on_one_share_leaves_its_flows_on_other_shares_running() {
        use crate::pool::flows::{Flows, Side, REVOKED};
        use crate::pool::frame::Service;

        let tmp = tempfile::tempdir().unwrap();
        let state = AppState::for_test(tmp.path());
        let mut ids = Vec::new();
        for name in ["proj-a", "proj-b"] {
            let dir = tmp.path().join(name);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("hello.txt"), "v1\n").unwrap();
            let view = authorize(
                &state,
                AuthorizeShareInput {
                    path: dir.to_string_lossy().into_owned(),
                    name: None,
                    excludes: None,
                    use_gitignore: None,
                    grant: vec!["peer-b".into()],
                    revoke: vec![],
                },
                Limits::default(),
            )
            .unwrap();
            assert_eq!(view.peers, vec!["peer-b".to_string()]);
            ids.push(view.id);
        }
        let enter = |share: &str| {
            Flows::enter(
                &state,
                Side::Incoming {
                    credential: None,
                    server: None,
                    backend: "peer-b".into(),
                    share: share.into(),
                    service: Service::UploadPack,
                },
            )
            .unwrap()
        };
        let (on_a, on_b) = (enter(&ids[0]), enter(&ids[1]));

        let view = authorize(
            &state,
            AuthorizeShareInput {
                path: tmp.path().join("proj-a").to_string_lossy().into_owned(),
                name: None,
                excludes: None,
                use_gitignore: None,
                grant: vec![],
                revoke: vec!["peer-b".into()],
            },
            Limits::default(),
        )
        .unwrap();
        assert!(view.peers.is_empty());
        assert_eq!(on_a.reason(), Some(REVOKED));
        // 同一台在另一個共享上的同步不受影響。
        assert_eq!(on_b.reason(), None);
    }

    fn run_user_git(cwd: &Path, home: &Path, args: &[&str]) -> String {
        let mut cmd = isolated_git_cmd(None, home);
        cmd.current_dir(cwd)
            .args([
                "-c",
                "user.name=User Test",
                "-c",
                "user.email=user@test.invalid",
            ])
            .args(args);
        let out = cmd.output().unwrap();
        assert!(
            out.status.success(),
            "git {args:?} 失敗：{} {}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap().trim().to_owned()
    }

    fn hash_tree_bytes(root: &Path) -> Vec<(String, Vec<u8>)> {
        fn walk(base: &Path, dir: &Path, acc: &mut Vec<(String, Vec<u8>)>) {
            let mut entries: Vec<_> = fs::read_dir(dir)
                .unwrap()
                .map(|e| e.unwrap().path())
                .collect();
            entries.sort();
            for p in entries {
                let meta = fs::symlink_metadata(&p).unwrap();
                let rel = p.strip_prefix(base).unwrap().to_string_lossy().into_owned();
                if meta.is_dir() {
                    acc.push((format!("{rel}/"), Vec::new()));
                    walk(base, &p, acc);
                } else {
                    acc.push((rel, fs::read(&p).unwrap()));
                }
            }
        }
        let mut out = Vec::new();
        walk(root, root, &mut out);
        out
    }

    #[test]
    fn branch_lifecycle_independent_origins_same_tree_switch_and_case_mapping() {
        use crate::pool::frame::SyncState;
        use crate::pool::shadow::references;

        let tmp = tempfile::tempdir().unwrap();
        let git_home = tmp.path().join("git-home");
        fs::create_dir_all(&git_home).unwrap();
        let state = AppState::for_test(tmp.path());

        let repo = tmp.path().join("repo-a");
        fs::create_dir_all(&repo).unwrap();
        run_user_git(&repo, &git_home, &["init", "-q", "-b", "feature-a"]);
        fs::write(repo.join("app.txt"), "v1\n").unwrap();
        run_user_git(&repo, &git_home, &["add", "app.txt"]);
        run_user_git(&repo, &git_home, &["commit", "-qm", "init feature-a"]);
        let src_commit_a1 = run_user_git(&repo, &git_home, &["rev-parse", "HEAD"]);
        let git_snap = hash_tree_bytes(&repo.join(".git"));

        // 1. 在 feature-a 建立共享：format=1，影子只有 refs/heads/feature-a，沒有 refs/heads/main。
        let created = create(
            &state,
            CreateShareInput {
                path: repo.to_string_lossy().into_owned(),
                name: Some("分支項目".into()),
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(
            hash_tree_bytes(&repo.join(".git")),
            git_snap,
            "建立共享不得改動來源 .git"
        );
        assert_eq!(created.source.branch.as_deref(), Some("feature-a"));
        assert_eq!(created.source.versioned, Some(true));
        assert_eq!(created.source.sync_state, SyncState::Active);
        let stored = load_share(&state.store, &created.id).unwrap().unwrap();
        assert_eq!(stored.format, 1, "新建共享應寫入 format = 1");
        let data = data_dir(&state.store).unwrap();
        let paths = SharePaths::for_share(&data, &created.id);
        let heads = references(&paths, "refs/heads").unwrap();
        assert_eq!(
            heads.keys().cloned().collect::<Vec<_>>(),
            vec!["refs/heads/feature-a".to_string()],
            "影子倉庫應只有 feature-a，不得建立 main"
        );
        let tip_a1 = created.head.clone().unwrap();

        // 2. 切到 feature-b（檔案內容完全相同）：必須建立獨立無父提交起點、更新資料表並推進 catalog。
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "feature-b"]);
        let probe_b = probe(&state, &created.id, true, || "B".into(), Limits::default()).unwrap();
        assert_eq!(probe_b.source.branch.as_deref(), Some("feature-b"));
        assert_eq!(probe_b.source.versioned, Some(true));
        assert_eq!(probe_b.source.sync_state, SyncState::Active);
        assert!(probe_b.branches, "/check 回應應宣告 branches 能力為 true");
        assert_eq!(
            probe_b.changed,
            Some(true),
            "切換到尚無快照的新分支時 /check 必須回 changed: true"
        );

        let gen_before_b = crate::pool::reverse::catalog_generation(&state);
        let snap_b = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        assert!(
            crate::pool::reverse::catalog_generation(&state) > gen_before_b,
            "切到內容相同的新分支也必須推進 catalog_gen 通知 B"
        );
        let tip_b1 = snap_b.head.unwrap();
        assert_ne!(
            tip_b1, tip_a1,
            "內容相同的新分支也必須是獨立起點，不可共用提交"
        );
        assert_eq!(snap_b.source.branch.as_deref(), Some("feature-b"));
        let mut mb = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        mb.args(["merge-base", &tip_a1, &tip_b1]);
        assert!(
            !mb.status().unwrap().success(),
            "兩個分支不得有共同祖先提交"
        );

        // 3. 切到 feature-c（內容不同）：獨立起點並記錄新內容。
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "feature-c"]);
        fs::write(repo.join("only-c.txt"), "c\n").unwrap();
        let snap_c = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        let tip_c1 = snap_c.head.unwrap();
        assert_ne!(tip_c1, tip_a1);
        assert_ne!(tip_c1, tip_b1);

        // 4. 切回 feature-a（清掉未追蹤的 only-c.txt，使內容與 tip_a1 相同）：
        //    不建立新提交（沿用 tip_a1），但必須更新 pool_shares 目前分支並通知 catalog。
        fs::remove_file(repo.join("only-c.txt")).unwrap();
        run_user_git(&repo, &git_home, &["switch", "-q", "feature-a"]);
        let probe_back_a =
            probe(&state, &created.id, true, || "B".into(), Limits::default()).unwrap();
        assert_eq!(
            probe_back_a.changed,
            Some(true),
            "分支與上次同步的 feature-c 不同時，即使該分支已有快照且檔案未變，/check 也應回 changed: true"
        );
        let gen_before_back = crate::pool::reverse::catalog_generation(&state);
        let snap_back_a = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        assert!(
            !snap_back_a.changed,
            "切回以前同步過且內容未變的分支不應建立新提交"
        );
        assert!(
            crate::pool::reverse::catalog_generation(&state) > gen_before_back,
            "切回既有分支即使未建立新提交也必須推進 catalog_gen 通知 B"
        );
        assert_eq!(snap_back_a.head.as_deref(), Some(tip_a1.as_str()));
        let after_back = load_share(&state.store, &created.id).unwrap().unwrap();
        assert_eq!(after_back.source.branch.as_deref(), Some("feature-a"));
        assert_eq!(after_back.head.as_deref(), Some(tip_a1.as_str()));

        // 5. 在同一分支 feature-a 提交新 commit：接在 tip_a1 後面，且更新 pool_share_branches.source_head。
        fs::write(repo.join("app.txt"), "v2-on-a\n").unwrap();
        run_user_git(&repo, &git_home, &["commit", "-qam", "second on feature-a"]);
        let src_commit_a2 = run_user_git(&repo, &git_home, &["rev-parse", "HEAD"]);
        assert_ne!(src_commit_a2, src_commit_a1);
        let git_snap_a2 = hash_tree_bytes(&repo.join(".git"));
        let snap_a2 = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        assert!(snap_a2.changed);
        let tip_a2 = snap_a2.head.unwrap();
        let mut parent_cmd = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        parent_cmd.args(["rev-parse", &format!("{tip_a2}^")]);
        let parent_oid =
            String::from_utf8(run_git_checked(parent_cmd, "rev-parse parent").unwrap()).unwrap();
        assert_eq!(parent_oid.trim(), tip_a1, "同分支新快照必須接在原 tip 後面");
        assert_eq!(
            hash_tree_bytes(&repo.join(".git")),
            git_snap_a2,
            "快照前後來源 .git 逐檔雜湊必須不變"
        );
        {
            let conn = state.store.0.lock().unwrap();
            let recorded_src: Option<String> = conn
                .query_row(
                    "SELECT source_head FROM pool_share_branches WHERE share_id=?1 AND epoch=1 AND branch='feature-a'",
                    [&created.id],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(recorded_src.as_deref(), Some(src_commit_a2.as_str()));
        }

        // 6. 名稱衝突（feature ↔ feature/x）經由真實切換來源分支觸發歸檔與撤下。
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "feature"]);
        let tip_feat = snapshot_share_inner(&state, &created.id, Limits::default())
            .unwrap()
            .head
            .unwrap();
        run_user_git(&repo, &git_home, &["switch", "-q", "feature-a"]);
        run_user_git(&repo, &git_home, &["branch", "-D", "feature"]);
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "feature/x"]);
        let tip_feat_x = snapshot_share_inner(&state, &created.id, Limits::default())
            .unwrap()
            .head
            .unwrap();
        let heads_now = references(&paths, "refs/heads").unwrap();
        assert!(!heads_now.contains_key("refs/heads/feature"));
        assert_eq!(
            heads_now.get("refs/heads/feature/x").map(String::as_str),
            Some(tip_feat_x.as_str())
        );
        let archives = references(&paths, "refs/tap/archive").unwrap();
        assert!(
            archives.values().any(|oid| oid == &tip_feat),
            "被撤下的 feature 必須歸檔至 refs/tap/archive/"
        );

        // 7. 影子倉庫 core.ignorecase = true 時逐段對應分支名（含 Topic/a -> topic/b 與 Feature -> feature/y）。
        let mut cfg = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        cfg.args(["config", "core.ignorecase", "true"]);
        run_git_checked(cfg, "enable ignorecase").unwrap();

        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "Topic/a"]);
        snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "topic/b"]);
        let mapped_snap = snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        assert_eq!(
            mapped_snap.source.branch.as_deref(),
            Some("Topic/b"),
            "core.ignorecase=true 時 topic/b 應對應為 Topic/b"
        );
        assert!(references(&paths, "refs/heads")
            .unwrap()
            .contains_key("refs/heads/Topic/b"));
        assert_eq!(
            get(&state, &created.id, true)
                .unwrap()
                .share
                .source
                .branch
                .as_deref(),
            Some("Topic/b")
        );
        assert_eq!(
            probe(&state, &created.id, true, || "B".into(), Limits::default())
                .unwrap()
                .changed,
            Some(false)
        );
        // core.ignorecase = true 下 CapFeat ↔ capfeat/y 前綴衝突也能撤下 CapFeat 並發佈為 CapFeat/y。
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "CapFeat"]);
        let tip_cap_feat = snapshot_share_inner(&state, &created.id, Limits::default())
            .unwrap()
            .head
            .unwrap();
        run_user_git(&repo, &git_home, &["switch", "-q", "feature-a"]);
        run_user_git(&repo, &git_home, &["branch", "-D", "CapFeat"]);
        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "capfeat/y"]);
        let cap_conflict_snap =
            snapshot_share_inner(&state, &created.id, Limits::default()).unwrap();
        assert_eq!(
            cap_conflict_snap.source.branch.as_deref(),
            Some("CapFeat/y"),
            "core.ignorecase=true 下 capfeat/y 應對應為 CapFeat/y 並撤下 CapFeat"
        );
        let heads_after_icase = references(&paths, "refs/heads").unwrap();
        assert!(!heads_after_icase.contains_key("refs/heads/CapFeat"));
        assert!(heads_after_icase.contains_key("refs/heads/CapFeat/y"));
        assert!(references(&paths, "refs/tap/archive")
            .unwrap()
            .values()
            .any(|oid| oid == &tip_cap_feat));
    }

    #[test]
    fn source_states_paused_unborn_slash_worktree_subdir_local_corrupt_and_format0() {
        use crate::pool::frame::SyncState;
        use crate::pool::shadow::references;

        let tmp = tempfile::tempdir().unwrap();
        let git_home = tmp.path().join("git-home");
        fs::create_dir_all(&git_home).unwrap();
        let state = AppState::for_test(tmp.path());

        // 1. detached 與 rebase 途中拒絕建立新共享。
        let paused_repo = tmp.path().join("paused-init");
        fs::create_dir_all(&paused_repo).unwrap();
        run_user_git(&paused_repo, &git_home, &["init", "-q", "-b", "main"]);
        fs::write(paused_repo.join("f.txt"), "1\n").unwrap();
        run_user_git(&paused_repo, &git_home, &["add", "f.txt"]);
        run_user_git(&paused_repo, &git_home, &["commit", "-qm", "c1"]);
        run_user_git(&paused_repo, &git_home, &["switch", "-q", "--detach"]);
        let det_err = create(
            &state,
            CreateShareInput {
                path: paused_repo.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(det_err.code, "paused");

        fs::create_dir_all(paused_repo.join(".git/rebase-merge")).unwrap();
        let reb_err = create(
            &state,
            CreateShareInput {
                path: paused_repo.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(reb_err.code, "paused");
        fs::remove_dir_all(paused_repo.join(".git/rebase-merge")).unwrap();

        // 切回分支後可正常建立；之後進入 detached 與 rebase 時 /check、讀取與手動 paused 互不混用。
        run_user_git(&paused_repo, &git_home, &["switch", "-q", "main"]);
        let main_share = create(
            &state,
            CreateShareInput {
                path: paused_repo.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        let tip_main = main_share.head.clone().unwrap();

        run_user_git(&paused_repo, &git_home, &["switch", "-q", "--detach"]);
        fs::write(paused_repo.join("f.txt"), "unsynced-while-detached\n").unwrap();
        let p_det = probe(
            &state,
            &main_share.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap();
        assert_eq!(p_det.source.sync_state, SyncState::PausedDetached);
        assert_eq!(p_det.source.versioned, Some(true));
        assert_eq!(p_det.source.branch, None);
        assert_eq!(p_det.head.as_deref(), Some(tip_main.as_str()));
        assert_eq!(p_det.changed, Some(false));

        let read_det = snapshot_share_inner(&state, &main_share.id, Limits::default()).unwrap();
        assert_eq!(read_det.source.sync_state, SyncState::PausedDetached);
        assert_eq!(read_det.head.as_deref(), Some(tip_main.as_str()));
        assert!(!read_det.changed, "暫停期間讀取不得建立新快照");
        let detail_det = get(&state, &main_share.id, true).unwrap();
        assert_eq!(
            detail_det.share.state, "active",
            "來源 detached 不得改寫使用者手動暫停欄位 state"
        );
        assert_eq!(
            detail_det.share.source.sync_state,
            SyncState::PausedDetached
        );

        // 模擬 rebase 途中。
        fs::create_dir_all(paused_repo.join(".git/rebase-merge")).unwrap();
        let p_reb = probe(
            &state,
            &main_share.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap();
        assert_eq!(p_reb.source.sync_state, SyncState::PausedRebase);
        assert_eq!(p_reb.changed, Some(false));
        assert_eq!(p_reb.head.as_deref(), Some(tip_main.as_str()));
        fs::remove_dir_all(paused_repo.join(".git/rebase-merge")).unwrap();

        // 尚無任何公開分支歷史而來源處於 detached 時，讀取回 paused：「「A」当前不在任何分支上，已暂停同步」。
        let data = data_dir(&state.store).unwrap();
        let main_paths = SharePaths::for_share(&data, &main_share.id);
        let mut del_ref = isolated_git_cmd(Some(&main_paths.shadow_git), &main_paths.git_home);
        del_ref.args(["update-ref", "-d", "refs/heads/main"]);
        run_git_checked(del_ref, "delete main ref").unwrap();
        let no_hist_err =
            snapshot_share_inner(&state, &main_share.id, Limits::default()).unwrap_err();
        assert_eq!(no_hist_err.code, "paused");
        assert!(
            no_hist_err
                .message
                .contains("当前不在任何分支上，已暂停同步"),
            "實際訊息：{}",
            no_hist_err.message
        );

        // 2. 尚無提交（unborn）且帶斜線的分支。
        let unborn = tmp.path().join("unborn-slash");
        fs::create_dir_all(&unborn).unwrap();
        run_user_git(&unborn, &git_home, &["init", "-q", "-b", "topic/unborn/v1"]);
        fs::write(unborn.join("draft.txt"), "draft\n").unwrap();
        let unborn_view = create(
            &state,
            CreateShareInput {
                path: unborn.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(
            unborn_view.source.branch.as_deref(),
            Some("topic/unborn/v1")
        );
        assert_eq!(unborn_view.source.versioned, Some(true));
        assert_eq!(unborn_view.source.sync_state, SyncState::Active);

        // 來源存在 index.lock 時，/check 回「不確定」（changed 為 None）而不報錯；移除鎖後恢復正常。
        let lock_file = unborn.join(".git/index.lock");
        fs::write(&lock_file, "synthetic-git-lock").unwrap();
        let locked_probe = probe(
            &state,
            &unborn_view.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap();
        assert_eq!(
            locked_probe.changed, None,
            "來源持有 index.lock 時 /check 應回 changed: None"
        );
        fs::remove_file(&lock_file).unwrap();
        let unlocked_probe = probe(
            &state,
            &unborn_view.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap();
        assert_eq!(unlocked_probe.changed, Some(false));

        // 3. linked worktree 與共享子資料夾。
        let primary = tmp.path().join("primary-repo");
        fs::create_dir_all(primary.join("packages/sub")).unwrap();
        run_user_git(&primary, &git_home, &["init", "-q", "-b", "trunk"]);
        fs::write(primary.join("packages/sub/mod.rs"), "pub fn f() {}\n").unwrap();
        run_user_git(&primary, &git_home, &["add", "."]);
        run_user_git(&primary, &git_home, &["commit", "-qm", "init"]);
        let wt_dir = tmp.path().join("linked-wt");
        run_user_git(
            &primary,
            &git_home,
            &[
                "worktree",
                "add",
                "-q",
                "-b",
                "wt/branch",
                wt_dir.to_str().unwrap(),
            ],
        );
        let primary_git_before = hash_tree_bytes(&primary.join(".git"));

        let sub_share = create(
            &state,
            CreateShareInput {
                path: primary.join("packages/sub").to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(sub_share.source.branch.as_deref(), Some("trunk"));
        assert_eq!(sub_share.source.versioned, Some(true));

        let wt_share = create(
            &state,
            CreateShareInput {
                path: wt_dir.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(wt_share.source.branch.as_deref(), Some("wt/branch"));
        assert_eq!(wt_share.source.versioned, Some(true));
        assert_eq!(
            hash_tree_bytes(&primary.join(".git")),
            primary_git_before,
            "子資料夾與 worktree 共享不得改動主倉庫 .git"
        );

        // 4. 未使用 Git（Local）：main + versioned=false。
        let plain = tmp.path().join("plain-local");
        fs::create_dir_all(&plain).unwrap();
        fs::write(plain.join("note.txt"), "plain\n").unwrap();
        let plain_share = create(
            &state,
            CreateShareInput {
                path: plain.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        assert_eq!(plain_share.source.branch.as_deref(), Some("main"));
        assert_eq!(plain_share.source.versioned, Some(false));
        assert_eq!(plain_share.source.sync_state, SyncState::Active);

        // 5. 倉庫損壞：快照與 /check 必須停止並回報錯誤（不退回 main、不當成 Local），但清單與詳情為 Unknown 且不失敗。
        fs::write(unborn.join(".git/HEAD"), "corrupt-head-content\n").unwrap();
        let snap_corrupt =
            snapshot_share_inner(&state, &unborn_view.id, Limits::default()).unwrap_err();
        assert_eq!(snap_corrupt.code, "branch_unavailable");
        let probe_corrupt = probe(
            &state,
            &unborn_view.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(probe_corrupt.code, "branch_unavailable");
        let unborn_paths = SharePaths::for_share(&data, &unborn_view.id);
        assert!(
            !references(&unborn_paths, "refs/heads")
                .unwrap()
                .contains_key("refs/heads/main"),
            "觀測失敗絕不可退回建立 main"
        );
        let all_views = list(&state).unwrap();
        let corrupt_in_list = all_views
            .iter()
            .find(|v| v.id == unborn_view.id)
            .expect("損壞倉庫仍應出現在清單中");
        assert_eq!(corrupt_in_list.source.sync_state, SyncState::Unknown);
        assert_eq!(
            get(&state, &unborn_view.id, true)
                .unwrap()
                .share
                .source
                .sync_state,
            SyncState::Unknown
        );

        // 6. format = 0 而且還沒有任何歷史的 Git 專案：/check 回 changed: true；倉庫讀不出來時不升級，也不拍到 main。
        let legacy_dir = tmp.path().join("legacy-git");
        fs::create_dir_all(&legacy_dir).unwrap();
        run_user_git(&legacy_dir, &git_home, &["init", "-q", "-b", "legacy-feat"]);
        let legacy_view = create(
            &state,
            CreateShareInput {
                path: legacy_dir.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: false,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        let legacy_paths = SharePaths::for_share(&data, &legacy_view.id);
        // 將此共享改回升級前的 format = 0 空共享狀態（尚無 head，只有空資料夾）。
        {
            let mut d = isolated_git_cmd(Some(&legacy_paths.shadow_git), &legacy_paths.git_home);
            d.args(["update-ref", "-d", "refs/heads/legacy-feat"]);
            let _ = d.output();
            let mut d2 = isolated_git_cmd(Some(&legacy_paths.shadow_git), &legacy_paths.git_home);
            d2.args(["update-ref", "-d", "refs/heads/main"]);
            let _ = d2.output();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "UPDATE pool_shares SET format=0, branch=NULL, versioned=NULL, head=NULL, applied_commit=NULL WHERE id=?1",
                [&legacy_view.id],
            )
            .unwrap();
            conn.execute(
                "DELETE FROM pool_share_branches WHERE share_id=?1",
                [&legacy_view.id],
            )
            .unwrap();
        }
        let legacy_empty_probe = probe(
            &state,
            &legacy_view.id,
            true,
            || "B".into(),
            Limits::default(),
        )
        .unwrap();
        assert_eq!(
            legacy_empty_probe.changed,
            Some(true),
            "升級前 head 為空的空共享 /check 必須回 changed: true"
        );
        fs::write(legacy_dir.join(".git/HEAD"), "broken-ignored-by-format0\n").unwrap();
        let broken = snapshot_share_inner(&state, &legacy_view.id, Limits::default()).unwrap_err();
        assert_eq!(broken.code, "branch_unavailable");
        assert!(references(&legacy_paths, "refs/heads").unwrap().is_empty());
        let legacy_after = load_share(&state.store, &legacy_view.id).unwrap().unwrap();
        assert_eq!(legacy_after.format, 0);
        assert_eq!(legacy_after.source.versioned, None);
    }

    #[test]
    fn mid_scan_branch_switch_and_switch_back_discarded_via_hook() {
        use crate::pool::shadow::read_head;
        use crate::pool::snapshot::SCAN_HOOK;

        let tmp = tempfile::tempdir().unwrap();
        let git_home = tmp.path().join("git-home");
        fs::create_dir_all(&git_home).unwrap();
        let state = AppState::for_test(tmp.path());

        let repo = tmp.path().join("race-repo");
        fs::create_dir_all(&repo).unwrap();
        run_user_git(&repo, &git_home, &["init", "-q", "-b", "feature-a"]);
        fs::write(repo.join("only_a.txt"), "branch-a\n").unwrap();
        run_user_git(&repo, &git_home, &["add", "only_a.txt"]);
        run_user_git(&repo, &git_home, &["commit", "-qm", "commit a"]);

        run_user_git(&repo, &git_home, &["switch", "-q", "-c", "feature-b"]);
        fs::remove_file(repo.join("only_a.txt")).unwrap();
        fs::write(repo.join("only_b.txt"), "branch-b\n").unwrap();
        run_user_git(&repo, &git_home, &["add", "-A"]);
        run_user_git(&repo, &git_home, &["commit", "-qm", "commit b"]);

        run_user_git(&repo, &git_home, &["switch", "-q", "feature-a"]);
        let created = create(
            &state,
            CreateShareInput {
                path: repo.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        let tip_a0 = created.head.clone().unwrap();
        let data = data_dir(&state.store).unwrap();
        let paths = SharePaths::for_share(&data, &created.id);

        // 1. 掃描途中切走：第 1 輪已掃到 feature-a 的新檔案，掛鉤切到 feature-b；
        //    該輪必須整輪丟棄，重掃 feature-b 後只把 only_b.txt 記到 feature-b，feature-a 的影子提交維持 tip_a0 不變。
        fs::write(repo.join("only_a.txt"), "branch-a-edited\n").unwrap();
        run_user_git(&repo, &git_home, &["commit", "-qam", "edit on a"]);
        let repo_cl = repo.clone();
        let home_cl = git_home.clone();
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let calls_cl = std::sync::Arc::clone(&calls);
        SCAN_HOOK.with(|h| {
            *h.borrow_mut() = Some(Box::new(move |round| {
                calls_cl.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if round == 0 {
                    run_user_git(&repo_cl, &home_cl, &["switch", "-q", "feature-b"]);
                }
            }));
        });
        let res_switch = snapshot_share_inner(&state, &created.id, Limits::default());
        SCAN_HOOK.with(|h| *h.borrow_mut() = None);
        let out_b = res_switch.unwrap();
        assert_eq!(
            calls.load(std::sync::atomic::Ordering::SeqCst),
            2,
            "切走後必須丟棄第 1 輪並重掃第 2 輪"
        );
        assert_eq!(out_b.source.branch.as_deref(), Some("feature-b"));
        assert_eq!(
            read_head(&paths, "feature-a").unwrap().as_deref(),
            Some(tip_a0.as_str()),
            "不得把未完成的掃描寫進 feature-a"
        );
        let tip_b = out_b.head.unwrap();
        let mut ls_b = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        ls_b.args(["ls-tree", "--name-only", &tip_b]);
        let names_b = String::from_utf8(run_git_checked(ls_b, "ls-tree b").unwrap()).unwrap();
        assert_eq!(
            names_b.trim(),
            "only_b.txt",
            "feature-b 快照絕對不得混入 feature-a 的檔案"
        );

        // 2. 掃描途中切走又切回：HEAD 相同但索引檔已重寫，也必須偵測並重掃；連續不穩定回 busy。
        let repo_cl2 = repo.clone();
        let home_cl2 = git_home.clone();
        let calls2 = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let calls2_cl = std::sync::Arc::clone(&calls2);
        SCAN_HOOK.with(|h| {
            *h.borrow_mut() = Some(Box::new(move |round| {
                calls2_cl.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if round == 0 {
                    run_user_git(&repo_cl2, &home_cl2, &["switch", "-q", "feature-a"]);
                    run_user_git(&repo_cl2, &home_cl2, &["switch", "-q", "feature-b"]);
                }
            }));
        });
        let res_bounce = snapshot_share_inner(&state, &created.id, Limits::default());
        SCAN_HOOK.with(|h| *h.borrow_mut() = None);
        assert!(res_bounce.is_ok());
        assert_eq!(
            calls2.load(std::sync::atomic::Ordering::SeqCst),
            2,
            "切走又切回即使 HEAD 相同也必須因索引重寫而重掃"
        );

        // 每一輪都切走又切回 → 超過 MAX_SCAN_RETRIES 回 busy。
        let repo_cl3 = repo.clone();
        let home_cl3 = git_home.clone();
        SCAN_HOOK.with(|h| {
            *h.borrow_mut() = Some(Box::new(move |_| {
                run_user_git(&repo_cl3, &home_cl3, &["switch", "-q", "feature-a"]);
                run_user_git(&repo_cl3, &home_cl3, &["switch", "-q", "feature-b"]);
            }));
        });
        let err_busy = snapshot_share_inner(&state, &created.id, Limits::default());
        SCAN_HOOK.with(|h| *h.borrow_mut() = None);
        assert_eq!(err_busy.unwrap_err().code, "busy");
    }

    #[test]
    #[ignore = "在編譯機單獨量測小型共享與一萬檔在修改前後（format=0 固定 main 對比 format=1 雙重分支觀測）的無變化快照與 /check 中位數耗時"]
    fn benchmark_step4_unchanged_snapshot_and_probe_overhead() {
        for (label, file_count, rounds) in [
            ("小型共享（10 檔）", 10usize, 11usize),
            ("一萬檔共享（10000 檔）", 10_000usize, 7usize),
        ] {
            let tmp = tempfile::tempdir().unwrap();
            let git_home = tmp.path().join("git-home");
            fs::create_dir_all(&git_home).unwrap();
            let state = AppState::for_test(tmp.path());

            let make_repo = |name: &str| -> PathBuf {
                let dir = tmp.path().join(name);
                for i in 0..file_count {
                    let sub = dir.join(format!("d{:02}", i % 100));
                    fs::create_dir_all(&sub).unwrap();
                    fs::write(
                        sub.join(format!("file_{i:05}.txt")),
                        format!("synthetic payload for file {i}\n"),
                    )
                    .unwrap();
                }
                run_user_git(&dir, &git_home, &["init", "-q", "-b", "main"]);
                run_user_git(&dir, &git_home, &["add", "."]);
                run_user_git(&dir, &git_home, &["commit", "-qm", "bench init"]);
                dir
            };

            let repo_v0 = make_repo("repo-v0");
            let repo_v1 = make_repo("repo-v1");

            let view_v0 = create(
                &state,
                CreateShareInput {
                    path: repo_v0.to_string_lossy().into_owned(),
                    name: Some("v0".into()),
                    excludes: vec![],
                    use_gitignore: true,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap();
            {
                let conn = state.store.0.lock().unwrap();
                conn.execute(
                    "UPDATE pool_shares SET format=0, versioned=NULL WHERE id=?1",
                    [&view_v0.id],
                )
                .unwrap();
            }

            let view_v1 = create(
                &state,
                CreateShareInput {
                    path: repo_v1.to_string_lossy().into_owned(),
                    name: Some("v1".into()),
                    excludes: vec![],
                    use_gitignore: true,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap();

            // 預熱 stat-cache（避開同一秒寫入的 racy 規則重新雜湊）。
            std::thread::sleep(std::time::Duration::from_millis(1100));
            assert!(
                !snapshot_share_inner(&state, &view_v0.id, Limits::default())
                    .unwrap()
                    .changed
            );
            assert!(
                !snapshot_share_inner(&state, &view_v1.id, Limits::default())
                    .unwrap()
                    .changed
            );
            assert_eq!(
                probe(&state, &view_v0.id, false, || "B".into(), Limits::default())
                    .unwrap()
                    .changed,
                Some(false)
            );
            assert_eq!(
                probe(&state, &view_v1.id, true, || "B".into(), Limits::default())
                    .unwrap()
                    .changed,
                Some(false)
            );

            let mut snap_v0 = Vec::with_capacity(rounds);
            let mut snap_v1 = Vec::with_capacity(rounds);
            let mut check_v0 = Vec::with_capacity(rounds);
            let mut check_v1 = Vec::with_capacity(rounds);

            for _ in 0..rounds {
                let t0 = std::time::Instant::now();
                let out0 = snapshot_share_inner(&state, &view_v0.id, Limits::default()).unwrap();
                snap_v0.push(t0.elapsed().as_secs_f64() * 1000.0);
                assert!(!out0.changed);

                let t1 = std::time::Instant::now();
                let out1 = snapshot_share_inner(&state, &view_v1.id, Limits::default()).unwrap();
                snap_v1.push(t1.elapsed().as_secs_f64() * 1000.0);
                assert!(!out1.changed);

                let t2 = std::time::Instant::now();
                let p0 =
                    probe(&state, &view_v0.id, false, || "B".into(), Limits::default()).unwrap();
                check_v0.push(t2.elapsed().as_secs_f64() * 1000.0);
                assert_eq!(p0.changed, Some(false));

                let t3 = std::time::Instant::now();
                let p1 =
                    probe(&state, &view_v1.id, true, || "B".into(), Limits::default()).unwrap();
                check_v1.push(t3.elapsed().as_secs_f64() * 1000.0);
                assert_eq!(p1.changed, Some(false));
            }

            let median = |mut v: Vec<f64>| -> f64 {
                v.sort_by(|a, b| a.partial_cmp(b).unwrap());
                v[v.len() / 2]
            };
            let ms_snap0 = median(snap_v0.clone());
            let ms_snap1 = median(snap_v1.clone());
            let ms_chk0 = median(check_v0.clone());
            let ms_chk1 = median(check_v1.clone());
            println!(
                "BENCH {label} 無變化快照: 修改前(format=0)={ms_snap0:.2} ms, 修改後(format=1)={ms_snap1:.2} ms, 差值={:+.2} ms",
                ms_snap1 - ms_snap0
            );
            println!(
                "BENCH {label} /check: 修改前(format=0)={ms_chk0:.2} ms, 修改後(format=1)={ms_chk1:.2} ms, 差值={:+.2} ms",
                ms_chk1 - ms_chk0
            );
        }

        // 量測 GET /pool/shares（shares::list）在 1 個與 10 個 Git 專案共享時 format=0 與 format=1 的中位數。
        for share_count in [1usize, 10usize] {
            let tmp = tempfile::tempdir().unwrap();
            let git_home = tmp.path().join("git-home");
            fs::create_dir_all(&git_home).unwrap();
            let state = AppState::for_test(tmp.path());
            let mut ids = Vec::with_capacity(share_count);
            for idx in 0..share_count {
                let dir = tmp.path().join(format!("list-repo-{idx}"));
                fs::create_dir_all(&dir).unwrap();
                fs::write(dir.join("readme.txt"), "hello\n").unwrap();
                run_user_git(&dir, &git_home, &["init", "-q", "-b", "main"]);
                run_user_git(&dir, &git_home, &["add", "."]);
                run_user_git(&dir, &git_home, &["commit", "-qm", "init"]);
                let created = create(
                    &state,
                    CreateShareInput {
                        path: dir.to_string_lossy().into_owned(),
                        name: Some(format!("項目 {idx}")),
                        excludes: vec![],
                        use_gitignore: true,
                        peers: vec![],
                    },
                    Limits::default(),
                )
                .unwrap();
                ids.push(created.id);
            }

            let rounds = 11usize;
            let _ = list(&state).unwrap();
            let mut list_v1 = Vec::with_capacity(rounds);
            for _ in 0..rounds {
                let t = std::time::Instant::now();
                let res = list(&state).unwrap();
                list_v1.push(t.elapsed().as_secs_f64() * 1000.0);
                assert_eq!(res.len(), share_count);
            }

            {
                let conn = state.store.0.lock().unwrap();
                for id in &ids {
                    conn.execute("UPDATE pool_shares SET format=0 WHERE id=?1", [id])
                        .unwrap();
                }
            }
            let _ = list(&state).unwrap();
            let mut list_v0 = Vec::with_capacity(rounds);
            for _ in 0..rounds {
                let t = std::time::Instant::now();
                let res = list(&state).unwrap();
                list_v0.push(t.elapsed().as_secs_f64() * 1000.0);
                assert_eq!(res.len(), share_count);
            }

            list_v0.sort_by(|a, b| a.partial_cmp(b).unwrap());
            list_v1.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let med0 = list_v0[rounds / 2];
            let med1 = list_v1[rounds / 2];
            println!(
                "BENCH GET /pool/shares ({share_count} 個 Git 共享): 修改前(format=0)={med0:.2} ms, 修改後(format=1)={med1:.2} ms, 差值={:+.2} ms",
                med1 - med0
            );
        }
    }

    #[test]
    fn ensure_branch_capability_covers_all_source_states_and_never_mutates() {
        use crate::pool::shadow::references;

        let tmp = tempfile::tempdir().unwrap();
        let git_home = tmp.path().join("git-home");
        fs::create_dir_all(&git_home).unwrap();
        let state = AppState::for_test(tmp.path());

        // 1. B 支援分支（client_branches == true）：直接通過，不做任何資料庫或檔案系統查詢，也不呼叫 peer_name。
        ensure_branch_capability(&state, "00000000-0000-4000-8000-000000000001", true, || {
            panic!("支援分支的新版 B 不得查詢名稱")
        })
        .expect("B 支援分支時不應做任何查詢");

        // 2. 未使用 Git 的本地資料夾（format = 1, Local）：舊版 B 通過，且不查詢名稱。
        let local_dir = tmp.path().join("plain-dir");
        fs::create_dir_all(&local_dir).unwrap();
        fs::write(local_dir.join("a.txt"), "1\n").unwrap();
        let local_view = create(
            &state,
            CreateShareInput {
                path: local_dir.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        ensure_branch_capability(&state, &local_view.id, false, || {
            panic!("放行時不得查詢名稱")
        })
        .unwrap();
        let p_local = probe(
            &state,
            &local_view.id,
            false,
            || panic!("放行時不得查詢名稱"),
            Limits::default(),
        )
        .unwrap();
        assert!(p_local.branches);
        assert_eq!(p_local.source.versioned, Some(false));

        // 未使用 Git 的 format = 1 共享來源移走後，舊版 B 存取時照舊標記 missing 並通知。
        let moved_local = tmp.path().join("plain-dir-moved");
        fs::rename(&local_dir, &moved_local).unwrap();
        let gen_before_miss = crate::pool::reverse::catalog_generation(&state);
        let miss_err = probe(
            &state,
            &local_view.id,
            false,
            || panic!("目錄遺失時不得查詢名稱"),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(miss_err.code, "missing");
        assert_eq!(
            load_share(&state.store, &local_view.id)
                .unwrap()
                .unwrap()
                .state,
            "missing",
            "舊版 B 遇到來源目錄遺失時必須將共享標記為 missing"
        );
        assert!(
            crate::pool::reverse::catalog_generation(&state) > gen_before_miss,
            "標記 missing 後必須推進 catalog 通知"
        );

        // 3. Git 專案（format = 1）：分支上、detached、rebase 時舊版 B 一律回 unsupported_version，且不改任何資料。
        let repo = tmp.path().join("git-cap");
        fs::create_dir_all(&repo).unwrap();
        run_user_git(&repo, &git_home, &["init", "-q", "-b", "feature-a"]);
        fs::write(repo.join("f.txt"), "v1\n").unwrap();
        run_user_git(&repo, &git_home, &["add", "f.txt"]);
        run_user_git(&repo, &git_home, &["commit", "-qm", "c1"]);
        let git_view = create(
            &state,
            CreateShareInput {
                path: repo.to_string_lossy().into_owned(),
                name: None,
                excludes: vec![],
                use_gitignore: true,
                peers: vec![],
            },
            Limits::default(),
        )
        .unwrap();
        let data = data_dir(&state.store).unwrap();
        let paths = SharePaths::for_share(&data, &git_view.id);
        let refs_before = references(&paths, "refs").unwrap();
        let row_before = load_share(&state.store, &git_view.id).unwrap().unwrap();
        let dot_git_before = hash_tree_bytes(&repo.join(".git"));

        for err in [
            ensure_branch_capability(&state, &git_view.id, false, || "测试机 B".into())
                .unwrap_err(),
            probe(
                &state,
                &git_view.id,
                false,
                || "测试机 B".into(),
                Limits::default(),
            )
            .unwrap_err(),
        ] {
            assert_eq!(err.code, "unsupported_version");
            assert_eq!(err.message, "请先更新「测试机 B」的执行内核");
        }
        assert_eq!(references(&paths, "refs").unwrap(), refs_before);
        assert_eq!(
            load_share(&state.store, &git_view.id)
                .unwrap()
                .unwrap()
                .head,
            row_before.head
        );
        assert_eq!(hash_tree_bytes(&repo.join(".git")), dot_git_before);

        // detached
        run_user_git(&repo, &git_home, &["switch", "-q", "--detach"]);
        let det_err = probe(
            &state,
            &git_view.id,
            false,
            || "测试机 B".into(),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(det_err.code, "unsupported_version");
        assert_eq!(det_err.message, "请先更新「测试机 B」的执行内核");

        // rebase
        fs::create_dir_all(repo.join(".git/rebase-merge")).unwrap();
        let reb_err = probe(
            &state,
            &git_view.id,
            false,
            || "测试机 B".into(),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(reb_err.code, "unsupported_version");
        assert_eq!(reb_err.message, "请先更新「测试机 B」的执行内核");
        fs::remove_dir_all(repo.join(".git/rebase-merge")).unwrap();
        run_user_git(&repo, &git_home, &["switch", "-q", "feature-a"]);

        // 4. index.lock 存在：舊版 B 原樣傳回 busy，不可當成未使用 Git 放行，也不查詢名稱。
        let lock_file = repo.join(".git/index.lock");
        fs::write(&lock_file, "busy").unwrap();
        let busy_err = probe(
            &state,
            &git_view.id,
            false,
            || panic!("觀測失敗時不得查詢名稱"),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(busy_err.code, "busy");
        fs::remove_file(&lock_file).unwrap();

        // 5. 來源損壞：舊版 B 原樣傳回 branch_unavailable，不可當成未使用 Git 放行，也不查詢名稱。
        let saved_head = fs::read(repo.join(".git/HEAD")).unwrap();
        fs::write(repo.join(".git/HEAD"), "corrupted-head\n").unwrap();
        let bad_err = probe(
            &state,
            &git_view.id,
            false,
            || panic!("觀測失敗時不得查詢名稱"),
            Limits::default(),
        )
        .unwrap_err();
        assert_eq!(bad_err.code, "branch_unavailable");
        fs::write(repo.join(".git/HEAD"), saved_head).unwrap();

        // 6. 還沒升級的舊共享：來源由 Git 管理時同樣擋下，升級之後舊版 B 讀不到內容。
        {
            let mut mk_main = isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
            mk_main.args([
                "update-ref",
                "refs/heads/main",
                git_view.head.as_deref().unwrap(),
            ]);
            run_git_checked(mk_main, "seed main").unwrap();
            let conn = state.store.0.lock().unwrap();
            conn.execute(
                "UPDATE pool_shares SET format=0 WHERE id=?1",
                [&git_view.id],
            )
            .unwrap();
        }
        let old = ensure_branch_capability(&state, &git_view.id, false, || "旧版 B".into());
        assert_eq!(old.unwrap_err().code, "unsupported_version");
    }
}
