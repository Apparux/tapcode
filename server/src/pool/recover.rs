//! 接收完成及 Core 啟動共用同一個對帳器。僅在引用已更新、且接收鎖已歸還時寫回。

use super::{
    branch::{self, Guard},
    flows::HALTED,
    frame,
    history::ObservedSource,
    journal::{self, Artifacts, Journal, Phase},
    receive,
    shadow::{self, SharePaths, DEFAULT_LOCK_TIMEOUT},
    shares::{self, ShareRecord},
    snapshot::SnapshotIntent,
    tree_io::{self, Root},
    writeback, Limits, PoolError,
};
use crate::{storage::now, AppState};
use rusqlite::params;
use std::{
    fs,
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};

const WAIT: Duration = Duration::from_secs(10 * 60);
const WAITING: &str = "receive-waiting.json";
const BLOCKED: &str = "writeback-blocked";
/// 來源的倉庫已不是收下這次推送的那一個。
pub(super) const REPLACED: &str = "source_replaced";
/// 舊事務沒有記錄分支，而來源現在由 Git 管理。
pub(super) const LEGACY_SOURCE: &str = "legacy_source_unknown";
/// 日誌已是終態，只差記進資料庫：不算衝突，稍後補記。
const UNRECORDED: &str = "unrecorded";

pub(super) enum RecoveryFailure {
    /// 確定不一致（意圖或日誌格式有誤、共享或世代不符、引用是第三值或損壞、共享根身分已換、歸檔引用已變）。
    Inconsistent(PoolError),
    /// 暫時性失敗（git 無法啟動或執行失敗、資料庫忙碌、一般檔案讀寫或空間錯誤）。
    Transient(PoolError),
}

impl RecoveryFailure {
    pub(super) fn into_pool_error(self) -> PoolError {
        match self {
            Self::Inconsistent(e) | Self::Transient(e) => e,
        }
    }
}

impl From<shadow::RefReadError> for RecoveryFailure {
    fn from(err: shadow::RefReadError) -> Self {
        match err {
            shadow::RefReadError::Transient(e) => Self::Transient(e),
            shadow::RefReadError::Corrupt(e) => Self::Inconsistent(e),
        }
    }
}

pub(super) fn has_block_marker(paths: &SharePaths) -> bool {
    paths.state_dir.join(BLOCKED).try_exists().unwrap_or(true)
        || paths.state_dir.join(WAITING).try_exists().unwrap_or(true)
}

pub(super) fn check_not_blocked(paths: &SharePaths) -> Result<(), PoolError> {
    if has_block_marker(paths) || super::rebuild::file(paths).try_exists().unwrap_or(true) {
        return Err(PoolError::conflict(
            "blocked",
            "共享文件夹有待处理的写回冲突，请先在本机处理",
        ));
    }
    Ok(())
}

/// 檢查是否有尚未結束或待處理（`prepared`／`accepted`／`applying`／`recovery_required`）的寫回事務。
/// 恢復目錄或 `pool_transactions` 任一邊讀取失敗，或存在 `receive-waiting.json`，皆視為有未處理寫回（保守拒絕）。
pub(super) fn has_unhandled_writeback(
    state: &AppState,
    share_id: &str,
    paths: &SharePaths,
) -> bool {
    unhandled_besides(state, share_id, paths, "")
}

/// 寫回停在等來源切換回某個分支、而且沒有別的事要先處理時，回那個分支；一般衝突、背景還在重試、歷史還沒重建完，
/// 或看不出來時都是 `None`。只讀取，不繼續寫回。
pub(super) fn waiting_branch(
    state: &AppState,
    share_id: &str,
    paths: &SharePaths,
) -> Option<String> {
    if super::rebuild::file(paths).try_exists().unwrap_or(true) {
        return None;
    }
    let tx: String = {
        let conn = state.store.0.lock().ok()?;
        conn.query_row(
            "SELECT id FROM pool_transactions
             WHERE share_id=?1 AND state='recovery_required' LIMIT 1",
            [share_id],
            |r| r.get(0),
        )
        .ok()?
    };
    if !frame::valid_id(&tx) || unhandled_besides(state, share_id, paths, &tx) {
        return None;
    }
    let artifacts = Artifacts::new(paths, &tx);
    let j = Journal::validated(&artifacts, share_id, &tx).ok()?;
    let waits = super::resolve::resumable(paths, &artifacts, &j).ok()? == Some(true);
    j.source_branch().filter(|_| waits).map(str::to_owned)
}

/// [`has_unhandled_writeback`]，但不算 `except` 這一筆。
fn unhandled_besides(state: &AppState, share_id: &str, paths: &SharePaths, except: &str) -> bool {
    if paths.state_dir.join(WAITING).try_exists().unwrap_or(true) {
        return true;
    }
    match paths.recovery_dir.try_exists() {
        Err(_) => return true,
        Ok(true) => {
            let Ok(entries) = fs::read_dir(&paths.recovery_dir) else {
                return true;
            };
            for entry in entries {
                let Ok(entry) = entry else {
                    return true;
                };
                let name = entry.file_name();
                let Some(id) = name.to_str().filter(|id| frame::valid_id(id)) else {
                    continue;
                };
                if id == except {
                    continue;
                }
                let Ok(ft) = entry.file_type() else {
                    return true;
                };
                if !ft.is_dir() {
                    continue;
                }
                let artifacts = Artifacts::new(paths, id);
                match artifacts.journal().try_exists() {
                    Err(_) => return true,
                    Ok(false) => continue,
                    Ok(true) => {}
                }
                let Ok(j) = Journal::validated(&artifacts, share_id, id) else {
                    return true;
                };
                if matches!(
                    j.phase,
                    Phase::Prepared | Phase::Accepted | Phase::Applying | Phase::RecoveryRequired
                ) || j.unblock.is_some()
                {
                    return true;
                }
                if artifacts
                    .root
                    .join("resolution.json")
                    .try_exists()
                    .unwrap_or(true)
                {
                    return true;
                }
            }
        }
        Ok(false) => {}
    }
    let Ok(conn) = state.store.0.lock() else {
        return true;
    };
    let db_has: Result<bool, _> = conn.query_row(
        "SELECT EXISTS(
             SELECT 1 FROM pool_transactions
             WHERE share_id = ?1 AND id <> ?2
               AND state IN ('prepared', 'accepted', 'applying', 'recovery_required')
         )",
        [share_id, except],
        |r| r.get(0),
    );
    db_has.unwrap_or(true)
}

/// 停止共享與重建歷史共用的封鎖出口檢查：只有在恢復目錄與資料庫都沒有未結束或待處理的寫回事務時才放行。
pub(super) fn ensure_can_exit_block(
    state: &AppState,
    share_id: &str,
    paths: &SharePaths,
) -> Result<(), PoolError> {
    if has_unhandled_writeback(state, share_id, paths) {
        return Err(PoolError::conflict("blocked", "请先处理写回冲突"));
    }
    Ok(())
}

/// 除了這一筆，還有沒有別的事務停在衝突：它的封鎖不能由這一筆解除。
pub(super) fn other_unresolved(state: &AppState, j: &Journal) -> Result<bool, PoolError> {
    state
        .store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pool_transactions
             WHERE share_id=?1 AND id<>?2 AND state='recovery_required')",
            params![j.share, j.id],
            |r| r.get(0),
        )
        .map_err(PoolError::internal)
}

pub(super) fn restored_state_after_block(paths: &SharePaths, db_state: &str) -> &'static str {
    if db_state == "paused" {
        return "paused";
    }
    if let Ok(raw) = fs::read_to_string(paths.state_dir.join(BLOCKED)) {
        if raw.trim() == "paused" {
            return "paused";
        }
    }
    "active"
}

fn state_of(state: &AppState, id: &str, status: &str) -> Result<(), PoolError> {
    state
        .store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE pool_shares SET state=?2,updated_at=?3 WHERE id=?1",
            params![id, status, now()],
        )
        .map_err(PoolError::internal)?;
    crate::events::notify();
    Ok(())
}

fn block(state: &AppState, paths: &SharePaths, id: &str) -> Result<(), PoolError> {
    // 記下封鎖前的狀態（active / paused）以便重建歷史解除封鎖時恢復原值；DB 若暫時不可寫，仍留下獨立封鎖標記。
    let blocked_path = paths.state_dir.join(BLOCKED);
    let prior = fs::read_to_string(&blocked_path)
        .ok()
        .and_then(|s| match s.trim() {
            "paused" => Some("paused"),
            "active" => Some("active"),
            _ => None,
        })
        .or_else(|| {
            journal::read_json::<String>(&paths.state_dir.join(WAITING))
                .ok()
                .and_then(|s| match s.as_str() {
                    "paused" => Some("paused"),
                    "active" => Some("active"),
                    _ => None,
                })
        })
        .or_else(|| {
            shares::load_share(&state.store, id)
                .ok()
                .flatten()
                .and_then(|s| match s.state.as_str() {
                    "paused" => Some("paused"),
                    "active" => Some("active"),
                    _ => None,
                })
        })
        .unwrap_or("active");
    let body = format!("{prior}\n");
    let newly_blocked = shares::load_share(&state.store, id)
        .ok()
        .flatten()
        .is_some_and(|share| share.state != "blocked");
    let mark = shadow::write_file_atomic(&blocked_path, body.as_bytes(), 0o600);
    let record = state_of(state, id, "blocked");
    // 資料庫沒寫成時狀態還是舊的，下一次會再送：不送，免得重複。
    if newly_blocked && record.is_ok() {
        super::notices::blocked(state, id);
    }
    if mark.is_ok() || record.is_ok() {
        Ok(())
    } else {
        record
    }
}

pub(super) fn fail_closed(state: &AppState, paths: &SharePaths, id: &str) {
    if block(state, paths, id).is_err() {
        // 個別共享連封鎖狀態都無法保存時，不再接受任何核心池請求。
        state
            .pool_recovery_failed
            .store(true, std::sync::atomic::Ordering::Release);
        crate::log_error!("无法封锁共享文件夹 {}，已停止核心池请求", id);
    }
}

