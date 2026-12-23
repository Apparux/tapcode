//! 只管理 Core 私有的恢復檔；共享的來源路徑永遠不是刪除參數。
use super::{
    frame,
    journal::{Artifacts, Journal},
    shadow::{self, SharePaths},
    shares, PoolError,
};
use crate::{storage::now, AppState};
use std::{
    fs,
    io::ErrorKind,
    path::{Component, Path, PathBuf},
    sync::Arc,
    time::Duration,
};

pub(super) const KEEP_MS: u64 = 30 * 24 * 60 * 60 * 1000;
/// 保留期背景清理等待單一共享目錄鎖的上限：短暫等快照或背景整理放鎖，避免一遇瞬時競爭就跳過整小時，
/// 同時設短上限以免被長事務拖住其餘共享的清理。
const SWEEP_LOCK_TIMEOUT: Duration = Duration::from_secs(2);

/// 每個元件都必須是實體目錄，且 canonicalize 不可改變共享根或刪除目標。
pub(super) fn checked_dir(paths: &SharePaths, target: &Path) -> Result<Option<PathBuf>, PoolError> {
    let bad = || PoolError::conflict("unsafe_artifact", "恢复目录位置有误，未清除文件");
    let relative = target.strip_prefix(&paths.root).map_err(|_| bad())?;
    if relative.as_os_str().is_empty()
        || !relative
            .components()
            .all(|p| matches!(p, Component::Normal(_)))
    {
        return Err(bad());
    }
    let id = paths
        .root
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| frame::valid_id(s))
        .ok_or_else(bad)?;
    let data = paths.root.ancestors().nth(3).ok_or_else(bad)?;
    let canonical_data = data.canonicalize().map_err(PoolError::internal)?;
    #[cfg(windows)]
    let canonical_data = PathBuf::from(
        crate::winpath::strip_verbatim(&canonical_data.to_string_lossy()).into_owned(),
    );
    let mut current = canonical_data;
    for part in [Path::new("pool"), Path::new("shares"), Path::new(id)]
        .into_iter()
        .chain(relative.iter().map(Path::new))
    {
        current.push(part);
        #[cfg(unix)]
        match fs::symlink_metadata(&current) {
            Ok(meta) if meta.is_dir() && crate::system::access::only_effective_mine(&meta) => (),
            Ok(_) => return Err(bad()),
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(PoolError::internal(error)),
        }
        #[cfg(windows)]
        match fs::symlink_metadata(&current) {
            Ok(meta) if meta.is_dir() => {
                if !crate::system::access::verify_private_path(&current, true).unwrap_or(false) {
                    return Err(bad());
                }
            }
            Ok(_) => return Err(bad()),
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(PoolError::internal(error)),
        }
    }
    let resolved = current.canonicalize().map_err(PoolError::internal)?;
    #[cfg(windows)]
    let same = crate::winpath::comparison_key(&resolved.to_string_lossy())
        == crate::winpath::comparison_key(&current.to_string_lossy());
    #[cfg(not(windows))]
    let same = resolved == current;
    if !same {
        return Err(bad());
    }
    Ok(Some(current))
}

