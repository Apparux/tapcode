//! 影子倉庫的分支世代與發布紀錄。呼叫端持有共享的目錄鎖。
use super::{
    branch, frame, journal,
    recover::RecoveryFailure,
    shadow::{self, SharePaths},
    snapshot::SnapshotIntent,
    PoolError,
};
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Clone, Copy)]
pub(super) struct Target<'a> {
    pub share: &'a str,
    pub epoch: u64,
    pub branch: &'a str,
    pub versioned: Option<bool>,
    pub source_head: Option<&'a str>,
}
impl<'a> Target<'a> {
    pub fn main(share: &'a str, epoch: u64) -> Self {
        Self {
            share,
            epoch,
            branch: "main",
            versioned: None,
            source_head: None,
        }
    }
    pub fn from_intent_checked(
        share: &'a str,
        epoch: u64,
        i: &'a SnapshotIntent,
    ) -> Result<Self, RecoveryFailure> {
        if i.share.as_deref().is_some_and(|s| s != share) || i.epoch.is_some_and(|e| e != epoch) {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "快照记录与共享文件夹或历史版本不符",
            )));
        }
        Ok(Self {
            share,
            epoch,
            branch: i.branch.as_deref().unwrap_or("main"),
            versioned: i.versioned,
            source_head: i.source_head.as_deref(),
        })
    }
    pub fn is_current(self, state: &crate::AppState, tip: &str) -> Result<bool, PoolError> {
        let conn = state.store.0.lock().unwrap();
        conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pool_shares s JOIN pool_share_branches b
             ON s.id=b.share_id AND s.epoch=b.epoch AND s.branch=b.branch
             WHERE s.id=?1 AND s.epoch=?2 AND s.branch=?3 AND s.head=?4 AND b.tip=?4
             AND s.versioned IS ?5 AND b.source_head IS ?6 AND (?5 IS NULL OR s.format>=1))",
            params![
                self.share,
                self.epoch,
                self.branch,
                tip,
                self.versioned,
                self.source_head
            ],
            |row| row.get(0),
        )
        .map_err(PoolError::internal)
    }

    pub fn commit(self, state: &crate::AppState, tip: &str, at: u64) -> Result<(), PoolError> {
        self.commit_checked(state, tip, at)
            .map_err(RecoveryFailure::into_pool_error)
    }
    pub fn commit_checked(
        self,
        state: &crate::AppState,
        tip: &str,
        at: u64,
    ) -> Result<(), RecoveryFailure> {
        let mut conn = state.store.0.lock().unwrap();
        let tx = conn
            .transaction()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        self.project_checked(&tx, tip, at)?;
        tx.commit()
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))
    }
    pub fn project(
        self,
        tx: &rusqlite::Transaction<'_>,
        tip: &str,
        at: u64,
    ) -> Result<(), PoolError> {
        self.project_checked(tx, tip, at)
            .map_err(RecoveryFailure::into_pool_error)
    }
    pub fn project_checked(
        self,
        tx: &rusqlite::Transaction<'_>,
        tip: &str,
        at: u64,
    ) -> Result<(), RecoveryFailure> {
        let updated = tx
            .execute(
                // 觀測過來源的快照才算照分支記錄；沒有觀測結果的舊意圖不改格式。
                "UPDATE pool_shares SET branch=?3,versioned=?4,head=?5,applied_commit=?5,updated_at=?6,
                 format=CASE WHEN ?4 IS NULL THEN format ELSE MAX(format,1) END
                 WHERE id=?1 AND epoch=?2",
                params![self.share, self.epoch, self.branch, self.versioned, tip, at],
            )
            .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        if updated != 1 {
            let existing: Option<i64> = tx
                .query_row(
                    "SELECT epoch FROM pool_shares WHERE id=?1",
                    [self.share],
                    |r| r.get(0),
                )
                .optional()
                .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
            return if existing.is_some() {
                Err(RecoveryFailure::Inconsistent(PoolError::internal(
                    "共享历史版本已变化",
                )))
            } else {
                Err(RecoveryFailure::Transient(PoolError::not_shared()))
            };
        }
        tx.execute(
            "INSERT INTO pool_share_branches(share_id,epoch,branch,tip,source_head,snapshot_at)
             VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(share_id,epoch,branch) DO UPDATE SET
             tip=excluded.tip,source_head=excluded.source_head,snapshot_at=excluded.snapshot_at",
            params![
                self.share,
                self.epoch,
                self.branch,
                tip,
                self.source_head,
                at
            ],
        )
        .map_err(|e| RecoveryFailure::Transient(PoolError::internal(e)))?;
        Ok(())
    }
}