fn fail_closed_and_clear_waiting(state: &AppState, paths: &SharePaths, id: &str) {
    // 先寫入封鎖標記（block 會從等待檔讀取原本的 active / paused 狀態），再移除等待檔以免阻斷停止與重建出口。
    fail_closed(state, paths, id);
    if fs::remove_file(paths.state_dir.join(WAITING)).is_ok() {
        let _ = shadow::fsync_dir(&paths.state_dir);
    }
}

pub(super) use shadow::read_head;

/// 清掉上一次接收或寫回中斷時留在來源倉庫的鎖。呼叫者持有目錄鎖與 `receive.lock`，因此不會有還在用鎖的程序。
/// 個別清不掉的只記日誌並保留紀錄，下一次再試，不擋其他恢復。
pub(super) fn clean_source_locks(paths: &SharePaths) {
    let Ok(entries) = fs::read_dir(&paths.recovery_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_str().is_some_and(frame::valid_id)
            && entry.file_type().is_ok_and(|kind| kind.is_dir())
        {
            release_source(&Artifacts::new(paths, &name.to_string_lossy()));
        }
    }
}

fn release_source(artifacts: &Artifacts) {
    if let Err(error) = branch::cleanup(&artifacts.root) {
        crate::log_warn!("无法清除来源仓库的锁，稍后重试：{}", error.code);
    }
}

fn waiting_message(local: &str, j: &Journal) -> String {
    if let Some(branch) = j.source_branch() {
        format!("写回已暂停，请在「{local}」切换回 {branch}")
    } else {
        format!("写回已暂停，「{local}」的文件夹已改为由 Git 管理，与推送时不同")
    }
}

fn belongs(paths: &SharePaths, j: &Journal, seen: &branch::Observation) -> Result<bool, PoolError> {
    Ok(matches!(
        ObservedSource::from_observation(seen, Some(paths))?,
        ObservedSource::Active { branch, versioned, .. }
            if branch == j.source_branch().unwrap_or(j.branch_name())
                && versioned == j.source_branch().is_some()
    ))
}

/// 分支同名，但倉庫是另一個（`.git` 刪掉重建、外層倉庫換掉）。
fn replaced(j: &Journal, seen: &branch::Observation) -> bool {
    j.source
        .as_ref()
        .zip(seen.repository())
        .is_some_and(|(old, now)| !old.same(now))
}

pub(super) fn waiting(state: &AppState, j: &Journal) -> PoolError {
    PoolError::conflict(
        frame::codes::WAITING_BRANCH,
        waiting_message(&super::local_name(state), j),
    )
}

/// 共享的資料夾確定不在了：路徑不存在，或已是另一個目錄（例如磁碟沒有掛載）。讀不到、沒有權限都不算確定。
fn folder_gone(state: &AppState, share: &ShareRecord) -> Result<bool, PoolError> {
    let path = Path::new(&share.path);
    let unreadable = |_| PoolError::conflict("folder_unreadable", "无法读取共享的文件夹");
    match fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(true),
        Err(error) => return Err(unreadable(error)),
        Ok(meta) if !meta.is_dir() => return Ok(true),
        Ok(_) => (),
    }
    match super::snapshot::open_root_identity(path, None, &super::local_name(state)) {
        Ok((_, now)) => Ok(now != share.identity()),
        Err(_) => Err(unreadable(std::io::Error::other(""))),
    }
}

/// 確定來源不在事務的分支上（切到別處，或整個資料夾不在），不是看不出來。
pub(super) fn source_left(error: &PoolError) -> bool {
    error.code == "missing" || off_branch(error)
}

/// 只供顯示：來源目前的分支，以及它不屬於這筆事務的原因。不在事務的分支上，或看不出在哪個分支（別人的 Git 正在
/// 操作、無法讀取）時，磁碟上的檔案不一定屬於這筆事務，不可拿來當成它的目前內容。
pub(super) fn source_now(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    j: &Journal,
) -> (frame::BranchInfo, Option<PoolError>) {
    let gone = match folder_gone(state, share) {
        Ok(false) => None,
        Ok(true) => Some(PoolError::conflict(
            "missing",
            "找不到共享的文件夹，可能尚未挂载",
        )),
        Err(error) => Some(error),
    };
    if gone.is_some() {
        return (Default::default(), gone);
    }
    let seen = branch::observe(Path::new(&share.path), &paths.git_home).and_then(|seen| {
        let info = ObservedSource::from_observation(&seen, Some(paths))?
            .since(share.source.versioned)
            .branch_info();
        let ours = belongs(paths, j, &seen)? || j.unconfirmed(&info) && info.branch.is_some();
        Ok((info, ours))
    });
    match seen {
        Ok((info, true)) => (info, None),
        Ok((info, false)) => (info, Some(waiting(state, j))),
        Err(error) => (Default::default(), Some(error)),
    }
}

/// 停在可以接著做的地方的寫回：等來源切換回去，或處理方式還沒做完。一般衝突、背景正在重試的不算。
fn unfinished_writeback(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<Option<Journal>, PoolError> {
    let retrying = paths.state_dir.join(WAITING).try_exists().unwrap_or(true)
        || super::rebuild::file(paths).try_exists().unwrap_or(true);
    if retrying || share.state != "blocked" && !has_block_marker(paths) {
        return Ok(None);
    }
    let found: Vec<(String, bool)> = {
        let conn = state.store.0.lock().unwrap();
        let mut sql = conn
            .prepare(
                "SELECT id,state='recovery_required' FROM pool_transactions
                 WHERE share_id=?1 AND state IN ('recovery_required','abandoned')",
            )
            .map_err(PoolError::internal)?;
        let rows = sql
            .query_map([&share.id], |r| Ok((r.get(0)?, r.get(1)?)))
            .map_err(PoolError::internal)?;
        rows.collect::<rusqlite::Result<_>>()
            .map_err(PoolError::internal)?
    };
    let unresolved = found.iter().any(|(_, unresolved)| *unresolved);
    let mut ids: Vec<String> = found.into_iter().map(|(id, _)| id).collect();
    if !unresolved {
        // 終態已存、解除封鎖還沒做完：資料庫可能已更新，計畫檔還在。
        for entry in fs::read_dir(&paths.recovery_dir).map_err(PoolError::internal)? {
            let entry = entry.map_err(PoolError::internal)?;
            if entry.path().join("resolution.json").exists() {
                ids.extend(entry.file_name().into_string().ok());
            }
        }
    }
    for id in ids.iter().filter(|id| frame::valid_id(id)) {
        let artifacts = Artifacts::new(paths, id);
        let j = Journal::validated(&artifacts, &share.id, id)?;
        let ready = match super::resolve::resumable(paths, &artifacts, &j)? {
            None => continue,
            Some(false) => true,
            Some(true) => branch::observe(Path::new(&share.path), &paths.git_home)
                .and_then(|seen| belongs(paths, &j, &seen))
                .unwrap_or(false),
        };
        if ready {
            return Ok(Some(j));
        }
    }
    Ok(None)
}

/// 封鎖中的共享給 B 看的狀態：寫回只是在等來源切換回去、而來源現在已經回去時，回封鎖前的狀態，讓 B 連過來；
/// 真正的繼續由 [`continue_waiting`] 做。只觀測，不寫入。
pub(super) fn state_for_peers(state: &AppState, id: &str, paths: &SharePaths) -> &'static str {
    let ready = shares::load_share(&state.store, id).and_then(|share| match share {
        Some(share) => unfinished_writeback(state, &share, paths),
        None => Ok(None),
    });
    match ready {
        Ok(Some(_)) => restored_state_after_block(paths, ""),
        _ => "blocked",
    }
}

/// B 開啟連線時先試一次：中斷的重建先做完；寫回在等來源切換回去，而來源已經回去，就接著做完。做不了的維持原狀，由之後的檢查照常
/// 回封鎖。呼叫者已核對 B 的授權。
pub(super) fn continue_waiting(state: &AppState, id: &str) -> Result<(), PoolError> {
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    let find = || {
        let share = shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)?;
        Ok::<_, PoolError>(unfinished_writeback(state, &share, &paths)?.map(|j| (share, j.id)))
    };
    if super::rebuild::file(&paths)
        .try_exists()
        .map_err(PoolError::internal)?
    {
        let _folder = shadow::acquire_existing_folder_lock(id, &paths, DEFAULT_LOCK_TIMEOUT)?;
        super::rebuild::finish_interrupted(state, id, &paths)?;
    }
    // 沒有要做的就不取鎖。
    if find()?.is_none() {
        return Ok(());
    }
    let _folder = shadow::acquire_existing_folder_lock(id, &paths, DEFAULT_LOCK_TIMEOUT)?;
    let _receive = receive::receive_lock(&paths, Duration::ZERO)?;
    if let Some((share, tx)) = find()? {
        carry_on(state, &share, &paths, &Artifacts::new(&paths, &tx), &tx)?;
    }
    Ok(())
}

/// 接著做一筆停下的寫回，與啟動恢復相同。呼叫者持有目錄鎖與 `receive.lock`。
pub(super) fn carry_on(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    tx: &str,
) -> Result<Option<Journal>, PoolError> {
    clean_source_locks(paths);
    let done = settle_at_startup(state, share, paths, artifacts, tx)?;
    if let Some(j) = done.as_ref().filter(|j| j.finished()) {
        if j.phase != Phase::Abandoned {
            crate::log_info!("已继续完成写回：共享 {}，事务 {}", j.share, j.id);
        }
    }
    Ok(done)
}