pub(super) fn remove_tree(paths: &SharePaths, target: &Path) -> Result<(), PoolError> {
    if let Some(path) = checked_dir(paths, target)? {
        #[cfg(unix)]
        {
            use rustix::fs::{self as fd, AtFlags, FileType};
            let parent = tree_open_absolute(path.parent().unwrap())?;
            let leaf = path
                .file_name()
                .and_then(|part| part.to_str())
                .ok_or_else(|| PoolError::internal("恢复目录名称有误"))?;
            let opened = super::tree_io::directory(&parent, leaf).map_err(PoolError::internal)?;
            let device = fd::fstat(&parent).map_err(PoolError::internal)?.st_dev;
            fn clear(dir: &std::os::fd::OwnedFd, dev: u64) -> Result<(), PoolError> {
                if fd::fstat(dir).map_err(PoolError::internal)?.st_dev as u64 != dev {
                    return Err(PoolError::conflict(
                        "unsafe_artifact",
                        "恢复目录含有单独挂载的卷，未清除该卷",
                    ));
                }
                for leaf in super::snapshot::read_dir_entries(dir)? {
                    let leaf = leaf.as_c_str();
                    let raw = fd::statat(dir, leaf, AtFlags::SYMLINK_NOFOLLOW)
                        .map_err(PoolError::internal)?;
                    if super::tree_io::kind(&raw) == FileType::Directory {
                        let child = fd::openat(
                            dir,
                            leaf,
                            fd::OFlags::RDONLY
                                | fd::OFlags::DIRECTORY
                                | fd::OFlags::NOFOLLOW
                                | fd::OFlags::CLOEXEC,
                            fd::Mode::empty(),
                        )
                        .map_err(PoolError::internal)?;
                        let actual = fd::fstat(&child).map_err(PoolError::internal)?;
                        if (raw.st_dev, raw.st_ino) != (actual.st_dev, actual.st_ino) {
                            return Err(PoolError::conflict("unsafe_artifact", "恢复目录已变化"));
                        }
                        clear(&child, dev)?;
                        fd::unlinkat(dir, leaf, AtFlags::REMOVEDIR).map_err(PoolError::internal)?;
                    } else {
                        fd::unlinkat(dir, leaf, AtFlags::empty()).map_err(PoolError::internal)?;
                    }
                }
                Ok(())
            }
            clear(&opened, device as u64)?;
            fd::unlinkat(&parent, leaf, AtFlags::REMOVEDIR).map_err(PoolError::internal)?;
            shadow::fsync_file(&fs::File::from(parent)).map_err(PoolError::internal)?;
        }
        #[cfg(windows)]
        {
            super::win_fs::remove_dir_no_follow(&path).map_err(PoolError::internal)?;
            if let Some(parent) = path.parent() {
                shadow::fsync_dir(parent).map_err(PoolError::internal)?;
            }
        }
    }
    Ok(())
}

