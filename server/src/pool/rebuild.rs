//! 重建是唯一更換 shadow.git 世代的操作。先落盤交換意圖，SQLite 序號提交後才清舊倉庫。
//!
//! 手動重建與舊共享（`format = 0`）的自動升級共用同一段：都照目前觀測到的來源分支建立新世代。
use super::{
    frame, history, journal,
    recover::{self, RecoveryFailure},
    retention,
    shadow::{self, SharePaths},
    shares::{self, ShareRecord},
    tree_io, Limits, PoolError,
};
use crate::{storage::now, AppState};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use std::{fs, path::PathBuf, time::Duration};

pub(super) const REBUILT: &str = "共享历史已重建";
/// 等正在傳輸的 Git 退出多久；超過就不更換，下次再試。
const DRAIN: Duration = Duration::from_secs(5);

fn default_true() -> bool {
    true
}

#[derive(Deserialize, Serialize)]
pub(super) struct Intent {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_head: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub restored_state: Option<String>,
    #[serde(default = "default_true")]
    pub old_readable: bool,
    #[serde(default = "default_true")]
    pub had_main: bool,
    /// 舊影子倉庫目前的分支；沒有這個欄位的舊意圖是 `main`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old_branch: Option<String>,
    /// 重建前後的格式；沒有這兩個欄位的舊意圖不改格式。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old_format: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<u64>,

    pub suffix: String,
    pub epoch: u64,
    pub old: Option<String>,
    pub head: Option<String>,
}

#[cfg(test)]
thread_local! {
    pub(super) static INTERRUPT: std::cell::Cell<&'static str> = const { std::cell::Cell::new("") };
}

pub(super) fn checkpoint(_point: &str) -> Result<(), PoolError> {
    #[cfg(test)]
    if INTERRUPT.with(|p| p.get() == _point) {
        return Err(PoolError::internal("模拟重建中断"));
    }
    Ok(())
}

pub(super) fn file(paths: &SharePaths) -> PathBuf {
    paths.state_dir.join("rebuild.json")
}

/// 照目前觀測到的來源建立新世代並換上，`epoch` 加一。呼叫者持有目錄鎖與 `receive.lock`，並已收尾前一次重建。
/// `keep` 是觸發這次重建的傳輸，不取消它。
///
/// `upgrade`：由使用者以外的動作觸發的升級。任何一處讀不準就不做，舊影子倉庫、世代與格式都不變；手動重建則是舊影子
/// 倉庫損壞時的出口。
pub(super) fn renew(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
    keep: Option<&str>,
    upgrade: bool,
) -> Result<(), PoolError> {
    recover::ensure_can_exit_block(state, &share.id, paths)?;
    if upgrade {
        recover::check_not_blocked(paths)?;
    }
    discard_orphans(paths);
    let had_main = retention::checked_dir(paths, &paths.shadow_git)?.is_some();
    if share.state == "missing" {
        return Err(PoolError::missing(&super::local_name(state)));
    }
    let restored_state = recover::restored_state_after_block(paths, &share.state).to_string();
    let old_branch = share.source.branch.as_deref().unwrap_or("main");
    let (old, old_readable) = match had_main.then(|| shadow::read_head(paths, old_branch)) {
        Some(Ok(head)) => (head, true),
        Some(Err(error)) if upgrade => return Err(error),
        None if upgrade => return Err(PoolError::internal("找不到原影子仓库")),
        _ => (None, false),
    };
    shares::check_share_boundary(&state.store, std::path::Path::new(&share.path))?;

    let suffix = uuid::Uuid::new_v4().to_string();
    let mut stage = paths.clone();
    stage.shadow_git = paths.root.join(format!("shadow-rebuild-{suffix}.git"));
    stage.stat_cache = paths
        .state_dir
        .join(format!(".stat-cache-rebuild-{suffix}"));
    stage.snapshot_intent = paths
        .state_dir
        .join(format!(".snapshot-rebuild-{suffix}.json"));
    let prepared = shares::first_snapshot(state, share, share.epoch + 1, &stage, limits).and_then(
        |snapshot| {
            // 決定升級之後 `.git` 才不見：不能當成使用者要改成本地歷史，這次作廢，之後再試。
            let versioned = matches!(
                snapshot.0,
                history::ObservedSource::Active {
                    versioned: true,
                    ..
                }
            );
            if upgrade && !versioned {
                return Err(PoolError::busy());
            }
            tree_io::flush_shadow_repo(&stage.shadow_git)?;
            // 意圖落盤之前先請讀取中的 Git 離開：之後舊影子倉庫就會被移走。
            if !state
                .pool_flows
                .close_others(&share.id, keep, REBUILT, DRAIN)
            {
                return Err(PoolError::busy());
            }
            Ok(snapshot)
        },
    );
    let (source, outcome) = match prepared {
        Ok(prepared) => prepared,
        Err(error) => {
            discard(paths, &suffix);
            return Err(error);
        }
    };
    checkpoint("staged")?;
    let target = source
        .target(&share.id, share.epoch + 1)
        .ok_or_else(|| PoolError::internal("重建历史缺少目标分支"))?;
    let intent = Intent {
        branch: Some(target.branch.into()),
        versioned: target.versioned,
        source_head: target.source_head.map(str::to_owned),
        share: Some(share.id.clone()),
        restored_state: Some(restored_state),
        old_readable,
        had_main,
        old_branch: Some(old_branch.into()),
        old_format: Some(share.format),
        format: Some(1),
        suffix,
        epoch: share.epoch,
        old,
        head: outcome.head,
    };
    journal::save_json(&file(paths), &intent)?;
    checkpoint("intent")?;
    resume(state, share, paths)?;
    super::reverse_notify_catalog(state, None);
    Ok(())
}