/// 取得「來源就在這個事務的分支上」的憑證，並持有來源的鎖。只觀測與取鎖，不動任何來源檔案。
///
/// 倉庫已不是原來那一個時回 [`REPLACED`]，並把 `j.source` 換成現在的倉庫：呼叫者存下日誌、交給使用者決定之後，
/// 使用者選的處理方式才能在新的倉庫上執行。
///
/// 沒有記錄分支的舊事務而來源由 Git 管理時回 [`LEGACY_SOURCE`]，不取鎖。`confirmed` 表示使用者看過目前的檔案並選了
/// 處理方式：把目前的分支與倉庫填進 `j`，由呼叫者核對看過的版本之後、動到來源之前存下日誌。
pub(super) fn claim(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
    confirmed: bool,
) -> Result<Guard, PoolError> {
    let writer = state.pool_flows.write()?;
    let current = std::cell::RefCell::new(None);
    let claimed = branch::claim(
        Path::new(&share.path),
        &paths.git_home,
        &artifacts.root,
        |seen| {
            let now = ObservedSource::from_observation(seen, Some(paths))?.branch_info();
            if j.unconfirmed(&now) {
                let local = super::local_name(state);
                return if !confirmed {
                    Err(PoolError::conflict(
                        LEGACY_SOURCE,
                        format!("「{local}」的文件夹由 Git 管理，但这次推送没有记录分支，写回已停止，请查看文件后选择处理方式"),
                    ))
                } else if now.branch.is_none() {
                    Err(PoolError::conflict(
                        "paused",
                        format!("「{local}」当前不在任何分支上，请先切换到要写入的分支"),
                    ))
                } else {
                    Ok(true)
                };
            }
            if !belongs(paths, j, seen)? {
                return Ok(false);
            }
            if replaced(j, seen) {
                *current.borrow_mut() = seen.repository().cloned();
                return Err(PoolError::conflict(
                    REPLACED,
                    format!(
                        "「{}」的仓库已被更换，写回已停止，请查看文件后选择处理方式",
                        super::local_name(state)
                    ),
                ));
            }
            Ok(true)
        },
    );
    if let Some(current) = current.into_inner() {
        j.source = Some(current);
    }
    if let Some(seen) = claimed.as_ref().ok().and_then(Guard::observation) {
        let now = ObservedSource::from_observation(seen, Some(paths))?.branch_info();
        if j.unconfirmed(&now) {
            j.adopted = now.branch;
            j.source = seen.repository().cloned();
        }
    }
    claimed
        .map(|guard| guard.registered(writer))
        .map_err(|error| {
            if error.code == frame::codes::BRANCH_MISMATCH {
                waiting(state, j)
            } else {
                error
            }
        })
}

/// 來源不在事務的分支上：切換回去之後就能接著做。
pub(super) fn off_branch(error: &PoolError) -> bool {
    [frame::codes::BRANCH_MISMATCH, frame::codes::WAITING_BRANCH].contains(&error.code)
}

/// 停下時的說明與原因：來源不在事務的分支上，等使用者切換回去；其他原因照原文。
pub(super) fn stopped(
    state: &AppState,
    j: &Journal,
    error: &PoolError,
) -> (Option<String>, String) {
    if off_branch(error) {
        (
            Some(frame::codes::WAITING_BRANCH.into()),
            waiting_message(&super::local_name(state), j),
        )
    } else {
        (None, error.message.clone())
    }
}

#[allow(clippy::too_many_arguments)]
fn conflict(
    state: &AppState,
    paths: &SharePaths,
    artifacts: &Artifacts,
    guard: Option<Guard>,
    mut j: Journal,
    head: Option<&str>,
    error: PoolError,
) -> Result<Option<Journal>, PoolError> {
    fail_closed(state, paths, &j.share);
    let (reason, message) = stopped(state, &j, &error);
    j.reason = reason;
    let save = j.transition(artifacts, Phase::RecoveryRequired, Some(message));
    // 狀態已落盤就放開來源的鎖：使用者要能切換分支與處理衝突。
    drop(guard);
    release_source(artifacts);
    let project = j.project(state, head, false);
    if save.is_err() || project.is_err() {
        crate::log_warn!("无法完整保存写回冲突：共享 {}，事务 {}", j.share, j.id);
    }
    if writeback::keep_incoming(paths, artifacts, &j).is_err() {
        crate::log_warn!(
            "无法复制全部待写入文件；版本仍在影子仓库：共享 {}，事务 {}",
            j.share,
            j.id
        );
    }
    crate::log_warn!("共享文件夹写回已停止：共享 {}，事务 {}", j.share, j.id);
    Ok(Some(j))
}

/// 呼叫者持有目錄鎖與 receive.lock。新推送與重啟使用同一套狀態判定。
pub(super) fn settle_with_hook(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    id: &str,
    hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
) -> Result<Option<Journal>, PoolError> {
    reconcile(state, share, paths, artifacts, id, false, hook)
}

/// 啟動時的對帳：別人的 Git 正持有來源的鎖時回 `busy`，由等待重試接手，不記成衝突。
fn settle_at_startup(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    id: &str,
) -> Result<Option<Journal>, PoolError> {
    reconcile(state, share, paths, artifacts, id, true, |_, _| Ok(()))
}

fn reconcile(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    artifacts: &Artifacts,
    id: &str,
    startup: bool,
    hook: impl FnMut(writeback::Point, usize) -> Result<(), PoolError>,
) -> Result<Option<Journal>, PoolError> {
    if !artifacts
        .journal()
        .try_exists()
        .map_err(PoolError::internal)?
    {
        // 沒有日誌就沒有收下：引用是否真的沒動，由知道這次分支與起點的呼叫者核對（`Receive::settle`）。
        release_source(artifacts);
        if artifacts.root.is_dir() && !branch::recorded(&artifacts.root) {
            super::retention::remove_tree(paths, &artifacts.root)?;
        }
        return Ok(None);
    }
    let mut j = Journal::validated(artifacts, &share.id, id)?;
    if j.unblock.is_some() {
        super::abandon::settle(state, paths, artifacts, &mut j).map_err(unrecorded)?;
        release_source(artifacts);
        return Ok(Some(j));
    }
    if super::resolve::resume(state, share, paths, artifacts, &mut j)? {
        return Ok(Some(j));
    }
    if j.phase == Phase::RecoveryRequired {
        release_source(artifacts);
        if j.waiting() {
            super::resolve::finish_writeback(state, share, paths, artifacts, &mut j)?;
        } else {
            j.project(state, None, false)?;
        }
        return Ok(Some(j));
    }
    // 事務只跟自己分支的引用比較，與來源目前在哪個分支無關。
    let head = read_head(paths, j.branch_name())?;
    if j.finished() {
        release_source(artifacts);
        // 恢復可能中斷在 journal 已刷盤、SQLite 摘要尚未更新的窗口。
        let synced_at_head = matches!(j.phase, Phase::Synced | Phase::Resolved)
            && head.as_ref() == Some(j.resolved_head.as_ref().unwrap_or(&j.new))
            && j.epoch == share.epoch;
        j.project(
            state,
            head.as_deref().filter(|_| synced_at_head),
            synced_at_head,
        )
        .map_err(unrecorded)?;
        if j.resolution.is_none() && j.phase != Phase::Abandoned {
            if let Err(error) = super::retention::clear_payload(paths, artifacts) {
                crate::log_warn!("无法清除已结束的写回事务 {}：{}", j.id, error.code);
            }
        }
        return Ok(Some(j));
    }
    if j.phase == Phase::Prepared && head == j.old {
        j.transition(artifacts, Phase::Aborted, None)?;
        release_source(artifacts);
        j.project(state, None, false).map_err(unrecorded)?;
        super::retention::clear_payload(paths, artifacts)?;
        crate::log_info!("未收下共享推送：共享 {}，事务 {}", j.share, j.id);
        return Ok(Some(j));
    }
    j.received |= head.as_ref() == Some(&j.new);
    if head.as_ref() != Some(&j.new) || j.identity != share.identity() || j.epoch != share.epoch {
        return conflict(
            state,
            paths,
            artifacts,
            None,
            j,
            head.as_deref(),
            PoolError::internal("共享分支或目录已变化"),
        );
    }

    let started = Instant::now();
    let mut guard = None;
    let mut held = None;
    let mut occupied = false;
    let result = (|| {
        if j.phase == Phase::Prepared {
            j.transition(artifacts, Phase::Accepted, None)?;
            j.project(state, head.as_deref(), false)?;
        }
        shares::check_share_boundary(&state.store, Path::new(&share.path))?;
        // 引用和对象先持久化并读回核验；断电后才不会出现目录已写回而影子分支仍是旧值。
        super::tree_io::flush_shadow_repo(&paths.shadow_git)?;
        if read_head(paths, j.branch_name())?.as_deref() != Some(&j.new) {
            return Err(PoolError::internal("共享分支持久化核验失败"));
        }
        let mut verify_commit = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
        verify_commit.args(["rev-parse", "--verify", &format!("{}^{{commit}}", j.new)]);
        shadow::run_git_checked(verify_commit, "git rev-parse commit")?;
        let local = super::local_name(state);
        let root = Root::open_with_modes(
            Path::new(&share.path),
            j.identity,
            &local,
            Some(&paths.modes_file),
        )?;
        // 從這裡起才會動來源：清暫存檔與寫入都要先確認來源就在這個事務的分支上。
        let guard: &Guard = guard.insert(
            claim(state, share, paths, artifacts, &mut j, false)
                .inspect_err(|error| occupied = error.code == frame::codes::BUSY)?,
        );
        receive::at("claimed");
        let resume = j.phase == Phase::Applying;
        if resume {
            writeback::clear_interrupted(guard, &root, artifacts, &j)?;
        } else {
            writeback::check_batch(&root, &j.items)?;
            j.transition(artifacts, Phase::Applying, None)?;
            j.project(state, head.as_deref(), false)?;
        }
        guard.verify()?;
        writeback::apply(guard, &root, paths, artifacts, &j, resume, hook)?;
        receive::at("applied");
        guard.verify()?;
        j.transition(artifacts, Phase::Synced, None)?;
        receive::at("synced");
        Ok(())
    })()
    .and_then(|()| {
        // 先放開鎖再通知：對方收到通知就會來查分支，鎖還在時只查得到「未知」。
        if let Some(guard) = guard.take() {
            held = guard.held_ms();
            if guard.release().is_err() {
                release_source(artifacts);
            }
        }
        j.project(state, head.as_deref(), true)
    });
    if let Err(error) = result {
        if startup && occupied {
            return Err(error);
        }
        if j.finished() {
            // 檔案都已寫完並複核過，不能再變回待處理的衝突。鎖隨憑證放開。
            drop(guard);
            release_source(artifacts);
            return Err(unrecorded(error));
        }
        if error.code == HALTED {
            // 進度都在日誌裡。先記下「等待恢復」擋住其他操作，再放開來源的鎖。
            let waiting = paths.state_dir.join(WAITING);
            if !waiting.exists() {
                journal::save_json(&waiting, &share.state)?;
            }
            drop(guard);
            release_source(artifacts);
            crate::log_info!(
                "写回已停在检查点，下次启动时继续：共享 {}，事务 {}",
                j.share,
                j.id
            );
            return Err(error);
        }
        // 對方已經推送成功，不能照「正忙，請稍後重試」轉述。
        let error = if occupied {
            PoolError::conflict(
                frame::codes::BUSY,
                "来源仓库的锁已被其他 Git 操作取代，写回已停止",
            )
        } else {
            error
        };
        return conflict(state, paths, artifacts, guard, j, head.as_deref(), error);
    }
    crate::log_info!(
        "共享文件夹写回完成：共享 {}，事务 {}，{} 项，写回 {} 毫秒，接收检查 {} 毫秒，锁定来源 {} 毫秒",
        j.share,
        j.id,
        j.items.len(),
        started.elapsed().as_millis(),
        j.check_ms,
        held.unwrap_or(0)
    );
    if let Err(error) = super::retention::clear_payload(paths, artifacts) {
        crate::log_warn!("无法清除已结束的写回事务 {}：{}", j.id, error.code);
    }
    // 現場可能又有 A 自己的檔案改動，照常將它們收為下一個 A 快照。不因此否定已成功寫回的事務。
    if let Err(error) = shares::snapshot_locked(state, share, paths, Limits::from_env()) {
        crate::log_warn!("无法复核共享文件夹快照：共享 {}，{}", j.share, error.code);
    }
    Ok(Some(j))
}