#[cfg(unix)]
fn tree_open_absolute(path: &Path) -> Result<std::os::fd::OwnedFd, PoolError> {
    use rustix::fs::{self as fd, Mode, OFlags};
    let mut root = fd::open(
        "/",
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(PoolError::internal)?;
    for part in path.components() {
        if let Component::Normal(part) = part {
            root = fd::openat(
                &root,
                part,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(PoolError::internal)?;
        } else if part != Component::RootDir {
            return Err(PoolError::internal("恢复目录位置有误"));
        }
    }
    Ok(root)
}

pub(super) fn clear_payload(paths: &SharePaths, artifacts: &Artifacts) -> Result<(), PoolError> {
    // 先核對全部入口；任一被替換就不要動其餘版本。
    let children = ["backup", "incoming", "replaced", "quarantine", "attempts"];
    for child in children {
        checked_dir(paths, &artifacts.root.join(child))?;
    }
    for child in children {
        remove_tree(paths, &artifacts.root.join(child))?;
    }
    Ok(())
}

pub(super) fn clear(state: &AppState, id: &str, tx: &str) -> Result<(), PoolError> {
    let (_, paths, _lock) = super::resolve::lock(state, id, tx)?;
    let artifacts = Artifacts::new(&paths, tx);
    if checked_dir(&paths, &artifacts.root)?.is_none() {
        return Err(super::resolve::not_found());
    }
    let j = Journal::validated(&artifacts, id, tx)?;
    if !j.settled_by_user() || artifacts.root.join("resolution.json").exists() {
        return Err(PoolError::conflict("blocked", "请先处理写回冲突"));
    }
    clear_payload(&paths, &artifacts)
}

/// 沒有收下的推送只留原因供對方查詢，過了保留期就刪掉；沒有恢復檔，也不影響任何共享。
fn forget_refusals(state: &AppState, at: u64) -> Result<(), PoolError> {
    state
        .store
        .0
        .lock()
        .unwrap()
        .execute(
            &format!(
                "DELETE FROM pool_transactions WHERE {} AND updated_at<=?1",
                shares::REFUSED
            ),
            [at.saturating_sub(KEEP_MS)],
        )
        .map(|_| ())
        .map_err(PoolError::internal)
}

fn sweep(state: &AppState, at: u64) -> Result<(), PoolError> {
    sweep_with_timeout(state, at, SWEEP_LOCK_TIMEOUT)
}

fn sweep_with_timeout(state: &AppState, at: u64, lock_timeout: Duration) -> Result<(), PoolError> {
    forget_refusals(state, at)?;
    let data = shares::data_dir(&state.store)?;
    let base = data.join("pool/shares");
    let dirs = match fs::read_dir(base) {
        Ok(dirs) => dirs,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(PoolError::internal(err)),
    };
    for entry in dirs.flatten() {
        let id = entry.file_name();
        let Some(id) = id.to_str().filter(|id| frame::valid_id(id)) else {
            continue;
        };
        let paths = SharePaths::for_share(&data, id);
        let Ok(Some(recovery)) = checked_dir(&paths, &paths.recovery_dir) else {
            continue;
        };
        // 停止共享仍留著目錄鎖，讓保留期管理與最後一次管理操作序列化。
        let Ok(_lock) = shadow::acquire_existing_folder_lock(id, &paths, lock_timeout) else {
            continue;
        };
        let Ok(entries) = fs::read_dir(recovery) else {
            continue;
        };
        for row in entries.flatten() {
            let tx = row.file_name();
            let Some(tx) = tx.to_str().filter(|tx| frame::valid_id(tx)) else {
                continue;
            };
            let data = Artifacts::new(&paths, tx);
            if !matches!(checked_dir(&paths, &data.root), Ok(Some(_))) {
                continue;
            }
            let Ok(j) = Journal::validated(&data, id, tx) else {
                continue;
            };
            if j.settled_by_user()
                && at.saturating_sub(j.updated_at) >= KEEP_MS
                && !data.root.join("resolution.json").exists()
            {
                if let Err(err) = clear_payload(&paths, &data) {
                    crate::log_warn!(
                        "无法清除共享恢复文件：共享 {}，事务 {}，{}",
                        id,
                        tx,
                        err.code
                    );
                }
            }
        }
    }
    Ok(())
}

pub(super) fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut stop = state.shutdown.subscribe();
        let mut tick = tokio::time::interval(Duration::from_secs(3600));
        loop {
            tokio::select! {
                _ = stop.wait_for(|stop| *stop) => break,
                _ = tick.tick() => (),
            }
            let state = Arc::clone(&state);
            let _ = tokio::task::spawn_blocking(move || sweep(&state, now())).await;
        }
    });
}