/// 舊共享第一次以新世代的歷史提供之後，觸發的那次傳輸不能接著做：對方手上還是舊世代，要先重新取得。
pub(super) fn rebuilt() -> PoolError {
    PoolError::conflict("rebuilt", "共享历史已重建，需要重新取得")
}

/// 由 Git 管理、還沒照分支記錄的共享：原本固定記在 `main` 的歷史不屬於任何分支，重建一次。成功時回 [`rebuilt`]。
/// 呼叫者持有目錄鎖與 `receive.lock`，並已核對對方的授權。
pub(super) fn upgrade(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    limits: Limits,
    keep: Option<&str>,
) -> PoolError {
    recover::clean_source_locks(paths);
    match renew(state, share, paths, limits, keep, true) {
        Ok(()) => {
            crate::log_info!("共享历史已升级为按分支记录：共享 {}", share.id);
            rebuilt()
        }
        Err(error) => error,
    }
}

/// 接著做完中斷的重建（B 開啟連線時）。做完後對方手上的是舊世代，回 [`rebuilt`]。呼叫者持有目錄鎖。
pub(super) fn finish_interrupted(
    state: &AppState,
    id: &str,
    paths: &SharePaths,
) -> Result<(), PoolError> {
    let _receive = super::receive::receive_lock(paths, Duration::ZERO)?;
    let load =
        || shares::load_share(&state.store, id).and_then(|s| s.ok_or_else(PoolError::not_shared));
    let share = load()?;
    if let Err(error) = resume_checked(state, &share, paths) {
        if matches!(error, RecoveryFailure::Inconsistent(_)) {
            recover::fail_closed(state, paths, id);
        }
        return Err(error.into_pool_error());
    }
    if load()?.epoch == share.epoch {
        return Ok(());
    }
    super::reverse_notify_catalog(state, None);
    Err(rebuilt())
}