pub(super) fn lift_writeback_block(paths: &SharePaths) -> Result<(), PoolError> {
    match fs::remove_file(paths.state_dir.join(BLOCKED)) {
        Ok(()) => shadow::fsync_dir(&paths.state_dir).map_err(PoolError::internal),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(PoolError::internal(error)),
    }
}

/// 解除封鎖並再推送一次清單：反向通道推送的清單照標記判斷，在移除標記之前產生的那一份仍是封鎖。
pub(super) fn lift_and_announce(state: &AppState, paths: &SharePaths) -> Result<(), PoolError> {
    lift_writeback_block(paths)?;
    super::reverse_notify_catalog(state, None);
    Ok(())
}

fn checkpoint_snapshot_checked(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(), RecoveryFailure> {
    if !paths
        .snapshot_intent
        .try_exists()
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
    {
        return Ok(());
    }
    let result: Result<(), RecoveryFailure> = (|| {
        let intent: SnapshotIntent = match journal::read_json_typed(&paths.snapshot_intent) {
            Ok(v) => v,
            Err(journal::ReadJsonError::Io(e)) => {
                return Err(RecoveryFailure::Transient(PoolError::internal(e)));
            }
            Err(journal::ReadJsonError::Corrupt(_)) => {
                return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                    "快照记录格式有误",
                )));
            }
        };
        let target = super::history::Target::from_intent_checked(&share.id, share.epoch, &intent)?;
        if !tree_io::valid_oid(&intent.new)
            || !tree_io::valid_oid(&intent.tree)
            || intent
                .old
                .as_ref()
                .is_some_and(|oid| !tree_io::valid_oid(oid))
        {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "快照记录格式有误",
            )));
        }
        let head = shadow::read_head_typed(paths, target.branch).map_err(RecoveryFailure::from)?;
        let moved = intent
            .identity
            .is_some_and(|identity| identity != share.identity());
        // 加入 Git 且內容沒變時，同名分支可能原本就指向要公開的提交：引用看不出公開了沒有。目錄也還沒換過去（重新
        // 關聯時中斷）就當成尚未公開，照下面還原。
        let undecided = head == intent.old && moved;
        if head.as_ref() == Some(&intent.new) && !undecided {
            if moved {
                return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                    "共享目录已变化，无法恢复快照记录",
                )));
            }
            if intent.kind.is_some() {
                for archive in &intent.archives {
                    archive.finish_checked(paths)?;
                }
            }
            target.commit_checked(state, &intent.new, intent.at)?;
            snapshot_committed(paths).map_err(RecoveryFailure::Transient)?;
        } else if head == intent.old {
            for archive in &intent.archives {
                archive.restore_checked(paths, target.branch, intent.kind.is_some())?;
            }
            // 尚未發布，留著起點識別供同一分支重試。
            clear_snapshot(paths).map_err(RecoveryFailure::Transient)?;
        } else {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "共享分支与快照记录不符，已暂停同步",
            )));
        }
        Ok(())
    })();
    if matches!(result, Err(RecoveryFailure::Inconsistent(_))) {
        fail_closed(state, paths, &share.id);
    }
    result?;
    crate::log_info!("已核对共享快照记录：共享 {}", share.id);
    Ok(())
}

pub(super) fn checkpoint_snapshot(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(), PoolError> {
    checkpoint_snapshot_checked(state, share, paths).map_err(RecoveryFailure::into_pool_error)
}

pub(super) fn snapshot_committed(paths: &SharePaths) -> Result<(), PoolError> {
    match fs::remove_file(paths.snapshot_intent.with_extension("origin")) {
        Ok(()) => (),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        Err(e) => return Err(PoolError::internal(e)),
    }
    clear_snapshot(paths)
}
fn clear_snapshot(paths: &SharePaths) -> Result<(), PoolError> {
    match fs::remove_file(&paths.snapshot_intent) {
        Ok(()) => shadow::fsync_dir(&paths.state_dir).map_err(PoolError::internal),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(PoolError::internal(error)),
    }
}

pub(super) fn unrecorded(error: PoolError) -> PoolError {
    crate::log_warn!("推送结果暂时无法保存，稍后补记：{}", error.message);
    PoolError::conflict(UNRECORDED, "结果暂时无法保存，稍后会自动补上")
}

/// 別人的 Git 正在操作、上一次的接收還有程序沒退出、只差記帳，或執行內核要結束了：狀態不變，之後再做。
pub(super) fn resumable(error: &PoolError) -> bool {
    [frame::codes::BUSY, HALTED, UNRECORDED].contains(&error.code)
}

fn recover_one(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(), RecoveryFailure> {
    // 未結束事務優先；已完成的事務只重建摘要，不觸碰 A 目錄。
    let mut pending = Vec::new();
    let mut terminal = Vec::new();
    for entry in fs::read_dir(&paths.recovery_dir)
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
    {
        let entry = entry.map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        let name = entry.file_name();
        let Some(id) = name.to_str().filter(|id| frame::valid_id(id)) else {
            continue;
        };
        if !entry
            .file_type()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
            .is_dir()
        {
            continue;
        }
        let artifacts = Artifacts::new(paths, id);
        if !artifacts
            .journal()
            .try_exists()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
        {
            // 接收在準備完成前中斷，什麼都沒收下。來源的鎖還沒清掉時連同紀錄留到下次。
            release_source(&artifacts);
            if !branch::recorded(&artifacts.root) {
                super::retention::remove_tree(paths, &artifacts.root)
                    .map_err(RecoveryFailure::Transient)?;
            }
            continue;
        }
        let j = match Journal::validated_typed(&artifacts, &share.id, id) {
            Ok(j) => j,
            Err(journal::ReadJsonError::Io(e)) => {
                return Err(RecoveryFailure::Transient(PoolError::internal(e)));
            }
            Err(journal::ReadJsonError::Corrupt(msg)) => {
                return Err(RecoveryFailure::Inconsistent(PoolError::internal(msg)));
            }
        };
        match j.phase {
            Phase::Prepared | Phase::Accepted | Phase::Applying => pending.push(j.id),
            _ => terminal.push(j),
        }
    }
    if pending.len() > 1 {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "存在多笔未结束的写回事务",
        )));
    }
    let has_recovery_required = terminal.iter().any(|j| j.phase == Phase::RecoveryRequired);
    if has_recovery_required && !pending.is_empty() {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "共享文件夹有待处理的写回冲突",
        )));
    }
    terminal.sort_unstable_by_key(|j| j.updated_at);
    for j in terminal {
        let is_conflict = j.phase == Phase::RecoveryRequired;
        let artifacts = Artifacts::new(paths, &j.id);
        let has_plan = artifacts
            .root
            .join("resolution.json")
            .try_exists()
            .unwrap_or(true);
        settle_at_startup(state, share, paths, &artifacts, &j.id).map_err(|e| {
            if resumable(&e) {
                RecoveryFailure::Transient(e)
            } else if is_conflict || has_plan || !pending.is_empty() {
                RecoveryFailure::Inconsistent(e)
            } else {
                RecoveryFailure::Transient(e)
            }
        })?;
    }
    if let Some(id) = pending.pop() {
        // 有未結束的寫回事務而恢復失敗時，必須保守封鎖以免快照覆寫待寫回內容。
        settle_at_startup(state, share, paths, &Artifacts::new(paths, &id), &id).map_err(|e| {
            if resumable(&e) {
                RecoveryFailure::Transient(e)
            } else {
                RecoveryFailure::Inconsistent(e)
            }
        })?;
    } else if paths
        .state_dir
        .join(BLOCKED)
        .try_exists()
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
    {
        if share.state != "blocked" {
            state_of(state, &share.id, "blocked").map_err(RecoveryFailure::Transient)?;
        }
    } else {
        checkpoint_snapshot_checked(state, share, paths)?;
    }
    let saved = shares::load_share(&state.store, &share.id)
        .map_err(RecoveryFailure::Transient)?
        .ok_or_else(|| RecoveryFailure::Transient(PoolError::not_shared()))?;
    let permanently_blocked = has_recovery_required
        || paths
            .state_dir
            .join(BLOCKED)
            .try_exists()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    let in_waiting = paths
        .state_dir
        .join(WAITING)
        .try_exists()
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    if !permanently_blocked && (saved.state != "blocked" || in_waiting) {
        let head = shadow::read_head_typed(paths, saved.source.branch.as_deref().unwrap_or("main"))
            .map_err(RecoveryFailure::from)?;
        if head != saved.head {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "共享分支与写回记录不一致",
            )));
        }
    }
    Ok(())
}

