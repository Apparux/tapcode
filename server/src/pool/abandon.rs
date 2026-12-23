//! 放棄寫回：來源已不在事務的分支上，也回不去或不打算切換回去時的出口。只改核心池自己的紀錄，不動來源的工作目錄、
//! 索引與引用；收下的提交仍在影子倉庫的那個分支上。
use super::{
    frame,
    journal::{Artifacts, Journal, Phase},
    receive, recover, resolve, retention,
    shadow::{self, SharePaths},
    shares::{self, ShareRecord},
    PoolError,
};
use crate::AppState;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{fs, path::PathBuf, time::Duration};

const DONE: &str = "已放弃这次写回，提交仍保留在共享历史中";

#[derive(Deserialize)]
pub(super) struct Input {
    /// 詳情給的 `abandonSeen`。
    pub seen: String,
}

/// 封存後的處理計畫：只用來列出留在現場的暫存檔。
pub(super) fn archived_plan(artifacts: &Artifacts) -> PathBuf {
    artifacts.root.join("resolution-abandoned.json")
}

/// 能放棄時的識別。只有確定來源不在這筆事務的分支上，或沒有記錄分支的舊事務遇到由 Git 管理的來源時才提供；`elsewhere` 是 [`recover::source_now`] 的觀測結果。
pub(super) fn offer(
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &Journal,
    source: &frame::BranchInfo,
    elsewhere: Option<&PoolError>,
) -> Result<Option<String>, PoolError> {
    if j.phase == Phase::Abandoned {
        // 收尾沒做完：再按一次就補完。
        return Ok(j.unblock.as_ref().map(|_| j.id.clone()));
    }
    let reason = match elsewhere {
        Some(error) if recover::source_left(error) => error.code,
        None if j.unconfirmed(source) => recover::LEGACY_SOURCE,
        _ => return Ok(None),
    };
    // 引用已推進的計畫只差記帳，不能放棄。
    if j.phase != Phase::RecoveryRequired || resolve::resumable(paths, artifacts, j)? == Some(false)
    {
        return Ok(None);
    }
    let seen = serde_json::to_vec(&(
        (&j.id, j.epoch, j.updated_at, &j.completed),
        recover::read_head(paths, j.branch_name())?,
        resolve::unfinished_action(artifacts, j)?,
        source,
        reason,
    ))
    .map_err(PoolError::internal)?;
    Ok(Some(format!("{:x}", Sha256::digest(seen))))
}

pub(super) fn abandon(
    state: &AppState,
    id: &str,
    tx: &str,
    input: Input,
) -> Result<Value, PoolError> {
    let (share, paths, _folder) = resolve::lock(state, id, tx)?;
    let _receive = receive::receive_lock(&paths, Duration::ZERO)?;
    let artifacts = Artifacts::new(&paths, tx);
    if retention::checked_dir(&paths, &artifacts.root)?.is_none() {
        return Err(resolve::not_found());
    }
    let mut j = Journal::validated(&artifacts, id, tx)?;
    if j.phase != Phase::Abandoned {
        if j.phase != Phase::RecoveryRequired {
            return Err(resolve::conflict_changed());
        }
        recover::clean_source_locks(&paths);
        if resolve::resumable(&paths, &artifacts, &j)? == Some(false) {
            recover::carry_on(state, &share, &paths, &artifacts, tx)?;
            return Err(resolve::conflict_changed());
        }
        let (source, elsewhere) = recover::source_now(state, &share, &paths, &j);
        let Some(seen) = offer(&paths, &artifacts, &j, &source, elsewhere.as_ref())? else {
            return Err(elsewhere.unwrap_or_else(|| {
                PoolError::conflict(
                    "source_in_branch",
                    format!("来源已在 {} 上，请选择处理方式", j.branch_name()),
                )
            }));
        };
        if seen != input.seen {
            return Err(resolve::conflict_changed());
        }
        // 決定點：階段與要恢復的狀態同一次寫入，之後的每一步中斷都能補完。
        j.unblock = Some(recover::restored_state_after_block(&paths, "").into());
        j.reason = None;
        j.transition(&artifacts, Phase::Abandoned, Some(DONE.into()))?;
        crate::log_info!("已放弃写回：共享 {}，事务 {}", j.share, j.id);
    }
    settle(state, &paths, &artifacts, &mut j).map_err(recover::unrecorded)?;
    Ok(json!({
        "id": j.id,
        "state": j.phase.name(),
        "message": j.message,
        "leftovers": resolve::leftovers(state, &share, &artifacts, &j),
    }))
}

/// 放棄已決定，補完後面的紀錄。每一步都可以重做；做完才清掉 `unblock`，之後再重啟不會誤解除後來的封鎖。
/// 呼叫者持有目錄鎖與 `receive.lock`。
pub(super) fn settle(
    state: &AppState,
    paths: &SharePaths,
    artifacts: &Artifacts,
    j: &mut Journal,
) -> Result<(), PoolError> {
    let Some(prior) = j.unblock.clone() else {
        return Ok(());
    };
    receive::at("abandoned");
    match fs::rename(resolve::plan_file(artifacts), archived_plan(artifacts)) {
        Ok(()) => shadow::fsync_dir(&artifacts.root).map_err(PoolError::internal)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
        Err(error) => return Err(PoolError::internal(error)),
    }
    receive::at("plan archived");
    let share: ShareRecord =
        shares::load_share(&state.store, &j.share)?.ok_or_else(PoolError::not_shared)?;
    // 已經解除過的不再動；別的事務也停著時，封鎖是它的。
    let lift = (share.state == "blocked" || recover::has_block_marker(paths))
        && !recover::other_unresolved(state, j)?;
    let head = recover::read_head(paths, j.branch_name())?;
    let restore = lift.then_some(prior.as_str());
    j.project_state(state, head.as_deref(), false, restore)?;
    receive::at("abandon recorded");
    if lift {
        recover::lift_and_announce(state, paths)?;
    }
    receive::at("abandon unblocked");
    j.unblock = None;
    j.save(artifacts)?;
    receive::at("abandon settled");
    Ok(())
}