pub(super) fn resume(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(), PoolError> {
    resume_checked(state, share, paths).map_err(RecoveryFailure::into_pool_error)
}

pub(super) fn resume_checked(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(), RecoveryFailure> {
    let file = file(paths);
    if !file
        .try_exists()
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?
    {
        // 意圖落盤之前中斷的暫存倉庫沒有人引用。
        discard_orphans(paths);
        return Ok(());
    }
    let intent: Intent = match journal::read_json_typed(&file) {
        Ok(v) => v,
        Err(journal::ReadJsonError::Io(e)) => {
            return Err(RecoveryFailure::Transient(PoolError::internal(e)));
        }
        Err(journal::ReadJsonError::Corrupt(_)) => {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "重建历史记录格式有误",
            )));
        }
    };
    if !frame::valid_id(&intent.suffix)
        || intent.epoch.checked_add(1).is_none()
        || ![intent.epoch, intent.epoch + 1].contains(&share.epoch)
        || intent.head.as_ref().is_some_and(|s| !tree_io::valid_oid(s))
        // 重建與格式在同一筆交易更新：世代沒變時格式也不該變。
        || share.epoch == intent.epoch && intent.old_format.is_some_and(|old| old != share.format)
    {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "重建历史记录格式有误",
        )));
    }
    let branch = intent.branch.as_deref().unwrap_or("main");
    if intent.share.as_ref().is_some_and(|id| id != &share.id) {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "重建记录与共享文件夹不符",
        )));
    }
    let staged = format!("shadow-rebuild-{}.git", intent.suffix);
    let saved = format!("shadow-old-{}.git", intent.suffix);
    let mut interim = paths.clone();
    interim.shadow_git = paths.root.join(&staged);
    let backup = paths.root.join(&saved);
    let has_stage = retention::checked_dir(paths, &interim.shadow_git)
        .map_err(RecoveryFailure::Transient)?
        .is_some();
    let has_main = retention::checked_dir(paths, &paths.shadow_git)
        .map_err(RecoveryFailure::Transient)?
        .is_some();
    let has_backup = retention::checked_dir(paths, &backup)
        .map_err(RecoveryFailure::Transient)?
        .is_some();
    #[cfg(unix)]
    let folder = fs::File::open(&paths.root)
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    #[cfg(windows)]
    let folder = super::win_fs::open_dir_writable_path(&paths.root)
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    if has_stage {
        let stage_head =
            shadow::read_head_typed(&interim, branch).map_err(RecoveryFailure::from)?;
        if share.epoch != intent.epoch || stage_head != intent.head || (has_backup && has_main) {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "重建历史的影子仓库状态有误",
            )));
        }
        if has_main {
            if intent.old_readable {
                let old_branch = intent.old_branch.as_deref().unwrap_or("main");
                let current_old =
                    shadow::read_head_typed(paths, old_branch).map_err(RecoveryFailure::from)?;
                if current_old != intent.old {
                    return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                        "共享分支已变化，无法重建历史",
                    )));
                }
            }
            tree_io::move_exclusive(&folder, "shadow.git", &folder, &saved)
                .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
            checkpoint("old_moved").map_err(RecoveryFailure::Transient)?;
        } else if intent.had_main && !has_backup {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "找不到原影子仓库",
            )));
        }
        tree_io::move_exclusive(&folder, &staged, &folder, "shadow.git")
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        shadow::fsync_dir(&paths.root)
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        checkpoint("swapped").map_err(RecoveryFailure::Transient)?;
    } else if !has_main || (share.epoch == intent.epoch && intent.had_main && !has_backup) {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "找不到重建的影子仓库",
        )));
    }
    let main_head = shadow::read_head_typed(paths, branch).map_err(RecoveryFailure::from)?;
    if main_head != intent.head {
        return Err(RecoveryFailure::Inconsistent(PoolError::internal(
            "重建历史后的分支不匹配",
        )));
    }
    let _ = fs::remove_file(&paths.stat_cache);
    if share.epoch == intent.epoch {
        let next_state = intent
            .restored_state
            .as_deref()
            .unwrap_or(if share.state == "blocked" {
                "active"
            } else {
                share.state.as_str()
            });
        let mut conn = state.store.0.lock().unwrap();
        let tx = conn
            .transaction()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        let at = now();
        let updated = tx
            .execute(
                "UPDATE pool_shares SET epoch=?2,head=?3,applied_commit=?3,state=?4,updated_at=?5,
                 format=COALESCE(?6,format) WHERE id=?1 AND epoch=?7 AND format=?8",
                params![
                    share.id,
                    intent.epoch + 1,
                    intent.head,
                    next_state,
                    at,
                    intent.format,
                    intent.epoch,
                    share.format
                ],
            )
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        if updated != 1 {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "共享历史版本已变化",
            )));
        }
        if let Some(tip) = &intent.head {
            history::Target {
                share: &share.id,
                epoch: intent.epoch + 1,
                branch,
                versioned: intent.versioned,
                source_head: intent.source_head.as_deref(),
            }
            .project_checked(&tx, tip, at)?;
        }
        tx.commit()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        drop(conn);
        crate::events::notify();
    }
    checkpoint("sqlite").map_err(RecoveryFailure::Transient)?;
    retention::remove_tree(paths, &backup).map_err(RecoveryFailure::Transient)?;
    for (prefix, ext) in [
        (".stat-cache-rebuild-", ""),
        (".snapshot-rebuild-", ".json"),
        (".snapshot-rebuild-", ".origin"),
    ] {
        let artifact = paths
            .state_dir
            .join(format!("{prefix}{}{ext}", intent.suffix));
        if fs::symlink_metadata(&artifact).is_ok_and(|meta| meta.is_file()) {
            fs::remove_file(artifact)
                .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        }
    }
    recover::snapshot_committed(paths).map_err(RecoveryFailure::Transient)?;
    recover::lift_writeback_block(paths).map_err(RecoveryFailure::Transient)?;
    checkpoint("cleanup").map_err(RecoveryFailure::Transient)?;
    fs::remove_file(file).map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    shadow::fsync_dir(&paths.state_dir)
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
    Ok(())
}