fn retry_one(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limit: Duration,
) -> Result<(), RecoveryFailure> {
    shares::check_share_boundary(&state.store, Path::new(&share.path))
        .map_err(RecoveryFailure::Inconsistent)?;
    let _folder = shadow::acquire_existing_folder_lock(&share.id, paths, DEFAULT_LOCK_TIMEOUT)
        .map_err(RecoveryFailure::Transient)?;
    let _receive = match receive::receive_lock(paths, Duration::ZERO) {
        Err(error) if error.code == "busy" && !limit.is_zero() => {
            crate::log_info!("正在等待上一次共享接收程序退出：共享 {}", share.id);
            receive::receive_lock(paths, limit).map_err(RecoveryFailure::Transient)?
        }
        result => result.map_err(RecoveryFailure::Transient)?,
    };
    clean_source_locks(paths);
    super::rebuild::resume_checked(state, share, paths)?;
    receive::clean_interrupted_receive(paths).map_err(RecoveryFailure::Transient)?;
    let current = shares::load_share(&state.store, &share.id)
        .map_err(RecoveryFailure::Transient)?
        .ok_or_else(|| RecoveryFailure::Transient(PoolError::not_shared()))?;
    recover_one(state, &current, paths)?;
    let waiting = paths.state_dir.join(WAITING);
    if waiting
        .try_exists()
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
    {
        let old: String = match journal::read_json_typed(&waiting) {
            Ok(v) => v,
            Err(journal::ReadJsonError::Io(e)) => {
                return Err(RecoveryFailure::Transient(PoolError::internal(e)));
            }
            Err(journal::ReadJsonError::Corrupt(_)) => {
                return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                    "接收等待记录格式有误",
                )));
            }
        };
        let blocked: bool = state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM pool_transactions WHERE share_id=?1 AND state='recovery_required')",
                [&share.id],
                |r| r.get(0),
            )
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        if !blocked
            && !paths
                .state_dir
                .join(BLOCKED)
                .try_exists()
                .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
            // 等待前就已封鎖：現在的狀態由剛才的對帳決定，寫回舊值會蓋掉剛解除的封鎖。
            && matches!(old.as_str(), "active" | "paused" | "missing")
        {
            state_of(state, &share.id, &old).map_err(RecoveryFailure::Transient)?;
        }
        fs::remove_file(waiting).map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        shadow::fsync_dir(&paths.state_dir)
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    }
    let data = shares::data_dir(&state.store).map_err(RecoveryFailure::Transient)?;
    shadow::write_pre_receive_hook(
        &paths.shadow_git,
        &data,
        &share.id,
        &shares::server_program_path(),
    )
    .map_err(RecoveryFailure::Transient)?;
    Ok(())
}

/// 暫時做不完的恢復：記下原本的狀態、擋住其他操作，在背景重試到完成為止。
///
/// 接收結束後的對帳也用它：上一次接收的後代還沒退出、結果還存不進資料庫時，不該變成要人工處理的封鎖。
pub(super) fn postpone(
    state: &Arc<AppState>,
    share: ShareRecord,
    paths: SharePaths,
    error: &PoolError,
) -> Result<(), PoolError> {
    if !paths.state_dir.join(WAITING).exists() {
        journal::save_json(&paths.state_dir.join(WAITING), &share.state)?;
    }
    if let Err(err) = state_of(state, &share.id, "blocked") {
        crate::log_warn!("暂时无法写入共享等待状态：共享 {}，{}", share.id, err.code);
    }
    if error.code == "busy" {
        crate::log_warn!("上次的推送仍未结束：共享 {}", share.id);
    } else {
        crate::log_warn!(
            "共享写回恢复暂时失败，稍后重试：共享 {}，{}",
            share.id,
            error.code
        );
    }
    let mut last_reason = error.code.to_string();
    let mut delay = Duration::from_secs(2);
    let state = Arc::clone(state);
    tokio::spawn(async move {
        let mut stop = state.shutdown.subscribe();
        loop {
            tokio::select! {
                _ = stop.wait_for(|stop| *stop) => break,
                _ = tokio::time::sleep(delay) => (),
            }
            let (s, retry_share, retry_paths) = (Arc::clone(&state), share.clone(), paths.clone());
            let result = tokio::task::spawn_blocking(move || {
                retry_one(&s, &retry_share, &retry_paths, Duration::ZERO)
            })
            .await;
            match result {
                Ok(Ok(())) => break,
                Ok(Err(RecoveryFailure::Transient(err))) => {
                    let reason = err.code.to_string();
                    if reason != last_reason {
                        crate::log_warn!("共享写回恢复仍在重试：共享 {}，{}", share.id, reason);
                        last_reason = reason;
                    }
                    delay = (delay * 2).min(Duration::from_secs(30));
                }
                Ok(Err(RecoveryFailure::Inconsistent(_))) | Err(_) => {
                    fail_closed_and_clear_waiting(&state, &paths, &share.id);
                    crate::log_warn!("共享恢复失败：共享 {}", share.id);
                    break;
                }
            }
        }
    });
    Ok(())
}

