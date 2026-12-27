//! 來源離線時記下的推送。按「推送」的當下就在副本裡提交，這裡只記那一個提交；來源恢復連線後推送到那個提交為止，之後才做的
//! 改動不會跟著推送。一個副本最多一筆，再按一次就換成新的。沒推成的留著原因（`error`），等使用者看過關掉或再推一次。
use super::PoolError;
use crate::storage::{now, Store};
use rusqlite::{params, OptionalExtension};
use serde::Serialize;

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Queued {
    pub commit: String,
    pub branch: String,
    pub created_at: u64,
    /// 沒推成的原因；null 是還在等來源。
    pub error: Option<String>,
}

pub(super) fn get(store: &Store, replica: &str) -> Result<Option<Queued>, PoolError> {
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT commit_oid,branch,created_at,error FROM pool_queued_pushes WHERE replica_id=?1",
            [replica],
            |row| {
                Ok(Queued {
                    commit: row.get(0)?,
                    branch: row.get(1)?,
                    created_at: row.get(2)?,
                    error: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(PoolError::internal)
}

/// 還在等來源的那一筆（沒推成的不算）。
pub(super) fn waiting(store: &Store, replica: &str) -> Option<Queued> {
    get(store, replica)
        .ok()
        .flatten()
        .filter(|queued| queued.error.is_none())
}

pub(super) fn put(
    store: &Store,
    replica: &str,
    commit: &str,
    branch: &str,
) -> Result<Queued, PoolError> {
    let queued = Queued {
        commit: commit.into(),
        branch: branch.into(),
        created_at: now(),
        error: None,
    };
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "INSERT OR REPLACE INTO pool_queued_pushes(replica_id,commit_oid,branch,created_at,error) VALUES(?1,?2,?3,?4,NULL)",
            params![replica, queued.commit, queued.branch, queued.created_at],
        )
        .map_err(PoolError::internal)?;
    Ok(queued)
}

pub(super) fn fail(store: &Store, replica: &str, reason: &str) -> Result<(), PoolError> {
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "UPDATE pool_queued_pushes SET error=?2 WHERE replica_id=?1",
            params![replica, reason],
        )
        .map_err(PoolError::internal)?;
    Ok(())
}

/// 拿掉這一筆；本來就沒有時是 `false`。
pub(super) fn clear(store: &Store, replica: &str) -> Result<bool, PoolError> {
    store
        .0
        .lock()
        .unwrap()
        .execute(
            "DELETE FROM pool_queued_pushes WHERE replica_id=?1",
            [replica],
        )
        .map(|count| count > 0)
        .map_err(PoolError::internal)
}