/// 只刪這一次的暫存倉庫與暫存檔。
fn discard(paths: &SharePaths, suffix: &str) {
    let _ = retention::remove_tree(
        paths,
        &paths.root.join(format!("shadow-rebuild-{suffix}.git")),
    );
    for name in [
        format!(".stat-cache-rebuild-{suffix}"),
        format!(".snapshot-rebuild-{suffix}.json"),
        format!(".snapshot-rebuild-{suffix}.origin"),
    ] {
        let _ = fs::remove_file(paths.state_dir.join(name));
    }
}

/// 沒有意圖時清掉中斷留下的暫存倉庫。`shadow-old-*` 可能是僅存的舊歷史，不在這裡刪。
fn discard_orphans(paths: &SharePaths) {
    for suffix in collect_rebuild_suffixes(paths) {
        discard(paths, &suffix);
    }
}

fn collect_rebuild_suffixes(paths: &SharePaths) -> std::collections::BTreeSet<String> {
    let mut suffixes = std::collections::BTreeSet::new();
    if let Ok(intent) = journal::read_json_typed::<Intent>(&file(paths)) {
        if frame::valid_id(&intent.suffix) {
            suffixes.insert(intent.suffix);
        }
    }
    if let Ok(entries) = fs::read_dir(&paths.root) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            let id = s
                .strip_prefix("shadow-rebuild-")
                .or_else(|| s.strip_prefix("shadow-old-"))
                .and_then(|rest| rest.strip_suffix(".git"));
            if let Some(id) = id.filter(|id| frame::valid_id(id)) {
                suffixes.insert(id.to_owned());
            }
        }
    }
    if let Ok(entries) = fs::read_dir(&paths.state_dir) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(s) = name.to_str() else { continue };
            let id = s.strip_prefix(".stat-cache-rebuild-").or_else(|| {
                s.strip_prefix(".snapshot-rebuild-").and_then(|rest| {
                    rest.strip_suffix(".json")
                        .or_else(|| rest.strip_suffix(".origin"))
                })
            });
            if let Some(id) = id.filter(|id| frame::valid_id(id)) {
                suffixes.insert(id.to_owned());
            }
        }
    }
    suffixes
}