pub(super) async fn startup(state: Arc<AppState>) -> Result<(), PoolError> {
    // 各共享獨立等鎖，十個殘留的接收不會讓啟動依序等十次。
    let shares = shares::load_all_shares(&state.store)?;
    let data = shares::data_dir(&state.store)?;
    let mut tasks = tokio::task::JoinSet::new();
    for share in shares.into_iter().filter(|s| frame::valid_id(&s.id)) {
        let state = Arc::clone(&state);
        let paths = SharePaths::for_share(&data, &share.id);
        tasks.spawn_blocking(move || (retry_one(&state, &share, &paths, WAIT), share, paths));
    }
    while let Some(result) = tasks.join_next().await {
        let (result, share, paths) = result.map_err(PoolError::internal)?;
        match result {
            Ok(()) => {}
            Err(RecoveryFailure::Transient(error))
                if resumable(&error) || has_unhandled_writeback(&state, &share.id, &paths) =>
            {
                postpone(&state, share, paths, &error)?;
            }
            Err(RecoveryFailure::Transient(error)) => {
                crate::log_warn!("共享恢复暂时失败：共享 {}，{}", share.id, error.code);
            }
            Err(RecoveryFailure::Inconsistent(error)) => {
                fail_closed_and_clear_waiting(&state, &paths, &share.id);
                crate::log_warn!("共享恢复失败：共享 {}，{}", share.id, error.code);
            }
        }
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod snapshot_tests {
    use super::*;
    use crate::pool::writeback::tests::Test;
    use sha2::{Digest, Sha256};
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    fn hash_dir(dir: &Path) -> BTreeMap<String, Vec<u8>> {
        let mut out = BTreeMap::new();
        fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
            for entry in fs::read_dir(cur).unwrap() {
                let entry = entry.unwrap();
                let path = entry.path();
                let rel = path
                    .strip_prefix(base)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned();
                if path.is_dir() {
                    walk(base, &path, out);
                } else if path.is_file() {
                    out.insert(rel, Sha256::digest(fs::read(&path).unwrap()).to_vec());
                }
            }
        }
        walk(dir, dir, &mut out);
        out
    }

    struct Fixture {
        tmp: tempfile::TempDir,
        state: Arc<AppState>,
        id: String,
        paths: SharePaths,
        root: PathBuf,
    }

    impl Fixture {
        fn new() -> Self {
            let tmp = tempfile::tempdir().unwrap();
            let root = tmp.path().join("source");
            fs::create_dir_all(root.join("sub")).unwrap();
            fs::write(root.join("a.txt"), "v1\n").unwrap();
            fs::write(root.join("sub/b.txt"), "nested\n").unwrap();
            let state = AppState::for_test(tmp.path());
            let id = shares::create(
                &state,
                shares::CreateShareInput {
                    path: root.to_str().unwrap().into(),
                    name: None,
                    excludes: vec![],
                    use_gitignore: false,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap()
            .id;
            let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &id);
            Self {
                tmp,
                state,
                id,
                paths,
                root,
            }
        }

        fn share(&self) -> ShareRecord {
            shares::load_share(&self.state.store, &self.id)
                .unwrap()
                .unwrap()
        }

        fn snap(&self) -> Result<(), PoolError> {
            shares::snapshot_share_inner(&self.state, &self.id, Limits::default()).map(|_| ())
        }

        fn git(&self, args: &[&str]) -> String {
            let mut c =
                shadow::isolated_git_cmd(Some(&self.paths.shadow_git), &self.paths.git_home);
            c.args(args);
            let out = c.output().unwrap();
            assert!(
                out.status.success(),
                "{args:?}: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8(out.stdout).unwrap().trim().into()
        }

        fn write_pending_intent(&self) {
            let head = self.share().head.unwrap();
            let tree = self.git(&["rev-parse", &format!("{head}^{{tree}}")]);
            journal::save_json(
                &self.paths.snapshot_intent,
                &serde_json::json!({
                    "old": null,
                    "new": head,
                    "tree": tree,
                    "at": 1
                }),
            )
            .unwrap();
        }

        async fn restart_twice(&self) {
            for _ in 0..2 {
                startup(AppState::for_test(self.tmp.path())).await.unwrap();
            }
        }
    }

    #[test]
    fn third_value_preserves_legacy_intent_and_blocks() {
        let t = Test::new();
        let file = &t.paths.snapshot_intent;
        journal::save_json(file,&serde_json::json!({"old":"1".repeat(40),"new":"2".repeat(40),"tree":"3".repeat(40),"at":1})).unwrap();
        let mut notices = t.state.push.subscribe();
        for _ in 0..2 {
            assert!(checkpoint_snapshot(&t.state, &t.share, &t.paths).is_err());
            assert!(file.exists());
            assert_eq!(
                shares::load_share(&t.state.store, &t.share.id)
                    .unwrap()
                    .unwrap()
                    .state,
                "blocked"
            );
        }
        // 只在轉為封鎖的那一次通知。
        let notice: serde_json::Value = serde_json::from_str(&notices.try_recv().unwrap()).unwrap();
        assert_eq!(notice["event"], "shared_folder");
        assert!(notice["url"]
            .as_str()
            .unwrap()
            .starts_with(&format!("/#/pool/share/{}?server=", t.share.id)));
        assert!(notices.try_recv().is_err());
    }

    #[tokio::test]
    async fn transient_git_failure_with_pending_intent_recovers_without_blocking() {
        let f = Fixture::new();
        let before = hash_dir(&f.root);
        f.write_pending_intent();

        let parked = f.paths.root.join("parked-shadow");
        fs::rename(&f.paths.shadow_git, &parked).unwrap();
        assert!(f.snap().is_err(), "影子倉庫暫時不可讀時同步應報錯");
        assert!(
            !f.paths.state_dir.join(BLOCKED).exists(),
            "暫時性 git 失敗不得寫入封鎖標記"
        );
        assert!(f.paths.snapshot_intent.exists(), "快照意圖應保留待下次重試");
        assert_eq!(f.share().state, "active");

        // 啟動恢復期間影子倉庫仍不可讀，且沒有未處理寫回：不得留下等待或封鎖標記。
        f.restart_twice().await;
        assert!(!f.paths.state_dir.join(BLOCKED).exists());
        assert!(!f.paths.state_dir.join(WAITING).exists());
        assert!(f.paths.snapshot_intent.exists());
        assert_eq!(f.share().state, "active");

        // 故障解除後重啟兩次，自動完成對帳，後續同步、重建、停止全部正常。
        fs::rename(&parked, &f.paths.shadow_git).unwrap();
        f.restart_twice().await;
        assert_eq!(f.share().state, "active");
        assert!(!f.paths.state_dir.join(BLOCKED).exists());
        assert!(!f.paths.snapshot_intent.exists());
        f.snap().unwrap();
        let rebuilt = shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
        assert_eq!(rebuilt.state, "active");
        assert_eq!(rebuilt.epoch, 2);
        f.snap().unwrap();
        shares::delete(&f.state, &f.id).unwrap();
        assert_eq!(hash_dir(&f.root), before);
    }

    #[tokio::test]
    async fn transient_db_busy_with_pending_intent_recovers_without_blocking() {
        let f = Fixture::new();
        let before = hash_dir(&f.root);
        f.write_pending_intent();
        f.state
            .store
            .0
            .lock()
            .unwrap()
            .busy_timeout(Duration::from_millis(10))
            .unwrap();

        let boot_state = AppState::for_test(f.tmp.path());
        boot_state
            .store
            .0
            .lock()
            .unwrap()
            .busy_timeout(Duration::from_millis(10))
            .unwrap();

        let db_path = shares::data_dir(&f.state.store)
            .unwrap()
            .join("tap-code.sqlite3");
        let other = rusqlite::Connection::open(&db_path).unwrap();
        other.execute_batch("BEGIN IMMEDIATE;").unwrap();

        assert!(f.snap().is_err(), "資料庫忙碌時同步應報錯");
        assert!(
            !f.paths.state_dir.join(BLOCKED).exists(),
            "資料庫忙碌不得寫入封鎖標記"
        );
        assert!(f.paths.snapshot_intent.exists(), "快照意圖應保留待下次重試");

        // 啟動恢復遇到資料庫忙碌且無未處理寫回，不得寫入等待或封鎖標記。
        startup(boot_state).await.unwrap();
        assert!(!f.paths.state_dir.join(BLOCKED).exists());
        assert!(!f.paths.state_dir.join(WAITING).exists());
        assert!(f.paths.snapshot_intent.exists());

        other.execute_batch("ROLLBACK;").unwrap();
        drop(other);

        f.restart_twice().await;
        assert_eq!(f.share().state, "active");
        assert!(!f.paths.state_dir.join(BLOCKED).exists());
        assert!(!f.paths.snapshot_intent.exists());
        f.snap().unwrap();
        shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
        f.snap().unwrap();
        shares::delete(&f.state, &f.id).unwrap();
        assert_eq!(hash_dir(&f.root), before);
    }

    #[tokio::test]
    async fn empty_commit_object_does_not_block_and_recovers_via_rebuild_or_delete() {
        for exit_by_rebuild in [true, false] {
            let f = Fixture::new();
            fs::write(f.root.join("a.txt"), "v2\n").unwrap();
            f.snap().unwrap();
            let before = hash_dir(&f.root);

            let head = f.share().head.unwrap();
            let object = f
                .paths
                .shadow_git
                .join("objects")
                .join(&head[..2])
                .join(&head[2..]);
            fs::remove_file(&object).unwrap();
            fs::write(&object, b"").unwrap();

            f.restart_twice().await;
            assert_eq!(f.share().state, "active", "空提交物件重啟後不應封鎖共享");
            assert!(!f.paths.state_dir.join(BLOCKED).exists());
            assert!(!f.paths.state_dir.join(WAITING).exists());
            assert!(f.snap().is_err(), "損壞物件尚未修復前快照應失敗");
            assert_eq!(f.share().state, "active");
            assert!(!f.paths.state_dir.join(BLOCKED).exists());

            if exit_by_rebuild {
                let rebuilt = shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
                assert_eq!(rebuilt.state, "active");
                assert_eq!(rebuilt.epoch, 2);
                f.snap().unwrap();
            }
            shares::delete(&f.state, &f.id).unwrap();
            assert_eq!(hash_dir(&f.root), before);
        }
    }

    #[tokio::test]
    async fn definitive_inconsistencies_block_preserve_intent_and_exit_via_rebuild_or_delete() {
        enum Kind {
            ThirdValue,
            CorruptJson,
            EpochMismatch,
            RootSwapped,
            ArchiveChanged,
            DamagedRef,
        }

        for (kind, paused, exit_by_rebuild) in [
            (Kind::ThirdValue, false, true),
            (Kind::ThirdValue, false, false),
            (Kind::CorruptJson, true, true),
            (Kind::EpochMismatch, false, false),
            (Kind::RootSwapped, false, true),
            (Kind::RootSwapped, false, false),
            (Kind::ArchiveChanged, false, true),
            (Kind::DamagedRef, false, true),
        ] {
            let f = Fixture::new();
            let before = hash_dir(&f.root);
            if paused {
                shares::update(
                    &f.state,
                    &f.id,
                    shares::PatchShareInput {
                        state: Some("paused".into()),
                        ..Default::default()
                    },
                    Limits::default(),
                )
                .unwrap();
            }
            let head = f.share().head.unwrap();
            let tree = f.git(&["rev-parse", &format!("{head}^{{tree}}")]);
            fs::write(
                f.paths.snapshot_intent.with_extension("origin"),
                b"{\"share\":\"old\"}",
            )
            .unwrap();

            match kind {
                Kind::ThirdValue => {
                    journal::save_json(
                        &f.paths.snapshot_intent,
                        &serde_json::json!({
                            "old": "1".repeat(40),
                            "new": "2".repeat(40),
                            "tree": tree,
                            "at": 1
                        }),
                    )
                    .unwrap();
                }
                Kind::CorruptJson => {
                    fs::write(&f.paths.snapshot_intent, b"{corrupt-json").unwrap();
                }
                Kind::EpochMismatch => {
                    journal::save_json(
                        &f.paths.snapshot_intent,
                        &serde_json::json!({
                            "share": f.id,
                            "epoch": 999,
                            "old": null,
                            "new": head,
                            "tree": tree,
                            "at": 1
                        }),
                    )
                    .unwrap();
                }
                Kind::RootSwapped => {
                    let mut wrong_ident = f.share().identity();
                    wrong_ident.ino = wrong_ident.ino.wrapping_add(1);
                    journal::save_json(
                        &f.paths.snapshot_intent,
                        &serde_json::json!({
                            "old": null,
                            "new": head,
                            "tree": tree,
                            "at": 1,
                            "identity": wrong_ident
                        }),
                    )
                    .unwrap();
                }
                Kind::ArchiveChanged => {
                    journal::save_json(
                        &f.paths.snapshot_intent,
                        &serde_json::json!({
                            "branch": "main/sub",
                            "old": null,
                            "new": "2".repeat(40),
                            "tree": tree,
                            "at": 1,
                            "archives": [{
                                "branch": "main",
                                "tip": "4".repeat(40),
                                "id": uuid::Uuid::new_v4()
                            }]
                        }),
                    )
                    .unwrap();
                }
                Kind::DamagedRef => {
                    journal::save_json(
                        &f.paths.snapshot_intent,
                        &serde_json::json!({
                            "old": null,
                            "new": head,
                            "tree": tree,
                            "at": 1
                        }),
                    )
                    .unwrap();
                    fs::write(f.paths.shadow_git.join("refs/heads/main"), b"broken\n").unwrap();
                }
            }

            assert!(checkpoint_snapshot(&f.state, &f.share(), &f.paths).is_err());
            assert!(f.paths.snapshot_intent.exists(), "不一致封鎖時應保留原意圖");
            assert!(f.paths.state_dir.join(BLOCKED).exists());
            assert_eq!(f.share().state, "blocked");
            assert_eq!(f.snap().unwrap_err().code, "blocked");

            if exit_by_rebuild {
                let rebuilt = shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
                let expected_state = if paused { "paused" } else { "active" };
                assert_eq!(rebuilt.state, expected_state);
                assert_eq!(rebuilt.epoch, 2);
                assert!(!f.paths.state_dir.join(BLOCKED).exists());
                assert!(!f.paths.snapshot_intent.exists());
                assert!(!f.paths.snapshot_intent.with_extension("origin").exists());
                if !paused {
                    f.snap().unwrap();
                }
            } else {
                shares::delete(&f.state, &f.id).unwrap();
                assert!(shares::load_share(&f.state.store, &f.id).unwrap().is_none());
            }
            assert_eq!(hash_dir(&f.root), before);
        }
    }

    #[test]
    fn unhandled_writeback_transactions_still_refuse_delete_and_rebuild() {
        // 1. 真正的 recovery_required 寫回衝突：停止與重建一律拒絕。
        let t = Test::new();
        let before = hash_dir(&t.source());
        fs::write(t.source().join("nested/b.txt"), "local conflict").unwrap();
        let expected_after_edit = hash_dir(&t.source());
        assert_ne!(before, expected_after_edit);
        assert_eq!(t.settle(|_, _| Ok(())).phase, Phase::RecoveryRequired);
        assert_eq!(
            shares::delete(&t.state, &t.share.id).unwrap_err().code,
            "blocked"
        );
        assert_eq!(
            shares::rebuild(&t.state, &t.share.id, Limits::default())
                .unwrap_err()
                .code,
            "blocked"
        );
        assert_eq!(hash_dir(&t.source()), expected_after_edit);

        // 2. 僅恢復目錄存在未結束（prepared / accepted / applying）日誌，資料庫無紀錄：仍拒絕。
        for phase in [Phase::Prepared, Phase::Accepted, Phase::Applying] {
            let t = Test::new();
            let mut j = t.j.clone();
            j.phase = phase;
            j.save(&t.artifacts).unwrap();
            fail_closed(&t.state, &t.paths, &t.share.id);
            t.state
                .store
                .0
                .lock()
                .unwrap()
                .execute("DELETE FROM pool_transactions", [])
                .unwrap();
            assert_eq!(
                shares::delete(&t.state, &t.share.id).unwrap_err().code,
                "blocked"
            );
            assert_eq!(
                shares::rebuild(&t.state, &t.share.id, Limits::default())
                    .unwrap_err()
                    .code,
                "blocked"
            );
        }

        // 3. 恢復目錄裡的 journal.json 損壞或讀取失敗（以目錄頂替檔案觸發 EISDIR）：仍拒絕。
        {
            let t = Test::new();
            fail_closed(&t.state, &t.paths, &t.share.id);
            t.state
                .store
                .0
                .lock()
                .unwrap()
                .execute("DELETE FROM pool_transactions", [])
                .unwrap();
            fs::remove_file(t.artifacts.journal()).unwrap();
            fs::create_dir(t.artifacts.journal()).unwrap();
            assert_eq!(
                shares::delete(&t.state, &t.share.id).unwrap_err().code,
                "blocked"
            );
            assert_eq!(
                shares::rebuild(&t.state, &t.share.id, Limits::default())
                    .unwrap_err()
                    .code,
                "blocked"
            );
        }

        // 4. 僅 pool_transactions 存在未處理狀態，恢復目錄為空：仍拒絕。
        for db_state in ["prepared", "accepted", "applying", "recovery_required"] {
            let f = Fixture::new();
            fail_closed(&f.state, &f.paths, &f.id);
            f.state
                .store
                .0
                .lock()
                .unwrap()
                .execute(
                    "INSERT INTO pool_transactions
                     (id, share_id, state, new, backend_id, device_id, items, created_at, updated_at)
                     VALUES (?1, ?2, ?3, ?4, 'b', 'd', '[]', 1, 1)",
                    params![uuid::Uuid::new_v4().to_string(), f.id, db_state, "1".repeat(40)],
                )
                .unwrap();
            assert_eq!(
                shares::delete(&f.state, &f.id).unwrap_err().code,
                "blocked",
                "資料庫狀態 {db_state}"
            );
            assert_eq!(
                shares::rebuild(&f.state, &f.id, Limits::default())
                    .unwrap_err()
                    .code,
                "blocked",
                "資料庫狀態 {db_state}"
            );
        }

        // 5. receive-waiting.json 存在時：仍拒絕停止與重建。
        {
            let f = Fixture::new();
            journal::save_json(&f.paths.state_dir.join(WAITING), &"active").unwrap();
            assert_eq!(shares::delete(&f.state, &f.id).unwrap_err().code, "blocked");
            assert_eq!(
                shares::rebuild(&f.state, &f.id, Limits::default())
                    .unwrap_err()
                    .code,
                "blocked"
            );
        }
    }

    #[tokio::test]
    async fn rebuild_interrupted_at_each_durable_point_recovers_cleanly_after_two_restarts() {
        for point in [
            "staged",
            "intent",
            "old_moved",
            "swapped",
            "sqlite",
            "cleanup",
        ] {
            let f = Fixture::new();
            let before = hash_dir(&f.root);

            // 先製造不一致封鎖與損壞的舊引用，驗證所有中斷點在封鎖修復路徑下同樣安全。
            fs::write(&f.paths.snapshot_intent, b"{corrupt").unwrap();
            fs::write(
                f.paths.snapshot_intent.with_extension("origin"),
                b"{\"old\":1}",
            )
            .unwrap();
            assert!(checkpoint_snapshot(&f.state, &f.share(), &f.paths).is_err());
            fs::write(f.paths.shadow_git.join("refs/heads/main"), b"broken\n").unwrap();
            assert_eq!(f.share().state, "blocked");

            crate::pool::rebuild::INTERRUPT.with(|p| p.set(point));
            let err = shares::rebuild(&f.state, &f.id, Limits::default());
            crate::pool::rebuild::INTERRUPT.with(|p| p.set(""));
            assert!(err.is_err(), "中斷點 {point} 應觸發中斷");

            f.restart_twice().await;

            if point == "staged" {
                // rebuild.json 尚未落盤：舊狀態完整保留且可再次重建。
                assert_eq!(f.share().epoch, 1, "{point}");
                assert_eq!(f.share().state, "blocked", "{point}");
                assert!(f.paths.shadow_git.is_dir(), "{point}");
                assert!(f.paths.state_dir.join(BLOCKED).exists(), "{point}");
                assert!(f.paths.snapshot_intent.exists(), "{point}");

                let rebuilt = shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
                assert_eq!(rebuilt.epoch, 2, "{point}");
                assert_eq!(rebuilt.state, "active", "{point}");
            }

            assert_eq!(f.share().epoch, 2, "{point}");
            assert_eq!(f.share().state, "active", "{point}");
            assert!(f.paths.shadow_git.is_dir(), "{point}");
            assert!(!crate::pool::rebuild::file(&f.paths).exists(), "{point}");
            assert!(!f.paths.state_dir.join(BLOCKED).exists(), "{point}");
            assert!(!f.paths.snapshot_intent.exists(), "{point}");
            assert!(
                !f.paths.snapshot_intent.with_extension("origin").exists(),
                "{point}"
            );
            for entry in fs::read_dir(&f.paths.root).unwrap() {
                let name = entry.unwrap().file_name().to_string_lossy().into_owned();
                assert!(
                    !name.starts_with("shadow-old-"),
                    "{point} 殘留舊備份目錄 {name}"
                );
                if point != "staged" {
                    assert!(
                        !name.starts_with("shadow-rebuild-"),
                        "{point} 殘留暫存目錄 {name}"
                    );
                }
            }
            if point != "staged" {
                for entry in fs::read_dir(&f.paths.state_dir).unwrap() {
                    let name = entry.unwrap().file_name().to_string_lossy().into_owned();
                    assert!(
                        !name.starts_with(".snapshot-rebuild-")
                            && !name.starts_with(".stat-cache-rebuild-"),
                        "{point} 殘留重建暫存檔 {name}"
                    );
                }
            }
            f.snap().unwrap();
            f.git(&["fsck", "--full"]);
            assert_eq!(hash_dir(&f.root), before, "{point}");
        }
    }

    #[test]
    fn failed_rebuild_snapshot_cleans_up_temp_intent_and_origin() {
        let f = Fixture::new();
        let before = hash_dir(&f.root);
        let old_head = f.share().head;

        // 在新影子快照已寫出 .origin 與 .json 之後中斷，驗證錯誤分支將其一併清理。
        crate::pool::history::INTERRUPT.with(|p| p.set("intent"));
        let res = shares::rebuild(&f.state, &f.id, Limits::default());
        crate::pool::history::INTERRUPT.with(|p| p.set(""));
        assert!(res.is_err());

        assert_eq!(f.share().epoch, 1);
        assert_eq!(f.share().head, old_head);
        for entry in fs::read_dir(&f.paths.root).unwrap() {
            let name = entry.unwrap().file_name().to_string_lossy().into_owned();
            assert!(!name.starts_with("shadow-rebuild-"), "殘留 {name}");
        }
        for entry in fs::read_dir(&f.paths.state_dir).unwrap() {
            let name = entry.unwrap().file_name().to_string_lossy().into_owned();
            assert!(
                !name.starts_with(".snapshot-rebuild-")
                    && !name.starts_with(".stat-cache-rebuild-"),
                "state/ 不得殘留 {name}"
            );
        }
        assert_eq!(hash_dir(&f.root), before);
    }

    #[tokio::test]
    async fn block_marker_with_active_db_row_reports_blocked_in_views_and_reconciles_on_startup() {
        let f = Fixture::new();
        assert_eq!(f.share().state, "active");
        shadow::write_file_atomic(&f.paths.state_dir.join(BLOCKED), b"active\n", 0o600).unwrap();

        // 資料庫仍是 active，但列表與詳情查詢都必須顯示為 blocked。
        assert_eq!(f.share().state, "active");
        let listed = shares::list(&f.state).unwrap();
        assert_eq!(listed[0].state, "blocked");
        let detail = shares::get(&f.state, &f.id, true).unwrap();
        assert_eq!(detail.share.state, "blocked");

        // 啟動恢復後，資料庫本身也同步為 blocked。
        f.restart_twice().await;
        assert_eq!(f.share().state, "blocked");
        assert_eq!(shares::list(&f.state).unwrap()[0].state, "blocked");
        assert_eq!(
            shares::get(&f.state, &f.id, true).unwrap().share.state,
            "blocked"
        );
    }

    #[tokio::test]
    async fn pending_writeback_with_transient_startup_failure_blocks_via_waiting_and_auto_recovers()
    {
        let cases = [
            (Phase::Prepared, "corrupt", false, false),
            (Phase::Prepared, "unreadable", true, false),
            (Phase::Accepted, "corrupt", false, true),
            (Phase::Accepted, "unreadable", false, false),
            (Phase::Applying, "corrupt", true, false),
            (Phase::Applying, "unreadable", false, false),
        ];

        let mut jobs = tokio::task::JoinSet::new();
        for (phase, broken, paused, hold_across_first_retry) in cases {
            jobs.spawn(async move {
                let t = Test::new();
                let mut j = t.j.clone();
                j.phase = phase;
                j.save(&t.artifacts).unwrap();

                if paused {
                    t.state
                        .store
                        .0
                        .lock()
                        .unwrap()
                        .execute(
                            "UPDATE pool_shares SET state = 'paused' WHERE id = ?1",
                            [&t.share.id],
                        )
                        .unwrap();
                }

                let stream = t.paths.streams_dir.join(uuid::Uuid::new_v4().to_string());
                fs::create_dir_all(&stream).unwrap();
                let record = stream.join("git-scratch.json");
                if broken == "corrupt" {
                    fs::write(&record, b"").unwrap();
                } else {
                    fs::create_dir(&record).unwrap();
                }

                let show = |what: &str| -> Option<String> {
                    let mut c =
                        shadow::isolated_git_cmd(Some(&t.paths.shadow_git), &t.paths.git_home);
                    c.args(["show", &format!("refs/heads/main:{what}")]);
                    let o = c.output().unwrap();
                    o.status
                        .success()
                        .then(|| String::from_utf8(o.stdout).unwrap())
                };
                assert_eq!(show("a.txt").as_deref(), Some("new a"));
                assert_eq!(show("z.txt").as_deref(), Some("new z"));
                let source_before = hash_dir(&t.source());

                let boot = AppState::for_test(t.dir.path());
                startup(Arc::clone(&boot)).await.unwrap();

                // 有未完成寫回且啟動遇到暫時失敗：必須走 receive-waiting.json 擋住同步，不得用永久封鎖標記。
                assert!(
                    t.paths.state_dir.join(WAITING).exists(),
                    "{phase:?}/{broken} 應寫入 receive-waiting.json"
                );
                assert!(
                    !t.paths.state_dir.join(BLOCKED).exists(),
                    "{phase:?}/{broken} 不得寫入永久封鎖標記"
                );
                assert_eq!(
                    shares::get(&boot, &t.share.id, true).unwrap().share.state,
                    "blocked",
                    "{phase:?}/{broken} 查詢應顯示封鎖"
                );
                assert_eq!(
                    shares::snapshot_share_inner(&boot, &t.share.id, Limits::default())
                        .unwrap_err()
                        .code,
                    "blocked",
                    "{phase:?}/{broken} 重啟後同步必須被擋住"
                );
                assert_eq!(show("a.txt").as_deref(), Some("new a"));
                assert_eq!(show("z.txt").as_deref(), Some("new z"));
                assert_eq!(hash_dir(&t.source()), source_before);

                // 驗證背景迴圈遇到暫時失敗不會跳出：撐過第一次重試後故障才解除，仍能自動完成寫回。
                if hold_across_first_retry {
                    tokio::time::sleep(Duration::from_millis(2400)).await;
                    assert!(
                        t.paths.state_dir.join(WAITING).exists(),
                        "故障未解除前應持續保留 receive-waiting.json 並繼續重試"
                    );
                }

                shadow::remove_dir_safe(&stream).unwrap();

                let deadline = Instant::now() + Duration::from_secs(15);
                while t.paths.state_dir.join(WAITING).exists() {
                    assert!(
                        Instant::now() < deadline,
                        "{phase:?}/{broken} 等待背景自動完成寫回逾時"
                    );
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }

                let expected_state = if paused { "paused" } else { "active" };
                let after = shares::load_share(&boot.store, &t.share.id)
                    .unwrap()
                    .unwrap();
                assert_eq!(after.state, expected_state, "{phase:?}/{broken}");
                assert!(!t.paths.state_dir.join(BLOCKED).exists());
                assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"new a");
                assert_eq!(fs::read(t.source().join("nested/b.txt")).unwrap(), b"new b");
                assert_eq!(fs::read(t.source().join("z.txt")).unwrap(), b"new z");
                assert_eq!(show("a.txt").as_deref(), Some("new a"));
                assert_eq!(show("z.txt").as_deref(), Some("new z"));
                assert_eq!(
                    Journal::validated(&t.artifacts, &t.share.id, &t.j.id)
                        .unwrap()
                        .phase,
                    Phase::Synced
                );
            });
        }
        while let Some(res) = jobs.join_next().await {
            res.unwrap();
        }
    }

    #[test]
    fn delete_waits_for_exiting_receive_and_cleans_interrupted_rebuild_repositories() {
        // 接收程序即將退出時，停止共享應等待鎖釋放而非立即回 busy。
        {
            let f = Fixture::new();
            let before = hash_dir(&f.root);
            let paths = f.paths.clone();
            let (tx, rx) = std::sync::mpsc::channel();
            let holder = std::thread::spawn(move || {
                let lock = receive::receive_lock(&paths, Duration::ZERO).unwrap();
                tx.send(()).unwrap();
                std::thread::sleep(Duration::from_millis(120));
                drop(lock);
            });
            rx.recv().unwrap();
            shares::delete(&f.state, &f.id).expect("停止共享應等待接收鎖釋放");
            holder.join().unwrap();
            assert_eq!(hash_dir(&f.root), before);
        }

        // 有未完成的重建（意圖可讀與意圖損壞兩種情況）時，停止共享一併清除重建與舊備份影子倉庫及暫存檔。
        for corrupt_intent in [false, true] {
            let f = Fixture::new();
            let before = hash_dir(&f.root);
            crate::pool::rebuild::INTERRUPT.with(|p| p.set("old_moved"));
            assert!(shares::rebuild(&f.state, &f.id, Limits::default()).is_err());
            crate::pool::rebuild::INTERRUPT.with(|p| p.set(""));

            let intent_path = crate::pool::rebuild::file(&f.paths);
            let parsed: crate::pool::rebuild::Intent = journal::read_json(&intent_path).unwrap();
            let suffix = parsed.suffix.clone();
            assert!(f
                .paths
                .root
                .join(format!("shadow-rebuild-{suffix}.git"))
                .is_dir());
            assert!(f
                .paths
                .root
                .join(format!("shadow-old-{suffix}.git"))
                .is_dir());
            fs::write(
                f.paths
                    .state_dir
                    .join(format!(".stat-cache-rebuild-{suffix}")),
                b"{}",
            )
            .unwrap();
            fs::write(
                f.paths
                    .state_dir
                    .join(format!(".snapshot-rebuild-{suffix}.json")),
                b"{}",
            )
            .unwrap();
            fs::write(
                f.paths
                    .state_dir
                    .join(format!(".snapshot-rebuild-{suffix}.origin")),
                b"{}",
            )
            .unwrap();
            if corrupt_intent {
                fs::write(&intent_path, b"{corrupt-rebuild-intent").unwrap();
            }

            shares::delete(&f.state, &f.id).unwrap();
            assert!(!f.paths.shadow_git.exists());
            assert!(!intent_path.exists());
            for entry in fs::read_dir(&f.paths.root).unwrap() {
                let name = entry.unwrap().file_name().to_string_lossy().into_owned();
                assert!(
                    !name.starts_with("shadow-rebuild-") && !name.starts_with("shadow-old-"),
                    "停止共享後不得殘留重建影子倉庫：{name}（corrupt={corrupt_intent}）"
                );
            }
            for entry in fs::read_dir(&f.paths.state_dir).unwrap() {
                let name = entry.unwrap().file_name().to_string_lossy().into_owned();
                assert!(
                    !name.starts_with(".snapshot-rebuild-")
                        && !name.starts_with(".stat-cache-rebuild-"),
                    "停止共享後不得殘留重建暫存檔：{name}（corrupt={corrupt_intent}）"
                );
            }
            assert_eq!(hash_dir(&f.root), before);
        }
    }

    #[tokio::test]
    async fn waiting_file_cleared_on_startup_inconsistency_and_preserves_paused_state() {
        // 等待期間資料庫已是 blocked，原狀態 paused 僅存在於 receive-waiting.json；
        // 下次啟動若直接遇到確定不一致（含快照意圖損壞與分支引用不符兩種路徑），必須先將 paused 寫入封鎖標記再移除等待檔，
        // 之後可重建（恢復為 paused）或停止共享。
        for (by_corrupt_intent, paused, exit_by_rebuild) in [
            (true, true, true),
            (false, true, true),
            (true, false, false),
        ] {
            let f = Fixture::new();
            let before = hash_dir(&f.root);
            let prior = if paused { "paused" } else { "active" };
            journal::save_json(&f.paths.state_dir.join(WAITING), &prior).unwrap();
            state_of(&f.state, &f.id, "blocked").unwrap();

            if by_corrupt_intent {
                fs::write(&f.paths.snapshot_intent, b"{corrupt-intent").unwrap();
            } else {
                fs::write(f.paths.shadow_git.join("refs/heads/main"), b"broken\n").unwrap();
            }

            startup(AppState::for_test(f.tmp.path())).await.unwrap();
            assert!(
                !f.paths.state_dir.join(WAITING).exists(),
                "啟動確定不一致封鎖後必須移除 receive-waiting.json"
            );
            assert!(f.paths.state_dir.join(BLOCKED).exists());
            assert_eq!(f.share().state, "blocked");

            if exit_by_rebuild {
                let rebuilt = shares::rebuild(&f.state, &f.id, Limits::default()).unwrap();
                assert_eq!(rebuilt.state, prior, "重建後應恢復等待前的原狀態");
                assert_eq!(f.share().state, prior);
                assert!(!f.paths.state_dir.join(BLOCKED).exists());
            } else {
                shares::delete(&f.state, &f.id).unwrap();
                assert!(shares::load_share(&f.state.store, &f.id).unwrap().is_none());
            }
            assert_eq!(hash_dir(&f.root), before);
        }
    }
}