// commit-tree 需要先知道訊息。先持久化起點識別，完整快照意圖則等物件有了 OID 才能寫。
#[derive(Serialize, Deserialize)]
struct Origin {
    share: String,
    epoch: u64,
    branch: String,
    id: Uuid,
}
impl Target<'_> {
    pub fn origin(self, paths: &SharePaths) -> Result<Uuid, PoolError> {
        let file = paths.snapshot_intent.with_extension("origin");
        if file.try_exists().map_err(PoolError::internal)? {
            let previous: Origin = journal::read_json(&file)?;
            if previous.share == self.share
                && previous.epoch == self.epoch
                && previous.branch == self.branch
            {
                return Ok(previous.id);
            }
        }
        let origin = Origin {
            share: self.share.into(),
            epoch: self.epoch,
            branch: self.branch.into(),
            id: Uuid::new_v4(),
        };
        journal::save_json(&file, &origin)?;
        Ok(origin.id)
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Archive {
    pub branch: String,
    pub tip: String,
    id: Uuid,
}
fn conflict(a: &str, b: &str) -> bool {
    a.strip_prefix(b).is_some_and(|s| s.starts_with('/'))
        || b.strip_prefix(a).is_some_and(|s| s.starts_with('/'))
}
fn conflict_with_case(a: &str, b: &str, ignore_case: bool) -> bool {
    if !ignore_case {
        return conflict(a, b);
    }
    let a_parts: Vec<&str> = a.split('/').collect();
    let b_parts: Vec<&str> = b.split('/').collect();
    if a_parts.len() == b_parts.len() {
        return false;
    }
    let (short, long) = if a_parts.len() < b_parts.len() {
        (&a_parts, &b_parts)
    } else {
        (&b_parts, &a_parts)
    };
    short
        .iter()
        .zip(long.iter())
        .all(|(x, y)| x.eq_ignore_ascii_case(y))
}
pub(super) fn conflicts(paths: &SharePaths, branch: &str) -> Result<Vec<Archive>, PoolError> {
    let ignore_case = shadow::ignore_case(paths)?;
    let refs = shadow::references(paths, "refs/heads")?;
    Ok(refs
        .into_iter()
        .filter_map(|(name, tip)| {
            let other = name.strip_prefix("refs/heads/")?;
            conflict_with_case(branch, other, ignore_case).then(|| Archive {
                branch: other.into(),
                tip,
                id: Uuid::new_v4(),
            })
        })
        .collect())
}
// 歸檔引用必須在移除舊名稱之前持久化。影子倉庫使用 Git 的 files 引用後端。
pub(super) fn flush_ref(paths: &SharePaths, reference: &str) -> Result<(), PoolError> {
    let path = paths.shadow_git.join(reference);
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(cfg!(windows))
        .open(&path)
        .map_err(PoolError::internal)?;
    shadow::fsync_file(&file).map_err(PoolError::internal)?;
    for dir in path
        .ancestors()
        .skip(1)
        .take_while(|d| d.starts_with(&paths.shadow_git))
    {
        shadow::fsync_dir(dir).map_err(PoolError::internal)?;
    }
    Ok(())
}
fn update(paths: &SharePaths, args: &[&str]) -> Result<(), PoolError> {
    let mut cmd = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(["update-ref", "--no-deref"]).args(args);
    shadow::run_git_checked(cmd, "git update-ref")?;
    if args[0] == "-d" {
        super::tree_io::flush_shadow_repo(&paths.shadow_git)
    } else {
        flush_ref(paths, args[0])
    }
}
impl Archive {
    pub fn new(branch: &str, tip: &str) -> Self {
        Self {
            branch: branch.into(),
            tip: tip.into(),
            id: Uuid::new_v4(),
        }
    }
    fn private(&self) -> String {
        format!("refs/tap/archive/{}", self.id)
    }
    /// 只留私有引用，公開引用不動：同名分支換成另一段歷史時，之後直接以舊值比對更新。
    pub fn pin(&self, paths: &SharePaths) -> Result<(), PoolError> {
        update(
            paths,
            &[
                &self.private(),
                &self.tip,
                "0000000000000000000000000000000000000000",
            ],
        )
    }
    pub fn archive(&self, paths: &SharePaths) -> Result<(), PoolError> {
        self.pin(paths)?;
        checkpoint("archive")?;
        self.withdraw(paths)?;
        checkpoint("withdraw")
    }
    fn withdraw(&self, paths: &SharePaths) -> Result<(), PoolError> {
        update(
            paths,
            &["-d", &format!("refs/heads/{}", self.branch), &self.tip],
        )
    }
    /// 新分支已公開，補完中斷的撤下。同名分支原本就指向要公開的提交時，光看它分不出停在撤下之前還是之後。
    pub fn finish_checked(&self, paths: &SharePaths) -> Result<(), RecoveryFailure> {
        match shadow::read_head_typed(paths, &self.branch).map_err(RecoveryFailure::from)? {
            None => Ok(()),
            Some(oid) if oid == self.tip => {
                let pinned = shadow::references_typed(paths, &self.private())
                    .map_err(RecoveryFailure::from)?;
                if pinned.get(&self.private()) != Some(&self.tip) {
                    self.pin(paths).map_err(RecoveryFailure::Transient)?;
                }
                self.withdraw(paths).map_err(RecoveryFailure::Transient)
            }
            Some(_) => Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "归档分支已变化，无法恢复快照",
            ))),
        }
    }
    // 目標引用尚未發布時還原舊選擇。私有引用保留，重播只補缺少的公開引用。
    /// `adopting`：本地的 `main` 接續成 `target`，撤下的不必與它衝突。
    pub fn restore_checked(
        &self,
        paths: &SharePaths,
        target: &str,
        adopting: bool,
    ) -> Result<(), RecoveryFailure> {
        let expected =
            conflict_with_case(target, &self.branch, true) || adopting && self.branch != target;
        if !expected || !frame::valid_oid(&self.tip) {
            return Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "分支归档记录有误",
            )));
        }
        match shadow::read_head_typed(paths, &self.branch).map_err(RecoveryFailure::from)? {
            Some(oid) if oid == self.tip => Ok(()),
            None => {
                let priv_refs = shadow::references_typed(paths, &self.private())
                    .map_err(RecoveryFailure::from)?;
                if priv_refs.get(&self.private()) == Some(&self.tip) {
                    update(
                        paths,
                        &[
                            &format!("refs/heads/{}", self.branch),
                            &self.tip,
                            "0000000000000000000000000000000000000000",
                        ],
                    )
                    .map_err(RecoveryFailure::Transient)
                } else {
                    Err(RecoveryFailure::Inconsistent(PoolError::internal(
                        "归档分支已变化，无法恢复快照",
                    )))
                }
            }
            _ => Err(RecoveryFailure::Inconsistent(PoolError::internal(
                "归档分支已变化，无法恢复快照",
            ))),
        }
    }
}
#[cfg(test)]
thread_local! {
    pub(super) static FIX_TIME: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    pub(super) static INTERRUPT: std::cell::Cell<&'static str> = const { std::cell::Cell::new("") };
}
pub(super) fn checkpoint(_point: &str) -> Result<(), PoolError> {
    #[cfg(test)]
    if INTERRUPT.with(|p| p.get() == _point) {
        return Err(PoolError::internal("模拟中断"));
    }
    Ok(())
}

