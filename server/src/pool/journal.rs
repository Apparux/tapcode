//! JSON journal 是對帳的依據；SQLite 的事務列只供介面查詢。

use super::{
    frame,
    shadow::{self, SharePaths},
    snapshot::RootIdentity,
    tree_io, PoolError,
};
use crate::{storage::now, AppState};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{
    fs::File,
    io::Read,
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(super) enum Phase {
    Prepared,
    Accepted,
    Applying,
    Synced,
    Aborted,
    RecoveryRequired,
    Resolved,
    /// 使用者放棄了這次寫回；提交仍在事務自己的分支上，來源的檔案不動。
    Abandoned,
}

impl Phase {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Prepared => "prepared",
            Self::Accepted => "accepted",
            Self::Applying => "applying",
            Self::Synced => "synced",
            Self::Aborted => "aborted",
            Self::RecoveryRequired => "recovery_required",
            Self::Resolved => "resolved",
            Self::Abandoned => "abandoned",
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct Blob {
    pub mode: u32,
    pub oid: String,
    pub bytes: u64,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Item {
    pub path: String,
    /// macOS 寫回和崩潰重跑都要保留原檔名拼法。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native_name: Option<String>,
    pub before: Option<Blob>,
    pub after: Option<Blob>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Journal {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub versioned: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_head: Option<String>,
    /// 收下這次推送的是哪一個倉庫。沒有這個欄位的舊紀錄與未使用 Git 的來源不比對。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<super::branch::Repository>,
    /// 沒有記錄分支的舊事務，使用者確認後寫到來源的這個分支。只決定來源要在哪個分支上；影子倉庫裡仍是 `main`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopted: Option<String>,
    /// 停下的原因碼；目前只有 `waiting_branch`（來源不在這個事務的分支上）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// 放棄後還沒解除封鎖：解除時共享要恢復成的狀態（`active`、`paused`）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unblock: Option<String>,

    pub id: String,
    pub share: String,
    pub identity: RootIdentity,
    pub epoch: u64,
    pub backend: String,
    pub device: String,
    pub session: Option<String>,
    pub old: Option<String>,
    pub new: String,
    pub phase: Phase,
    #[serde(default)]
    pub received: bool,
    #[serde(default)]
    pub check_ms: u64,
    pub items: Vec<Item>,
    #[serde(default)]
    pub resolution: Option<super::resolve::Action>,
    #[serde(default)]
    pub resolved_head: Option<String>,
    #[serde(default)]
    pub skipped: Vec<String>,
    /// 「保留本机的版本」時，逐個改為採用對方版本的項目。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub theirs: Vec<String>,
    #[serde(default)]
    pub completed: Vec<String>,
    pub message: Option<String>,
    pub created_at: u64,
    pub updated_at: u64,
}

#[derive(Clone)]
pub(super) struct Artifacts {
    pub root: PathBuf,
}

impl Item {
    pub(super) fn valid_spelling(&self) -> bool {
        self.native_name.as_deref().is_none_or(|name| {
            tree_io::valid_component(name)
                && super::names::same_spelling(name, tree_io::split(&self.path).1)
        })
    }
}

impl Artifacts {
    pub(super) fn new(paths: &SharePaths, id: &str) -> Self {
        Self {
            root: paths.recovery_dir.join(id),
        }
    }
    pub(super) fn journal(&self) -> PathBuf {
        self.root.join("journal.json")
    }
    pub(super) fn progress(&self) -> PathBuf {
        self.root.join("progress.log")
    }
    pub(super) fn backup(&self, path: &str) -> PathBuf {
        self.root.join("backup").join(path)
    }
    pub(super) fn quarantine(&self, path: &str) -> PathBuf {
        self.root.join("quarantine").join(path)
    }
    pub(super) fn incoming(&self, path: &str) -> PathBuf {
        self.root.join("incoming").join(path)
    }
}

pub(super) fn save_json(path: &Path, value: &impl Serialize) -> Result<(), PoolError> {
    let bytes = serde_json::to_vec(value).map_err(PoolError::internal)?;
    if bytes.len() > 64 * 1024 * 1024 {
        return Err(PoolError::internal("写回记录超过大小上限"));
    }
    shadow::write_file_atomic(path, &bytes, 0o600)
}

pub(super) enum ReadJsonError {
    Io(std::io::Error),
    Corrupt(&'static str),
}

impl From<ReadJsonError> for PoolError {
    fn from(err: ReadJsonError) -> Self {
        match err {
            ReadJsonError::Io(io_err) => PoolError::internal(io_err),
            ReadJsonError::Corrupt(msg) => PoolError::internal(msg),
        }
    }
}

pub(super) fn read_json_typed<T: serde::de::DeserializeOwned>(
    path: &Path,
) -> Result<T, ReadJsonError> {
    let file = File::open(path).map_err(ReadJsonError::Io)?;
    let mut bytes = Vec::new();
    file.take(64 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(ReadJsonError::Io)?;
    if bytes.len() > 64 * 1024 * 1024 {
        return Err(ReadJsonError::Corrupt("写回记录超过大小上限"));
    }
    serde_json::from_slice(&bytes).map_err(|_| ReadJsonError::Corrupt("写回记录格式有误"))
}

pub(super) fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T, PoolError> {
    read_json_typed(path).map_err(Into::into)
}

impl Journal {
    /// 沒有分支的舊紀錄只可能是 `main`。
    pub(super) fn branch_name(&self) -> &str {
        self.branch.as_deref().unwrap_or("main")
    }

    /// 這筆事務要求來源在哪個 Git 分支上；未使用 Git 的是 `None`。
    pub(super) fn source_branch(&self) -> Option<&str> {
        self.adopted
            .as_deref()
            .or_else(|| (self.versioned == Some(true)).then(|| self.branch_name()))
    }

    /// 沒有記錄分支的舊事務，而來源現在由 Git 管理：不知道當時在哪個分支，要使用者看過檔案後決定。
    pub(super) fn unconfirmed(&self, source: &frame::BranchInfo) -> bool {
        self.branch.is_none() && self.adopted.is_none() && source.versioned == Some(true)
    }

    pub(super) fn waiting(&self) -> bool {
        self.reason.as_deref() == Some(frame::codes::WAITING_BRANCH)
    }

    pub(super) fn finished(&self) -> bool {
        matches!(
            self.phase,
            Phase::Synced | Phase::Resolved | Phase::Aborted | Phase::Abandoned
        )
    }

    /// 使用者處理過（選了處理方式或放棄）且全部收尾：恢復檔保留到期限，期間可以自行清除。
    pub(super) fn settled_by_user(&self) -> bool {
        self.finished()
            && self.unblock.is_none()
            && (self.resolution.is_some() || self.phase == Phase::Abandoned)
    }

    pub(super) fn validated_typed(
        artifacts: &Artifacts,
        share: &str,
        id: &str,
    ) -> Result<Self, ReadJsonError> {
        let j: Self = read_json_typed(&artifacts.journal())?;
        let valid_blob = |blob: &Blob| {
            [0o100644, 0o100755].contains(&blob.mode) && tree_io::valid_oid(&blob.oid)
        };
        if j.share != share
            || j.id != id
            || !frame::valid_id(&j.id)
            || !tree_io::valid_oid(&j.new)
            || j.old.as_ref().is_some_and(|oid| !tree_io::valid_oid(oid))
            || j.items.iter().any(|i| {
                !tree_io::valid_path(&i.path)
                    || !i.valid_spelling()
                    || (i.before.is_none() && i.after.is_none())
                    || i.before.as_ref().is_some_and(|b| !valid_blob(b))
                    || i.after.as_ref().is_some_and(|b| !valid_blob(b))
            })
        {
            return Err(ReadJsonError::Corrupt("写回记录格式有误"));
        }
        Ok(j)
    }

    pub(super) fn validated(
        artifacts: &Artifacts,
        share: &str,
        id: &str,
    ) -> Result<Self, PoolError> {
        Self::validated_typed(artifacts, share, id).map_err(Into::into)
    }

    pub(super) fn save(&self, artifacts: &Artifacts) -> Result<(), PoolError> {
        save_json(&artifacts.journal(), self)?;
        shadow::fsync_dir(&artifacts.root).map_err(PoolError::internal)?;
        // PREPARED 發布前，還要確保事務目錄本身已落盤。
        shadow::fsync_dir(artifacts.root.parent().expect("事务有恢复目录"))
            .map_err(PoolError::internal)
    }

    pub(super) fn transition(
        &mut self,
        artifacts: &Artifacts,
        phase: Phase,
        message: Option<String>,
    ) -> Result<(), PoolError> {
        self.phase = phase;
        self.message = message;
        self.updated_at = now();
        self.save(artifacts)
    }

    /// `head` 只在對帳當下的引用已核實時提供；重讀歷史事務不能把共享指標倒轉。共享摘要（`head`、`applied_commit`）
    /// 描述的是目前的分支：事務屬於別的分支或別的世代時，只更新事務自己與 `pool_share_branches`。
    pub(super) fn project(
        &self,
        state: &AppState,
        head: Option<&str>,
        apply: bool,
    ) -> Result<(), PoolError> {
        self.project_state(state, head, apply, None)
    }

    /// `restore`：解除封鎖，共享恢復成這個狀態（封鎖前的執行中或已暫停）。
    pub(super) fn project_state(
        &self,
        state: &AppState,
        head: Option<&str>,
        apply: bool,
        restore: Option<&str>,
    ) -> Result<(), PoolError> {
        let items = serde_json::to_string(&self.items).map_err(PoolError::internal)?;
        let mut conn = state.store.0.lock().unwrap();
        let tx = conn.transaction().map_err(PoolError::internal)?;
        tx.execute("INSERT INTO pool_transactions (id,share_id,state,old,new,backend_id,device_id,session,stream,items,message,created_at,updated_at,resolution,branch)
          VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?1,?9,?10,?11,?12,?13,?14)
          ON CONFLICT(id) DO UPDATE SET state=excluded.state, message=excluded.message, items=excluded.items, updated_at=excluded.updated_at, resolution=excluded.resolution,branch=excluded.branch",
          params![self.id,self.share,self.phase.name(),self.old,self.new,self.backend,self.device,self.session,items,self.message,self.created_at,self.updated_at,self.resolution.map(|action| action.name()),self.branch]).map_err(PoolError::internal)?;
        if let Some(head) = head {
            tx.execute(
                "UPDATE pool_shares SET head=?2, updated_at=?3
                 WHERE id=?1 AND epoch=?4 AND COALESCE(branch,'main')=?5",
                params![
                    self.share,
                    head,
                    self.updated_at,
                    self.epoch,
                    self.branch_name()
                ],
            )
            .map_err(PoolError::internal)?;
            // 接收與衝突處理也會推進公開引用，與共享摘要在同一筆交易更新。
            tx.execute(
                "UPDATE pool_share_branches SET tip=?4 WHERE share_id=?1 AND epoch=?2 AND branch=?3",
                params![self.share, self.epoch, self.branch_name(), head],
            ).map_err(PoolError::internal)?;
        }
        let mut newly_blocked = false;
        if self.phase == Phase::RecoveryRequired {
            newly_blocked = tx
                .query_row(
                    "SELECT state<>'blocked' FROM pool_shares WHERE id=?1",
                    [&self.share],
                    |row| row.get(0),
                )
                .optional()
                .map_err(PoolError::internal)?
                .unwrap_or(false);
            tx.execute(
                "UPDATE pool_shares SET state='blocked', updated_at=?2 WHERE id=?1",
                params![self.share, self.updated_at],
            )
            .map_err(PoolError::internal)?;
        } else if apply {
            tx.execute(
                "UPDATE pool_shares SET applied_commit=?2, updated_at=?3
                 WHERE id=?1 AND epoch=?4 AND COALESCE(branch,'main')=?5",
                params![
                    self.share,
                    self.resolved_head.as_ref().unwrap_or(&self.new),
                    self.updated_at,
                    self.epoch,
                    self.branch_name()
                ],
            )
            .map_err(PoolError::internal)?;
        }
        if let Some(prior) = restore {
            tx.execute(
                "UPDATE pool_shares SET state=?2 WHERE id=?1 AND state='blocked'",
                params![self.share, prior],
            )
            .map_err(PoolError::internal)?;
        }
        tx.commit().map_err(PoolError::internal)?;
        // 送通知要讀共享的名稱：先放開資料庫。
        drop(conn);
        if newly_blocked {
            super::notices::blocked(state, &self.share);
        }
        state
            .pool_flows
            .transaction(&self.share, &self.id, self.phase.name());
        if head.is_some() || self.phase == Phase::RecoveryRequired || restore.is_some() {
            super::reverse_notify_catalog(state, None);
        }
        Ok(())
    }
}