/// 停止共享前先核對所有重建途中的影子倉庫路徑安全性（沿用 `retention::checked_dir`）。
pub(super) fn check_artifacts_safe(paths: &SharePaths) -> Result<(), PoolError> {
    for suffix in collect_rebuild_suffixes(paths) {
        retention::checked_dir(
            paths,
            &paths.root.join(format!("shadow-rebuild-{suffix}.git")),
        )?;
        retention::checked_dir(paths, &paths.root.join(format!("shadow-old-{suffix}.git")))?;
    }
    Ok(())
}

/// 停止共享時先清除重建途中的影子倉庫與暫存檔，最後才刪 `rebuild.json`。
pub(super) fn clean_artifacts(paths: &SharePaths) -> Result<(), PoolError> {
    for suffix in collect_rebuild_suffixes(paths) {
        retention::remove_tree(
            paths,
            &paths.root.join(format!("shadow-rebuild-{suffix}.git")),
        )?;
        retention::remove_tree(paths, &paths.root.join(format!("shadow-old-{suffix}.git")))?;
        for (prefix, ext) in [
            (".stat-cache-rebuild-", ""),
            (".snapshot-rebuild-", ".json"),
            (".snapshot-rebuild-", ".origin"),
        ] {
            let artifact = paths.state_dir.join(format!("{prefix}{suffix}{ext}"));
            if fs::symlink_metadata(&artifact).is_ok_and(|meta| meta.is_file()) {
                let _ = fs::remove_file(artifact);
            }
        }
    }
    let intent_file = file(paths);
    if fs::symlink_metadata(&intent_file).is_ok_and(|meta| meta.is_file()) {
        let _ = fs::remove_file(intent_file);
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::{snapshot, writeback::tests::Test};
    use super::*;

    #[test]
    fn restart_completes_swap_before_removing_the_old_repository() {
        let t = Test::new();
        let data = shares::data_dir(&t.state.store).unwrap();
        let suffix = uuid::Uuid::new_v4().to_string();
        let mut next = t.paths.clone();
        next.shadow_git = t.paths.root.join(format!("shadow-rebuild-{suffix}.git"));
        next.snapshot_intent = t
            .paths
            .state_dir
            .join(format!(".snapshot-rebuild-{suffix}.json"));
        let old = t.paths.root.join(format!("shadow-old-{suffix}.git"));
        shadow::init_shadow_repo(
            "main",
            &next.shadow_git,
            &next.git_home,
            &data,
            &t.share.id,
            std::path::Path::new("/bin/true"),
        )
        .unwrap();
        let snapshot = snapshot::take_snapshot(
            crate::pool::history::Target::main(&t.share.id, t.share.epoch + 1),
            &t.source(),
            t.share.identity(),
            &[],
            t.share.use_gitignore,
            &next,
            &shares::snapshot_author(&t.state),
            "Test",
            Limits::default(),
        )
        .unwrap();
        journal::save_json(
            &file(&t.paths),
            &Intent {
                branch: None,
                versioned: None,
                source_head: None,
                share: None,
                restored_state: None,
                old_readable: true,
                had_main: true,
                old_branch: None,
                old_format: None,
                format: None,
                suffix,
                epoch: t.share.epoch,
                old: recover::read_head(&t.paths, "main").unwrap(),
                head: snapshot.head.clone(),
            },
        )
        .unwrap();
        fs::rename(&t.paths.shadow_git, &old).unwrap();
        assert!(!t.paths.shadow_git.exists());
        resume(&t.state, &t.share, &t.paths).unwrap();
        assert!(!old.exists());
        assert!(!file(&t.paths).exists());
        let updated = shares::load_share(&t.state.store, &t.share.id)
            .unwrap()
            .unwrap();
        assert_eq!(updated.epoch, t.share.epoch + 1);
        assert_eq!(updated.head, snapshot.head);
        assert!(t.artifacts.backup("a.txt").exists());
        assert_eq!(fs::read(t.source().join("a.txt")).unwrap(), b"old a");
    }
}