/// 當影子倉庫啟用 `core.ignorecase` 時，將來源分支名稱逐段對應到影子倉庫已有的公開分支拼法。
pub(super) fn map_branch_case<S: AsRef<str>>(existing: &[S], incoming: &str) -> String {
    if existing.is_empty() {
        return incoming.to_owned();
    }
    let mut candidates: Vec<Vec<&str>> = existing
        .iter()
        .map(|b| b.as_ref().split('/').collect())
        .collect();
    candidates.sort_unstable();
    let mut mapped = Vec::new();
    for (depth, seg) in incoming.split('/').enumerate() {
        let exact = candidates
            .iter()
            .filter_map(|parts| parts.get(depth).copied())
            .find(|&part| part == seg);
        let chosen = exact.or_else(|| {
            candidates
                .iter()
                .filter_map(|parts| parts.get(depth).copied())
                .find(|part| part.eq_ignore_ascii_case(seg))
        });
        match chosen {
            Some(matched) => {
                mapped.push(matched);
                candidates.retain(|parts| {
                    parts
                        .get(depth)
                        .is_some_and(|part| part.eq_ignore_ascii_case(seg))
                });
            }
            None => {
                mapped.push(seg);
                candidates.clear();
            }
        }
    }
    mapped.join("/")
}

fn resolve_branch_name(paths: &SharePaths, raw: &str) -> Result<String, PoolError> {
    if !shadow::ignore_case(paths)? {
        return Ok(raw.to_owned());
    }
    let refs = shadow::references(paths, "refs/heads")?;
    let existing: Vec<&str> = refs
        .keys()
        .filter_map(|r| r.strip_prefix("refs/heads/"))
        .collect();
    Ok(map_branch_case(&existing, raw))
}