#[cfg(all(test, unix))]
mod tests {
    use super::super::{journal::Phase, resolve::Action, writeback::tests::Test};
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn expiry_keeps_recent_or_unresolved_data_and_never_follows_links() {
        let t = Test::new();
        let mut j = t.j.clone();
        j.phase = Phase::Synced;
        j.resolution = Some(Action::ApplyB);
        j.updated_at = 123;
        j.save(&t.artifacts).unwrap();
        let new = uuid::Uuid::new_v4().to_string();
        let retained = Artifacts::new(&t.paths, &new);
        fs::create_dir(&retained.root).unwrap();
        shadow::ensure_dir_0700(&retained.root.join("backup")).unwrap();
        fs::write(retained.backup("a.txt"), "recent").unwrap();
        let mut recent = j.clone();
        recent.id = new;
        recent.updated_at += 1;
        recent.save(&retained).unwrap();
        let outside = t.dir.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("keep"), "untouched").unwrap();
        symlink(&outside, t.artifacts.root.join("incoming")).unwrap();
        sweep(&t.state, j.updated_at + KEEP_MS).unwrap();
        assert!(t.artifacts.backup("a.txt").exists());
        assert!(outside.join("keep").is_file());
        fs::remove_file(t.artifacts.root.join("incoming")).unwrap();
        symlink(&outside, t.artifacts.backup("nested-link")).unwrap();
        sweep(&t.state, j.updated_at + KEEP_MS).unwrap();
        assert!(!t.artifacts.backup("a.txt").exists());
        assert!(t.artifacts.journal().is_file());
        assert!(retained.backup("a.txt").is_file());
        assert!(outside.join("keep").is_file());
        assert!(t.source().join("a.txt").is_file());
    }

    #[test]
    fn sweep_waits_for_brief_lock_holder_and_skips_long_busy_share() {
        let t = Test::new();
        let mut j = t.j.clone();
        j.phase = Phase::Synced;
        j.resolution = Some(Action::ApplyB);
        j.updated_at = 123;
        j.save(&t.artifacts).unwrap();

        let hold =
            shadow::acquire_existing_folder_lock(&t.share.id, &t.paths, Duration::from_secs(5))
                .unwrap();

        // 持鎖超過清理等待上限時應安靜跳過、不報錯，留待下一輪。
        sweep_with_timeout(&t.state, j.updated_at + KEEP_MS, Duration::from_millis(30)).unwrap();
        assert!(t.artifacts.backup("a.txt").exists());

        // 短暫持鎖（例如快照或背景 repack）時，sweep 排隊等待並在放鎖後順利完成清理。
        let state = Arc::clone(&t.state);
        let at = j.updated_at + KEEP_MS;
        let sweeper = std::thread::spawn(move || sweep(&state, at));
        let deadline = std::time::Instant::now() + Duration::from_secs(30);
        while shadow::folder_lock_waiters(&t.share.id) == 0 {
            assert!(
                std::time::Instant::now() < deadline,
                "等待 sweep 排入目錄鎖逾時"
            );
            std::thread::yield_now();
        }
        drop(hold);
        sweeper.join().unwrap().unwrap();
        assert!(!t.artifacts.backup("a.txt").exists());
        assert!(t.artifacts.journal().is_file());
    }

    /// 放棄的寫回與處理過的一樣保留到期限；收尾沒做完的不清。
    #[test]
    fn an_abandoned_writeback_keeps_its_backup_until_expiry() {
        let t = Test::new();
        let mut j = t.j.clone();
        j.phase = Phase::Abandoned;
        j.updated_at = 123;
        j.unblock = Some("active".into());
        j.save(&t.artifacts).unwrap();
        let expired = j.updated_at + KEEP_MS;
        sweep(&t.state, expired).unwrap();
        assert!(t.artifacts.backup("a.txt").exists());
        assert_eq!(
            clear(&t.state, &t.share.id, &j.id).unwrap_err().code,
            "blocked"
        );
        j.unblock = None;
        j.save(&t.artifacts).unwrap();
        sweep(&t.state, expired - 1).unwrap();
        assert!(t.artifacts.backup("a.txt").exists());
        sweep(&t.state, expired).unwrap();
        assert!(!t.artifacts.backup("a.txt").exists());
        assert!(t.artifacts.journal().is_file());
    }

    /// 只刪過期、清單本來就不列的拒絕紀錄；其他紀錄不論多舊都留著。
    #[test]
    fn expired_refusals_are_forgotten() {
        let t = Test::new();
        let refusal = "'aborted','来源正忙','[]'";
        for (id, row, at) in [
            ("old", refusal, 5),
            ("recent", refusal, 6),
            ("without-message", "'aborted',NULL,'[]'", 5),
            ("with-items", "'aborted','说明','[{}]'", 5),
            ("synced", "'synced','说明','[]'", 5),
        ] {
            let sql = format!("INSERT INTO pool_transactions(id,share_id,state,message,items,created_at,updated_at) VALUES('{id}','{}',{row},1,{at})", t.share.id);
            t.state.store.0.lock().unwrap().execute(&sql, []).unwrap();
        }
        sweep(&t.state, 5 + KEEP_MS).unwrap();
        let left = |id: &str| -> bool {
            let db = t.state.store.0.lock().unwrap();
            let sql = "SELECT EXISTS(SELECT 1 FROM pool_transactions WHERE id=?1)";
            db.query_row(sql, [id], |r| r.get(0)).unwrap()
        };
        assert!(!left("old"));
        for id in ["recent", "without-message", "with-items", "synced"] {
            assert!(left(id), "{id}");
        }
    }
}