/// 由單次來源觀測決定的同步目標（唯一轉換入口：其他模組不自行組裝 `Target`）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum ObservedSource {
    Active {
        branch: String,
        versioned: bool,
        source_head: Option<String>,
    },
    Paused(frame::SyncState),
}

impl ObservedSource {
    pub fn from_observation(
        obs: &branch::Observation,
        paths: Option<&SharePaths>,
    ) -> Result<Self, PoolError> {
        match &obs.state {
            branch::State::Local => {
                let branch = match paths {
                    Some(p) => resolve_branch_name(p, "main")?,
                    None => "main".to_owned(),
                };
                Ok(Self::Active {
                    branch,
                    versioned: false,
                    source_head: None,
                })
            }
            branch::State::Branch(name) => {
                let branch = match paths {
                    Some(p) => resolve_branch_name(p, name)?,
                    None => name.clone(),
                };
                Ok(Self::Active {
                    branch,
                    versioned: true,
                    source_head: obs.head.clone(),
                })
            }
            branch::State::Detached => Ok(Self::Paused(frame::SyncState::PausedDetached)),
            branch::State::Rebase => Ok(Self::Paused(frame::SyncState::PausedRebase)),
        }
    }

    /// 對照上次發布的來源（`versioned`）：原本由 Git 管理、現在找不到 `.git` 時暫停。無法分辨是暫時搬走還是不再使用
    /// Git，由使用者重建歷史來確認後者。
    pub fn since(self, last_versioned: Option<bool>) -> Self {
        match self {
            Self::Active {
                versioned: false, ..
            } if last_versioned == Some(true) => Self::Paused(frame::SyncState::PausedNoGit),
            other => other,
        }
    }

    pub fn target<'a>(&'a self, share: &'a str, epoch: u64) -> Option<Target<'a>> {
        match self {
            Self::Active {
                branch,
                versioned,
                source_head,
            } => Some(Target {
                share,
                epoch,
                branch: branch.as_str(),
                versioned: Some(*versioned),
                source_head: source_head.as_deref(),
            }),
            Self::Paused(_) => None,
        }
    }

    pub fn branch_info(&self) -> frame::BranchInfo {
        match self {
            Self::Active {
                branch, versioned, ..
            } => frame::BranchInfo {
                branch: Some(branch.clone()),
                versioned: Some(*versioned),
                sync_state: frame::SyncState::Active,
            },
            Self::Paused(sync_state) => frame::BranchInfo {
                branch: None,
                versioned: Some(true),
                sync_state: *sync_state,
            },
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::{
        pool::{recover, shares, Limits},
        AppState,
    };
    use std::{fs, path::PathBuf, sync::Arc};
    struct Fixture {
        tmp: tempfile::TempDir,
        root: PathBuf,
        state: Arc<AppState>,
        paths: SharePaths,
        id: String,
    }
    impl Fixture {
        fn new() -> Self {
            let tmp = tempfile::tempdir().unwrap();
            let root = tmp.path().join("empty");
            fs::create_dir(&root).unwrap();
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
                root,
                state,
                paths,
                id,
            }
        }
        fn share(&self) -> shares::ShareRecord {
            shares::load_share(&self.state.store, &self.id)
                .unwrap()
                .unwrap()
        }
        fn snapshot(&self, branch: &str) -> Result<String, PoolError> {
            let target = Target {
                branch,
                ..Target::main(&self.id, 1)
            };
            Ok(shares::snapshot_branch(
                &self.state,
                &self.share(),
                &self.paths,
                Limits::default(),
                target,
            )?
            .head
            .unwrap())
        }
        fn git(&self, args: &[&str]) -> String {
            let mut cmd =
                shadow::isolated_git_cmd(Some(&self.paths.shadow_git), &self.paths.git_home);
            cmd.args(args);
            let output = cmd.output().unwrap();
            assert!(
                output.status.success(),
                "{args:?} {} {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            String::from_utf8(output.stdout).unwrap().trim().to_owned()
        }
        fn head(&self, name: &str) -> Option<String> {
            shadow::read_head(&self.paths, name).unwrap()
        }
        async fn recover(&self) {
            for _ in 0..2 {
                let state = AppState::for_test(self.tmp.path());
                recover::startup(state).await.unwrap();
                assert_eq!(self.share().state, "active");
            }
        }
    }
    #[test]
    fn empty_roots_and_reselect_existing_branch() {
        FIX_TIME.with(|v| v.set(true));
        let f = Fixture::new();
        let main = f.head("main").unwrap();
        let x = f.snapshot("x").unwrap();
        let y = f.snapshot("y").unwrap();
        assert_ne!(x, y);
        assert_ne!(main, x);
        for id in [&x, &y] {
            assert!(f.git(&["ls-tree", id]).is_empty());
            assert_eq!(f.git(&["rev-list", "--count", id]), "1");
        }
        assert_eq!(f.snapshot("x").unwrap(), x);
        assert_eq!(f.share().source.branch.as_deref(), Some("x"));
        assert_eq!(f.share().head.as_ref(), Some(&x));
        fs::write(f.root.join("file"), "same").unwrap();
        let a = f.snapshot("topic/a").unwrap();
        let b = f.snapshot("topic/b").unwrap();
        assert_ne!(a, b);
        assert_eq!(
            f.git(&["show", "-s", "--format=%ct", &a]),
            f.git(&["show", "-s", "--format=%ct", &b])
        );
        FIX_TIME.with(|v| v.set(false));
        let next = f.snapshot("x").unwrap();
        assert_eq!(f.git(&["rev-parse", &format!("{next}^")]), x);
        assert_eq!(f.head("y").unwrap(), y);
        assert_eq!(f.head("main").unwrap(), main);
        f.git(&["fsck", "--full"]);
    }
    #[tokio::test]
    async fn interrupted_namespace_change_replays_twice() {
        for point in [
            "origin",
            "objects",
            "intent",
            "archive",
            "withdraw",
            "published",
            "sqlite",
        ] {
            let f = Fixture::new();
            let old = f.snapshot("feature").unwrap();
            let main = f.head("main");
            INTERRUPT.with(|p| p.set(point));
            assert!(f.snapshot("feature/x").is_err(), "{point}");
            INTERRUPT.with(|p| p.set(""));
            let origin: Origin =
                journal::read_json(&f.paths.snapshot_intent.with_extension("origin")).unwrap();
            f.recover().await;
            assert!(!f.paths.snapshot_intent.exists());
            let published = matches!(point, "published" | "sqlite");
            assert_eq!(
                f.head("feature"),
                (!published).then_some(old.clone()),
                "{point}"
            );
            assert_eq!(
                f.share().head,
                if published {
                    f.head("feature/x")
                } else {
                    Some(old.clone())
                }
            );
            let new = f.snapshot("feature/x").unwrap();
            assert!(f
                .git(&["log", "-1", "--format=%B", &new])
                .contains(&origin.id.to_string()));
            assert_eq!(f.head("main"), main);
            assert!(f.head("feature").is_none());
            assert!(shadow::references(&f.paths, "refs/tap/archive")
                .unwrap()
                .values()
                .any(|v| v == &old));
            f.snapshot("feature").unwrap();
            assert!(f.head("feature/x").is_none());
            f.git(&["fsck", "--full"]);
        }
    }
    #[test]
    fn invalid_refs_are_not_unborn() {
        let f = Fixture::new();
        assert_eq!(f.head("none"), None);
        let file = f.paths.shadow_git.join("refs/heads/bad");
        fs::write(file, "broken\n").unwrap();
        assert!(shadow::read_head(&f.paths, "bad").is_err());
        let mut missing = f.paths.clone();
        missing.shadow_git = f.root;
        assert!(shadow::read_head(&missing, "main").is_err());
    }

    #[test]
    fn map_branch_case_pure_function_covers_all_segment_cases() {
        // 1. 同名：完全保留原拼法。
        assert_eq!(
            map_branch_case(&["Topic/a", "main"], "Topic/a"),
            "Topic/a",
            "同名分支應保持原樣"
        );
        // 2. 上層資料夾大小寫不同：逐段採用影子已有的目錄拼法。
        assert_eq!(
            map_branch_case(&["Topic/a"], "topic/b"),
            "Topic/b",
            "上層資料夾大小寫不同時應對應到既有前綴"
        );
        // 3. 整個名稱大小寫不同（單層與多層）。
        assert_eq!(
            map_branch_case(&["Feature"], "feature"),
            "Feature",
            "單層名稱只差大小寫時應對應到既有分支名"
        );
        assert_eq!(
            map_branch_case(&["Topic/Sub"], "topic/sub"),
            "Topic/Sub",
            "多層整個名稱只差大小寫時應逐段對應"
        );
        // 4. 前綴與子分支衝突且只差大小寫（確保後續 conflicts 能撤下既有衝突分支）。
        assert_eq!(
            map_branch_case(&["Feature"], "feature/x"),
            "Feature/x",
            "父分支與新子分支只差大小寫時前綴應對應一致"
        );
        assert_eq!(
            map_branch_case(&["Feature/x"], "feature"),
            "Feature",
            "子分支與新父分支只差大小寫時名稱應對應一致"
        );
        // 5. 沒有對應（含不同頂層下的同名子段不得誤套別棵子樹的大小寫）。
        assert_eq!(
            map_branch_case(&["main", "dev/one"], "release/v1"),
            "release/v1",
            "無匹配前綴時應原樣保留"
        );
        assert_eq!(
            map_branch_case(&["Other/Sub/C"], "brandnew/sub/c"),
            "brandnew/sub/c",
            "頂層不匹配時不得套用其他子樹的子目錄大小寫"
        );
        assert_eq!(
            map_branch_case::<&str>(&[], "topic/b"),
            "topic/b",
            "影子尚無分支時應原樣保留"
        );
        // 6. 多層分支樹：按匹配的前綴逐層收斂候選。
        let tree = ["A/B/C/d", "A/E/f"];
        assert_eq!(
            map_branch_case(&tree, "a/b/c/g"),
            "A/B/C/g",
            "多層路徑應沿對應子樹逐段轉換"
        );
        assert_eq!(
            map_branch_case(&tree, "a/e/h"),
            "A/E/h",
            "多層路徑切換到另一已存在分支目錄時應採用該目錄拼法"
        );
    }
}
