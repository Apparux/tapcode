//! 已有共享升級成按分支記錄：自動升級、照目前分支重建，以及沒有記錄分支的舊事務。來源都是暫存目錄裡的合成倉庫。
use super::{
    abandon, frame,
    journal::{self, Journal, Phase},
    rebuild, recover, resolve,
    shadow::{self, SharePaths},
    shares::{self, CreateShareInput, ShareRecord},
    writeback::{tests::Test, Point},
    Limits, PoolError,
};
use crate::AppState;
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
};

type Files = BTreeMap<PathBuf, Vec<u8>>;

/// 目錄下的每一個檔案，連同 `.git`。
fn files(root: &Path) -> Files {
    fn walk(dir: &Path, found: &mut Files) {
        for entry in fs::read_dir(dir).unwrap() {
            let entry = entry.unwrap();
            if entry.file_type().unwrap().is_dir() {
                walk(&entry.path(), found);
            } else {
                found.insert(entry.path(), fs::read(entry.path()).unwrap());
            }
        }
    }
    let mut found = Files::new();
    walk(root, &mut found);
    found
}

fn git_at(cwd: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .env_clear()
        .env("PATH", "/usr/local/bin:/usr/bin:/bin")
        .env("HOME", "/nonexistent")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .args(["-c", "user.name=test", "-c", "user.email=test@example.org"])
        .args(args)
        .current_dir(cwd)
        .output()
        .unwrap();
    let error = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "git {args:?}：{error}");
    String::from_utf8(out.stdout).unwrap().trim().into()
}

fn refs(paths: &SharePaths) -> BTreeMap<String, String> {
    shadow::references(paths, "refs/heads")
        .unwrap()
        .into_iter()
        .map(|(name, tip)| (name.trim_start_matches("refs/heads/").to_owned(), tip))
        .collect()
}

fn shadow_git(paths: &SharePaths, args: &[&str]) -> String {
    let mut cmd = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(args);
    let out = shadow::run_git_checked(cmd, "git").unwrap();
    String::from_utf8(out).unwrap().trim().to_owned()
}

/// 改回升級前的資料列：歷史固定在 `main`，沒有分支與格式。
fn downgrade(state: &AppState) {
    state
        .store
        .0
        .lock()
        .unwrap()
        .execute_batch(
            "UPDATE pool_shares SET format=0,branch=NULL,versioned=NULL; DELETE FROM pool_share_branches;",
        )
        .unwrap();
}

struct Lab {
    dir: tempfile::TempDir,
    state: Arc<AppState>,
    paths: SharePaths,
    root: PathBuf,
    id: String,
}

impl Lab {
    /// 升級前建立的共享，來源還沒有 Git。
    fn local() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("source");
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("a.txt"), "a\n").unwrap();
        fs::write(root.join("sub/b.txt"), "b\n").unwrap();
        let state = AppState::for_test(dir.path());
        let id = shares::create(
            &state,
            CreateShareInput {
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
        downgrade(&state);
        let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &id);
        Self {
            dir,
            state,
            paths,
            root,
            id,
        }
    }
    /// 升級前建立的共享，來源由 Git 管理，在 `branch` 上。
    fn git_on(branch: &str) -> Self {
        let lab = Self::local();
        lab.init(branch);
        lab
    }
    fn init(&self, branch: &str) {
        self.git(&["init", "-q", "-b", branch]);
        self.git(&["add", "."]);
        self.git(&["commit", "-qm", "one"]);
    }
    fn git(&self, args: &[&str]) -> String {
        git_at(&self.root, args)
    }
    fn share(&self) -> ShareRecord {
        shares::load_share(&self.state.store, &self.id)
            .unwrap()
            .unwrap()
    }
    fn open(&self) -> Result<super::snapshot::SnapshotOutcome, PoolError> {
        recover::continue_waiting(&self.state, &self.id)?;
        shares::snapshot_share_inner(&self.state, &self.id, Limits::default())
    }
    fn check(&self) -> Result<shares::Probe, PoolError> {
        shares::probe(
            &self.state,
            &self.id,
            true,
            || unreachable!(),
            Limits::default(),
        )
    }
    async fn restart(&self) {
        recover::startup(AppState::for_test(self.dir.path()))
            .await
            .unwrap();
    }
    /// 還是升級前的樣子，也沒有留下暫存的影子倉庫。
    fn assert_untouched(&self, before: &(ShareRecord, BTreeMap<String, String>), why: &str) {
        let now = self.share();
        assert_eq!(
            (now.format, now.epoch, &now.head, &now.source.branch),
            (0, before.0.epoch, &before.0.head, &None),
            "{why}"
        );
        assert_eq!(refs(&self.paths), before.1, "{why}");
        self.assert_clean(why);
    }
    fn assert_clean(&self, why: &str) {
        for dir in [&self.paths.root, &self.paths.state_dir] {
            for entry in fs::read_dir(dir).unwrap() {
                let name = entry.unwrap().file_name().into_string().unwrap();
                assert!(
                    !name.contains("rebuild") && !name.starts_with("shadow-old-"),
                    "{why}：殘留 {name}"
                );
            }
        }
    }
    fn assert_upgraded(&self, branch: &str, why: &str) {
        let now = self.share();
        assert_eq!((now.format, now.epoch), (1, 2), "{why}");
        assert_eq!(now.state, "active", "{why}");
        assert_eq!(now.source.branch.as_deref(), Some(branch), "{why}");
        assert_eq!(now.source.versioned, Some(true), "{why}");
        assert_eq!(now.head, now.applied_commit, "{why}");
        let tip = now.head.unwrap();
        assert_eq!(
            refs(&self.paths),
            BTreeMap::from([(branch.to_owned(), tip.clone())]),
            "{why}：只應有目前的分支"
        );
        assert_eq!(shadow_git(&self.paths, &["rev-list", "--count", &tip]), "1");
        assert_eq!(
            shadow_git(&self.paths, &["ls-tree", "-r", "--name-only", &tip]),
            "a.txt\nsub/b.txt",
            "{why}"
        );
        shadow_git(&self.paths, &["fsck", "--strict"]);
        let head: String = self
            .state
            .store
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT source_head FROM pool_share_branches WHERE epoch=2 AND branch=?1 AND tip=?2",
                [branch, &tip],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(head, self.git(&["rev-parse", "HEAD"]), "{why}");
        self.assert_clean(why);
    }
}

#[test]
fn the_first_authorized_open_upgrades_a_git_share_once() {
    for branch in ["feature/x", "main"] {
        let lab = Lab::git_on(branch);
        let before = (lab.share(), refs(&lab.paths));
        let source = files(&lab.root);

        // 背景檢查只說有變化，不把舊歷史說成這個分支的提交，也不寫任何東西。
        let seen = lab.check().unwrap();
        assert_eq!(seen.source.branch.as_deref(), Some(branch));
        assert_eq!((seen.head, seen.changed), (None, Some(true)));
        let listed = shares::get(&lab.state, &lab.id, false).unwrap().share;
        assert_eq!(listed.source.branch.as_deref(), Some(branch));
        // 沒有授權的連線不升級。
        let refused =
            shares::snapshot_for_read(&lab.state, &lab.id, Limits::default(), None, || {
                Err(PoolError::not_shared())
            });
        assert_eq!(refused.unwrap_err().code, "not_shared");
        // 舊版 B 讀不了按分支記錄的歷史，在升級之前就擋下。
        let old = shares::ensure_branch_capability(&lab.state, &lab.id, false, || "B".into());
        assert_eq!(old.unwrap_err().code, "unsupported_version");
        lab.assert_untouched(&before, "連線之前");

        // 觸發升級的那次連線不能接著傳：對方手上還是舊世代。
        assert_eq!(lab.open().unwrap_err().code, "rebuilt", "{branch}");
        lab.assert_upgraded(branch, branch);
        let tip = lab.share().head;
        let again = lab.open().unwrap();
        assert_eq!((again.changed, again.head), (false, tip), "{branch}");
        lab.assert_upgraded(branch, "再次連線");
        assert_eq!(lab.check().unwrap().changed, Some(false));
        assert_eq!(files(&lab.root), source, "{branch}：來源不能有變化");
    }
}

#[test]
fn a_share_without_git_is_upgraded_in_place() {
    let lab = Lab::local();
    let old = lab.share().head.unwrap();
    assert_eq!(lab.check().unwrap().changed, Some(false));
    assert_eq!(lab.share().format, 0, "檢查不寫入");

    // 沒有改動：不多一個提交，只補分支與格式。
    let same = lab.open().unwrap();
    assert_eq!((same.changed, same.head.as_ref()), (false, Some(&old)));
    let row = lab.share();
    assert_eq!((row.format, row.epoch), (1, 1));
    assert_eq!(row.source.branch.as_deref(), Some("main"));
    assert_eq!(row.source.versioned, Some(false));

    // 有改動：接在原本的歷史之後。
    downgrade(&lab.state);
    fs::write(lab.root.join("a.txt"), "changed\n").unwrap();
    assert_eq!(lab.check().unwrap().changed, Some(true));
    let next = lab.open().unwrap().head.unwrap();
    assert_eq!(
        shadow_git(&lab.paths, &["rev-parse", &format!("{next}^")]),
        old
    );
    assert_eq!((lab.share().format, lab.share().epoch), (1, 1));

    // 還沒有任何歷史。
    downgrade(&lab.state);
    shadow_git(&lab.paths, &["update-ref", "-d", "refs/heads/main"]);
    lab.state
        .store
        .0
        .lock()
        .unwrap()
        .execute_batch("UPDATE pool_shares SET head=NULL,applied_commit=NULL;")
        .unwrap();
    assert_eq!(lab.check().unwrap().changed, Some(true));
    let root = lab.open().unwrap().head.unwrap();
    assert_eq!(shadow_git(&lab.paths, &["rev-list", "--count", &root]), "1");
    assert_eq!((lab.share().format, lab.share().epoch), (1, 1));
}

#[tokio::test]
async fn an_interrupted_local_upgrade_finishes_the_same_after_two_restarts() {
    for point in ["objects", "intent", "published", "sqlite"] {
        let lab = Lab::local();
        let old = lab.share().head;
        fs::write(lab.root.join("a.txt"), "changed\n").unwrap();
        super::history::INTERRUPT.with(|p| p.set(point));
        assert!(lab.open().is_err(), "{point}");
        super::history::INTERRUPT.with(|p| p.set(""));
        let published = ["published", "sqlite"].contains(&point);
        for _ in 0..2 {
            lab.restart().await;
            let now = lab.share();
            assert_eq!(now.format, u64::from(published), "{point}");
            assert_eq!(now.head != old, published, "{point}");
            assert_eq!((now.epoch, now.state.as_str()), (1, "active"), "{point}");
        }
        let head = lab.open().unwrap().head;
        assert_eq!((lab.share().format, lab.share().head), (1, head), "{point}");
        assert_eq!(
            shadow_git(&lab.paths, &["rev-list", "--count", "main"]),
            "2"
        );
    }
}

#[test]
fn an_unsettled_source_is_never_upgraded() {
    // (情況, 弄成這樣, 恢復, 連線的錯誤碼；空字串是照舊提供已有的歷史)
    type Step = fn(&Lab);
    let cases: [(&str, Step, Step, &str); 5] = [
        (
            "detached",
            |lab| drop(lab.git(&["switch", "-q", "--detach"])),
            |lab| drop(lab.git(&["switch", "-q", "feature"])),
            "",
        ),
        (
            "rebase",
            |lab| {
                lab.git(&["switch", "-q", "--detach"]);
                fs::create_dir(lab.root.join(".git/rebase-merge")).unwrap();
            },
            |lab| {
                fs::remove_dir(lab.root.join(".git/rebase-merge")).unwrap();
                lab.git(&["switch", "-q", "feature"]);
            },
            "",
        ),
        (
            "別人的鎖",
            |lab| fs::write(lab.root.join(".git/index.lock"), "other").unwrap(),
            |lab| {
                let lock = lab.root.join(".git/index.lock");
                assert_eq!(fs::read(&lock).unwrap(), b"other", "不能動別人的鎖");
                fs::remove_file(lock).unwrap();
            },
            "busy",
        ),
        (
            "資料夾不在",
            |lab| fs::rename(&lab.root, lab.root.with_extension("away")).unwrap(),
            |lab| {
                fs::rename(lab.root.with_extension("away"), &lab.root).unwrap();
                lab.state
                    .store
                    .0
                    .lock()
                    .unwrap()
                    .execute_batch("UPDATE pool_shares SET state='active';")
                    .unwrap();
            },
            "missing",
        ),
        (
            "倉庫損壞",
            |lab| fs::write(lab.root.join(".git/HEAD"), "broken\n").unwrap(),
            |lab| fs::write(lab.root.join(".git/HEAD"), "ref: refs/heads/feature\n").unwrap(),
            "branch_unavailable",
        ),
    ];
    for (name, enter, leave, code) in cases {
        let lab = Lab::git_on("feature");
        let before = (lab.share(), refs(&lab.paths));
        // 不論什麼情況都不能把改動記到舊的 `main`。
        fs::write(lab.root.join("a.txt"), "changed\n").unwrap();
        enter(&lab);
        for _ in 0..2 {
            match lab.open() {
                Ok(outcome) => {
                    assert_eq!(code, "", "{name}");
                    assert_eq!(outcome.head, before.0.head, "{name}");
                    assert_ne!(outcome.source.sync_state, frame::SyncState::Active);
                }
                Err(error) => assert_eq!(error.code, code, "{name}：{}", error.message),
            }
            lab.assert_untouched(&before, name);
        }
        leave(&lab);
        fs::write(lab.root.join("a.txt"), "a\n").unwrap();
        assert_eq!(lab.open().unwrap_err().code, "rebuilt", "{name}");
        lab.assert_upgraded("feature", name);
    }
}

#[test]
fn a_paused_or_blocked_share_is_not_upgraded() {
    let lab = Lab::git_on("feature");
    let before = (lab.share(), refs(&lab.paths));
    let set = |sql: &str| {
        lab.state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(sql)
            .unwrap()
    };
    set("UPDATE pool_shares SET state='paused';");
    assert_eq!(lab.open().unwrap_err().code, "paused");
    lab.assert_untouched(&before, "已暫停");

    set("UPDATE pool_shares SET state='active';");
    // 還有沒處理完的寫回：先處理完，不能由升級略過。
    set(&format!(
        "INSERT INTO pool_transactions(id,share_id,state,items,created_at,updated_at)
         VALUES('00000000-0000-4000-8000-000000000001','{}','recovery_required','[]',1,1);",
        lab.id
    ));
    assert_eq!(lab.open().unwrap_err().code, "blocked");
    lab.assert_untouched(&before, "有衝突");
    set("DELETE FROM pool_transactions;");

    // 已暫停的共享手動重建會一併升級，但仍是暫停。
    set("UPDATE pool_shares SET state='paused';");
    let rebuilt = shares::rebuild(&lab.state, &lab.id, Limits::default()).unwrap();
    assert_eq!((rebuilt.state.as_str(), rebuilt.epoch), ("paused", 2));
    assert_eq!(lab.share().format, 1);
    assert_eq!(rebuilt.source.branch.as_deref(), Some("feature"));
    assert!(refs(&lab.paths).keys().eq(["feature"]));
}

const REBUILD_POINTS: [&str; 6] = [
    "staged",
    "intent",
    "old_moved",
    "swapped",
    "sqlite",
    "cleanup",
];

#[tokio::test]
async fn an_interrupted_git_upgrade_finishes_the_same_after_two_restarts() {
    // 六個檢查點全數執行「重啟兩次」核對；不重啟直接連線補完則涵蓋意圖前（staged）、交換中（old_moved）與已完成（cleanup）三種分支。
    let cases = [
        (REBUILD_POINTS[0], true),
        (REBUILD_POINTS[0], false),
        (REBUILD_POINTS[1], true),
        (REBUILD_POINTS[2], true),
        (REBUILD_POINTS[2], false),
        (REBUILD_POINTS[3], true),
        (REBUILD_POINTS[4], true),
        (REBUILD_POINTS[5], true),
        (REBUILD_POINTS[5], false),
    ];
    for (point, restart) in cases {
        let lab = Lab::git_on("feature");
        let before = (lab.share(), refs(&lab.paths));
        let source = files(&lab.root);
        rebuild::INTERRUPT.with(|p| p.set(point));
        assert!(lab.open().is_err(), "{point}");
        rebuild::INTERRUPT.with(|p| p.set(""));
        if restart {
            for _ in 0..2 {
                lab.restart().await;
                if point == "staged" {
                    lab.assert_untouched(&before, point);
                } else {
                    lab.assert_upgraded("feature", point);
                }
            }
        }
        if point == "staged" || !restart {
            // 沒有重啟：下一次連線接著做完，也不能直接接著傳。
            let done = lab.share().epoch == 2;
            let next = lab.open();
            assert_eq!(next.is_ok(), done, "{point}");
            assert!(done || next.unwrap_err().code == "rebuilt", "{point}");
        }
        lab.assert_upgraded("feature", point);
        assert!(!lab.open().unwrap().changed, "{point}");
        lab.assert_upgraded("feature", point);
        assert_eq!(files(&lab.root), source, "{point}：來源不能有變化");
    }
}

#[tokio::test]
async fn rebuilding_follows_the_branch_the_source_is_on() {
    for point in [
        "",
        "staged",
        "intent",
        "old_moved",
        "swapped",
        "sqlite",
        "cleanup",
    ] {
        let lab = Lab::git_on("feature");
        assert_eq!(lab.open().unwrap_err().code, "rebuilt");
        // 切到另一個分支，還沒有連線就重建。
        lab.git(&["switch", "-q", "-c", "other"]);
        rebuild::INTERRUPT.with(|p| p.set(point));
        let result = shares::rebuild(&lab.state, &lab.id, Limits::default());
        rebuild::INTERRUPT.with(|p| p.set(""));
        assert_eq!(result.is_ok(), point.is_empty(), "{point}");
        for _ in 0..2 {
            lab.restart().await;
            let (epoch, branch) = if point == "staged" {
                (2, "feature")
            } else {
                (3, "other")
            };
            let now = lab.share();
            assert_eq!((now.format, now.epoch), (1, epoch), "{point}");
            assert_eq!(now.source.branch.as_deref(), Some(branch), "{point}");
            assert_eq!(
                refs(&lab.paths),
                BTreeMap::from([(branch.to_owned(), now.head.unwrap())]),
                "{point}"
            );
            lab.assert_clean(point);
        }
    }

    // 不在任何分支上時不猜，什麼都不改。
    let lab = Lab::git_on("feature");
    lab.git(&["switch", "-q", "--detach"]);
    let before = (lab.share(), refs(&lab.paths));
    let error = shares::rebuild(&lab.state, &lab.id, Limits::default()).unwrap_err();
    assert_eq!(error.code, "paused");
    lab.assert_untouched(&before, "手動重建");
}

#[test]
fn relinking_an_old_share_never_mixes_the_two_folders() {
    let lab = Lab::local();
    let before = (lab.share(), refs(&lab.paths));
    let other = lab.root.with_extension("other");
    fs::create_dir_all(other.join("sub")).unwrap();
    fs::write(other.join("a.txt"), "other\n").unwrap();
    fs::write(other.join("sub/b.txt"), "other\n").unwrap();
    git_at(&other, &["init", "-q", "-b", "feature"]);
    git_at(&other, &["add", "."]);
    git_at(&other, &["commit", "-qm", "one"]);
    shares::update(
        &lab.state,
        &lab.id,
        shares::PatchShareInput {
            path: Some(other.to_str().unwrap().into()),
            confirm: Some(true),
            ..Default::default()
        },
        Limits::default(),
    )
    .unwrap();
    lab.assert_untouched(&before, "重新關聯");
    assert_eq!(lab.open().unwrap_err().code, "rebuilt");
    let tip = lab.share().head.unwrap();
    assert_eq!(
        shadow_git(&lab.paths, &["show", &format!("{tip}:a.txt")]),
        "other"
    );
    assert_eq!(shadow_git(&lab.paths, &["rev-list", "--count", &tip]), "1");
}

#[test]
fn closing_other_transfers_spares_the_one_that_asked() {
    use super::flows::{Flows, Side};
    use std::time::Duration;
    let lab = Lab::local();
    let enter = |share: &str| {
        Flows::enter(
            &lab.state,
            Side::Incoming {
                credential: None,
                server: None,
                backend: uuid::Uuid::new_v4().to_string(),
                share: share.into(),
                service: frame::Service::UploadPack,
            },
        )
        .unwrap()
    };
    let (asking, waiting, running, elsewhere) =
        (enter("one"), enter("one"), enter("one"), enter("two"));
    running.group(Some(u32::MAX));
    let close = |limit| {
        lab.state
            .pool_flows
            .close_others("one", Some(asking.id()), rebuild::REBUILT, limit)
    };
    assert!(!close(Duration::ZERO), "Git 還沒退出");
    assert_eq!(asking.reason(), None);
    assert_eq!(elsewhere.reason(), None);
    assert_eq!(waiting.reason(), Some(rebuild::REBUILT));
    std::thread::scope(|scope| {
        scope.spawn(|| {
            std::thread::sleep(Duration::from_millis(60));
            running.group(None);
        });
        assert!(close(Duration::from_secs(5)));
    });
}

/// 升級前收下、還沒寫回的推送：事務沒有記錄分支。之後來源開始由 Git 管理。
fn old_transaction(stage: &str) -> Test {
    let t = Test::new();
    downgrade(&t.state);
    match stage {
        "prepared" => (),
        "accepted" => {
            let mut j = t.j.clone();
            j.transition(&t.artifacts, Phase::Accepted, None).unwrap();
        }
        "applying" => {
            // 寫了一項之後中斷。
            let mut j = t.j.clone();
            j.transition(&t.artifacts, Phase::Applying, None).unwrap();
            let halted = recover::settle_with_hook(
                &t.state,
                &t.share,
                &t.paths,
                &t.artifacts,
                &t.j.id,
                |point, index| match (point, index) {
                    (Point::AfterItem, 0) => Err(PoolError::conflict("stopping", "停在这里")),
                    _ => Ok(()),
                },
            );
            assert_eq!(halted.err().unwrap().code, "stopping");
        }
        _ => {
            // 選過處理方式，寫到一半中斷。
            fs::write(t.source().join("nested/b.txt"), "local b").unwrap();
            assert_eq!(t.settle(|_, _| Ok(())).phase, Phase::RecoveryRequired);
            let halted = resolve::resolve_with_hook(
                &t.state,
                &t.share.id,
                &t.j.id,
                resolve::Input {
                    action: resolve::Action::ApplyB,
                    seen: seen(&t),
                    theirs: Vec::new(),
                },
                |point, index| match (point, index) {
                    (Point::AfterItem, 0) => Err(PoolError::conflict("stopping", "停在这里")),
                    _ => Ok(()),
                },
            );
            assert_eq!(halted.unwrap_err().code, "stopping");
            assert!(resolve::plan_file(&t.artifacts).exists());
        }
    }
    git_at(&t.source(), &["init", "-q", "-b", "feature"]);
    git_at(&t.source(), &["add", "."]);
    git_at(&t.source(), &["commit", "-qm", "one"]);
    t
}

fn detail(t: &Test) -> serde_json::Value {
    super::transactions::detail(&t.state, &t.share.id, &t.j.id, true).unwrap()
}
fn seen(t: &Test) -> Option<String> {
    detail(t)["seen"].as_str().map(str::to_owned)
}
fn journal_of(t: &Test) -> Journal {
    Journal::validated(&t.artifacts, &t.share.id, &t.j.id).unwrap()
}
async fn restart(t: &Test) {
    recover::startup(AppState::for_test(t.dir.path()))
        .await
        .unwrap();
}
fn row(t: &Test) -> ShareRecord {
    shares::load_share(&t.state.store, &t.share.id)
        .unwrap()
        .unwrap()
}
fn open(t: &Test) -> Result<super::snapshot::SnapshotOutcome, PoolError> {
    recover::continue_waiting(&t.state, &t.share.id)?;
    shares::snapshot_share_inner(&t.state, &t.share.id, Limits::default())
}

const STAGES: [&str; 4] = ["prepared", "accepted", "applying", "resolving"];

#[tokio::test]
async fn an_old_transaction_never_writes_into_a_git_source_by_itself() {
    for stage in STAGES {
        let t = old_transaction(stage);
        let source = files(&t.source());
        for _ in 0..2 {
            restart(&t).await;
            assert_eq!(files(&t.source()), source, "{stage}：來源不能有變化");
            let j = journal_of(&t);
            assert_eq!(j.phase, Phase::RecoveryRequired, "{stage}");
            assert!(!j.waiting() && j.adopted.is_none(), "{stage}");
            let share = row(&t);
            assert_eq!((share.state.as_str(), share.format), ("blocked", 0));
        }
        // 連線也不能略過它自動升級。
        assert_eq!(open(&t).unwrap_err().code, "blocked", "{stage}");
        assert_eq!(files(&t.source()), source, "{stage}");
        let detail = detail(&t);
        assert_eq!(detail["source"]["branch"], "feature", "{stage}：{detail}");
        assert_eq!(detail["waiting"], false, "{stage}");
        assert!(detail["seen"].is_string() && detail["abandonSeen"].is_string());
        assert!(detail["message"].as_str().unwrap().contains("没有记录分支"));
    }
}

#[tokio::test]
async fn an_old_transaction_is_finished_on_the_branch_the_user_confirmed() {
    // 四種階段全跑並輪流搭配套用與還原；已寫入部分檔案的 applying 同時驗證套用與還原兩條路徑。
    for (stage, action) in [
        (STAGES[0], resolve::Action::ApplyB),
        (STAGES[1], resolve::Action::Restore),
        (STAGES[2], resolve::Action::ApplyB),
        (STAGES[2], resolve::Action::Restore),
        (STAGES[3], resolve::Action::ApplyB),
    ] {
        let t = old_transaction(stage);
        restart(&t).await;
        let viewed = seen(&t);
        // 查看之後切換了分支：檔案一樣也要重新確認。
        git_at(&t.source(), &["switch", "-q", "-c", "other"]);
        let source = files(&t.source());
        let resolve = |seen| {
            resolve::resolve(
                &t.state,
                &t.share.id,
                &t.j.id,
                resolve::Input {
                    action,
                    seen,
                    theirs: Vec::new(),
                },
            )
        };
        assert_eq!(
            resolve(viewed.clone()).unwrap_err().code,
            "conflict_changed"
        );
        assert_eq!(files(&t.source()), source, "{stage}");
        assert_eq!(journal_of(&t).adopted, None);
        git_at(&t.source(), &["switch", "-q", "feature"]);

        resolve(viewed).unwrap();
        let j = journal_of(&t);
        assert!(j.finished(), "{stage}");
        assert_eq!(j.adopted.as_deref(), Some("feature"));
        assert_eq!(j.branch, None, "影子倉庫裡仍是 main");
        let written = action == resolve::Action::ApplyB;
        assert_eq!(t.source().join("z.txt").exists(), written, "{stage}");
        assert_eq!(
            fs::read_to_string(t.source().join("a.txt")).unwrap(),
            if written { "new a" } else { "old a" },
            "{stage}"
        );
        assert_eq!(refs(&t.paths).keys().collect::<Vec<_>>(), ["main"]);
        assert!(!t.source().join(".git/index.lock").exists());
        assert_eq!(row(&t).state, "active", "{stage}");

        // 處理完才升級。
        assert_eq!(open(&t).unwrap_err().code, "rebuilt", "{stage}");
        let share = row(&t);
        assert_eq!((share.format, share.epoch), (1, 2));
        assert_eq!(refs(&t.paths).keys().collect::<Vec<_>>(), ["feature"]);
    }
}

#[tokio::test]
async fn an_old_transaction_can_be_abandoned() {
    for detached in [false, true] {
        let t = old_transaction("applying");
        restart(&t).await;
        if detached {
            git_at(&t.source(), &["switch", "-q", "--detach"]);
        }
        let source = files(&t.source());
        let detail = detail(&t);
        assert_eq!(detail["seen"].is_string(), !detached, "{detail}");
        let seen = detail["abandonSeen"].as_str().unwrap().to_owned();
        abandon::abandon(&t.state, &t.share.id, &t.j.id, abandon::Input { seen }).unwrap();
        assert_eq!(journal_of(&t).phase, Phase::Abandoned);
        assert_eq!(files(&t.source()), source);
        assert_eq!(row(&t).state, "active");
        if detached {
            git_at(&t.source(), &["switch", "-q", "feature"]);
        }
        assert_eq!(open(&t).unwrap_err().code, "rebuilt");
        assert_eq!(row(&t).format, 1);
    }
}

#[tokio::test]
async fn a_confirmed_old_transaction_only_continues_on_that_branch() {
    let t = old_transaction("accepted");
    restart(&t).await;
    assert!(detail(&t)["branch"].is_null(), "還沒選處理方式");
    let halted = resolve::resolve_with_hook(
        &t.state,
        &t.share.id,
        &t.j.id,
        resolve::Input {
            action: resolve::Action::ApplyB,
            seen: seen(&t),
            theirs: Vec::new(),
        },
        |point, index| match (point, index) {
            (Point::AfterItem, 0) => Err(PoolError::conflict("stopping", "停在这里")),
            _ => Ok(()),
        },
    );
    assert_eq!(halted.unwrap_err().code, "stopping");
    assert_eq!(journal_of(&t).adopted.as_deref(), Some("feature"));
    // 詳情與推送狀態都說明綁定的分支，畫面才判斷得出來源有沒有回到這裡。
    let shown = |why: &str| {
        let detail = detail(&t);
        assert_eq!(detail["branch"], "feature", "{why}：{detail}");
        assert_eq!(detail["unfinished"], "apply_b", "{why}：{detail}");
        let query = super::transactions::Status {
            stream: None,
            commit: Some(t.j.new.clone()),
        };
        let status = super::transactions::status(&t.state, &t.share.id, query).unwrap();
        assert_eq!(status["branch"], "feature", "{why}：{status}");
    };
    shown("中斷之後");

    git_at(&t.source(), &["switch", "-q", "-c", "other"]);
    shown("切換到別的分支");
    let source = files(&t.source());
    for _ in 0..2 {
        restart(&t).await;
        let j = journal_of(&t);
        assert!(j.waiting());
        assert!(j.message.unwrap().contains("切换回 feature"));
        assert_eq!(files(&t.source()), source);
    }
    git_at(&t.source(), &["switch", "-q", "feature"]);
    for _ in 0..2 {
        restart(&t).await;
        assert!(journal_of(&t).finished());
        for (name, text) in [
            ("a.txt", "new a"),
            ("nested/b.txt", "new b"),
            ("z.txt", "new z"),
        ] {
            assert_eq!(fs::read_to_string(t.source().join(name)).unwrap(), text);
        }
        assert_eq!(row(&t).state, "active");
    }
}

/// 沒有新欄位的舊意圖照原來的意思收尾，不冒充已升級。
#[test]
fn an_old_rebuild_intent_keeps_the_old_format() {
    let lab = Lab::local();
    rebuild::INTERRUPT.with(|p| p.set("old_moved"));
    assert!(shares::rebuild(&lab.state, &lab.id, Limits::default()).is_err());
    rebuild::INTERRUPT.with(|p| p.set(""));
    let file = rebuild::file(&lab.paths);
    let mut old: serde_json::Value = journal::read_json(&file).unwrap();
    for field in [
        "branch",
        "versioned",
        "source_head",
        "old_branch",
        "old_format",
        "format",
    ] {
        old.as_object_mut().unwrap().remove(field);
    }
    journal::save_json(&file, &old).unwrap();
    rebuild::resume(&lab.state, &lab.share(), &lab.paths).unwrap();
    let now = lab.share();
    assert_eq!((now.format, now.epoch), (0, 2));
    assert_eq!(now.head, refs(&lab.paths).remove("main"));
    lab.assert_clean("舊意圖");
}

impl Lab {
    /// 已照分支記錄、未使用 Git 的共享。
    fn plain() -> Self {
        let lab = Self::local();
        lab.open().unwrap();
        assert_eq!(
            (lab.share().format, lab.share().source.versioned),
            (1, Some(false))
        );
        lab
    }
    /// 已照分支記錄、來源在 `branch` 上的共享。
    fn on_branch(branch: &str) -> Self {
        let lab = Self::git_on(branch);
        assert_eq!(lab.open().unwrap_err().code, "rebuilt");
        assert!(!lab.open().unwrap().changed);
        lab
    }
    fn hide_git(&self) {
        fs::rename(self.root.join(".git"), self.root.with_extension("git")).unwrap();
    }
    fn restore_git(&self) {
        fs::rename(self.root.with_extension("git"), self.root.join(".git")).unwrap();
    }
    /// 與升級前後無關的可見狀態：資料列、引用、分支紀錄。
    fn recorded(&self) -> String {
        let row = self.share();
        let branches: Vec<String> = {
            let db = self.state.store.0.lock().unwrap();
            let mut sql = db
                .prepare("SELECT branch||' '||tip||' '||COALESCE(source_head,'-') FROM pool_share_branches ORDER BY 1")
                .unwrap();
            let rows = sql.query_map([], |row| row.get(0)).unwrap();
            rows.map(Result::unwrap).collect()
        };
        format!(
            "{} {} {} {:?} {:?} {:?} {branches:?} {:?}",
            row.state,
            row.epoch,
            row.format,
            row.source,
            row.head,
            row.applied_commit,
            refs(&self.paths)
        )
    }
    fn archived(&self) -> Vec<String> {
        shadow::references(&self.paths, "refs/tap/archive")
            .unwrap()
            .into_values()
            .collect()
    }
    /// 影子倉庫裡已有同名、但與本地的 `main` 無關的分支。
    fn unrelated(&self, branch: &str) -> String {
        let main = self.share().head.unwrap();
        let tip = shadow_git(
            &self.paths,
            &[
                "-c",
                "user.name=test",
                "-c",
                "user.email=test@example.org",
                "commit-tree",
                "-m",
                "before",
                &format!("{main}^{{tree}}"),
            ],
        );
        shadow_git(
            &self.paths,
            &["update-ref", &format!("refs/heads/{branch}"), &tip],
        );
        tip
    }
    /// 接續成 `branch`：公開的只有它。內容相同（`edited` 為否）時就是本地 `main` 最後的提交，否則以它為唯一的父提交。
    fn assert_adopted(&self, branch: &str, local: &str, edited: bool, why: &str) {
        let row = self.share();
        let tip = row.head.clone().unwrap();
        assert_eq!((row.format, row.epoch), (1, 1), "{why}");
        assert_eq!(row.state, "active", "{why}");
        assert_eq!(row.source.branch.as_deref(), Some(branch), "{why}");
        assert_eq!(row.source.versioned, Some(true), "{why}");
        assert_eq!(row.applied_commit.as_ref(), Some(&tip), "{why}");
        assert_eq!(
            refs(&self.paths),
            BTreeMap::from([(branch.to_owned(), tip.clone())]),
            "{why}"
        );
        if edited {
            let parent = shadow_git(&self.paths, &["log", "-1", "--format=%P", &tip]);
            assert_eq!(parent, local, "{why}");
        } else {
            assert_eq!(tip, local, "{why}：不新增提交");
        }
        assert!(self.archived().iter().any(|tip| tip == local), "{why}");
        shadow_git(&self.paths, &["fsck", "--strict"]);
        self.assert_clean(why);
    }
}

#[tokio::test]
async fn a_missing_git_folder_pauses_until_it_is_back() {
    for branch in ["feature", "main"] {
        let lab = Lab::on_branch(branch);
        let before = lab.recorded();
        let head = lab.share().head;
        let source = files(&lab.root);

        lab.hide_git();
        fs::write(lab.root.join("a.txt"), "changed\n").unwrap();
        for round in ["第一次", "重啟", "再重啟"] {
            let seen = lab.check().unwrap();
            assert_eq!(seen.source.sync_state, frame::SyncState::PausedNoGit);
            assert_eq!((seen.source.branch, &seen.head), (None, &head), "{round}");
            let listed = shares::get(&lab.state, &lab.id, false).unwrap().share;
            assert_eq!(listed.source.sync_state, frame::SyncState::PausedNoGit);
            // 已有的歷史照常可以取得，只是不記錄新的內容。
            let read = lab.open().unwrap();
            assert_eq!((read.changed, &read.head), (false, &head), "{round}");
            assert_eq!(read.source.sync_state, frame::SyncState::PausedNoGit);
            let old = shares::ensure_branch_capability(&lab.state, &lab.id, false, || "B".into());
            assert_eq!(old.unwrap_err().code, "unsupported_version");
            assert_eq!(lab.recorded(), before, "{branch}：{round}");
            lab.restart().await;
        }

        // `.git` 回來就恢復，沒有多餘的提交。
        fs::write(lab.root.join("a.txt"), "a\n").unwrap();
        lab.restore_git();
        assert_eq!(files(&lab.root), source);
        assert_eq!(lab.check().unwrap().changed, Some(false));
        let back = lab.open().unwrap();
        assert_eq!((back.changed, &back.head), (false, &head), "{branch}");
        assert_eq!(back.source.sync_state, frame::SyncState::Active);
        assert_eq!(lab.recorded(), before, "{branch}：恢復");
        assert!(lab.archived().is_empty(), "{branch}");
    }
}

#[tokio::test]
async fn rebuilding_is_the_way_out_when_git_is_gone_for_good() {
    let lab = Lab::on_branch("feature");
    lab.hide_git();
    shares::rebuild(&lab.state, &lab.id, Limits::default()).unwrap();
    lab.restart().await;
    let row = lab.share();
    let local = row.head.unwrap();
    assert_eq!((row.epoch, row.source.versioned), (3, Some(false)));
    assert_eq!(row.source.branch.as_deref(), Some("main"));
    assert_eq!(
        refs(&lab.paths),
        BTreeMap::from([("main".to_owned(), local.clone())])
    );
    assert!(!lab.open().unwrap().changed);

    // 之後又由 Git 管理：從這份本地歷史接續，不接回重建之前的分支。
    lab.restore_git();
    let next = lab.open().unwrap().head.unwrap();
    assert_eq!(next, local, "內容沒變，直接沿用本地的 main");
    assert_eq!(refs(&lab.paths), BTreeMap::from([("feature".into(), next)]));
}

#[test]
fn a_local_share_that_joins_git_continues_on_its_branch() {
    for (branch, edited) in [
        ("feature", false),
        ("feature", true),
        ("main/x", false),
        ("main/x", true),
    ] {
        let lab = Lab::plain();
        let local = lab.share().head.unwrap();
        if edited {
            fs::write(lab.root.join("a.txt"), "edited\n").unwrap();
        }
        lab.init(branch);
        let source = files(&lab.root);
        let before = lab.recorded();

        let seen = lab.check().unwrap();
        assert_eq!(seen.source.branch.as_deref(), Some(branch));
        assert_eq!((seen.head, seen.changed), (None, Some(true)), "{branch}");
        assert_eq!(lab.recorded(), before, "{branch}：檢查不寫入");
        assert_eq!(files(&lab.root), source, "{branch}：來源不能有變化");
        // 不在分支上時維持本地的歷史，等到有分支才接續。
        lab.git(&["switch", "-q", "--detach"]);
        let source = files(&lab.root);
        assert!(!lab.open().unwrap().changed);
        assert_eq!(lab.recorded(), before, "{branch}：不在分支上");
        assert_eq!(files(&lab.root), source, "{branch}：來源不能有變化");
        lab.git(&["switch", "-q", branch]);
        let source = files(&lab.root);

        // 內容相同時提交沒變，仍要當成有變化：對方才知道分支換了。
        assert!(lab.open().unwrap().changed, "{branch}");
        lab.assert_adopted(branch, &local, edited, branch);
        assert_eq!(
            shadow_git(&lab.paths, &["diff", "--name-only", &local, branch]),
            if edited { "a.txt" } else { "" }
        );
        let seen = lab.check().unwrap();
        assert_eq!(seen.source.branch.as_deref(), Some(branch));
        assert_eq!((seen.head, seen.changed), (lab.share().head, Some(false)));
        assert_eq!(lab.archived(), [local.clone()], "{branch}：只歸檔一次");
        let done = lab.recorded();
        assert!(!lab.open().unwrap().changed, "{branch}");
        assert_eq!(lab.recorded(), done, "{branch}：再次連線");
        assert_eq!(files(&lab.root), source, "{branch}：來源不能有變化");
    }

    // 接續之後真的建立 `main`：另起一段歷史。
    let lab = Lab::plain();
    let local = lab.share().head.unwrap();
    lab.init("feature");
    lab.open().unwrap();
    lab.git(&["switch", "-q", "-c", "main"]);
    let main = lab.open().unwrap().head.unwrap();
    assert_eq!(
        shadow_git(&lab.paths, &["rev-list", "--count", &main]),
        "1",
        "不接回撤下的 {local}"
    );
    assert_eq!(refs(&lab.paths).len(), 2);
}

#[tokio::test]
async fn joining_git_on_main_continues_in_place() {
    for point in ["", "sqlite"] {
        let lab = Lab::plain();
        let head = lab.share().head;
        let before = refs(&lab.paths);
        lab.init("main");
        super::history::INTERRUPT.with(|p| p.set(point));
        assert_eq!(lab.open().is_ok(), point.is_empty());
        super::history::INTERRUPT.with(|p| p.set(""));
        for _ in 0..2 {
            lab.restart().await;
            let read = lab.open().unwrap();
            assert_eq!((read.changed, &read.head), (false, &head), "{point}");
            let row = lab.share();
            assert_eq!((row.epoch, row.source.versioned), (1, Some(true)));
            assert_eq!(refs(&lab.paths), before, "{point}");
            let source_head = lab.git(&["rev-parse", "HEAD"]);
            assert!(lab.recorded().contains(&source_head), "{point}");
        }
        assert!(lab.archived().is_empty());
        fs::write(lab.root.join("a.txt"), "next\n").unwrap();
        let next = lab.open().unwrap().head.unwrap();
        let parent = shadow_git(&lab.paths, &["rev-parse", &format!("{next}^")]);
        assert_eq!(Some(parent), head);
    }
}

/// 影子倉庫裡在接續之前就有的同名分支。
#[derive(Clone, Copy, Debug, PartialEq)]
enum Existing {
    None,
    Unrelated,
    /// 剛好指向本地 `main` 最後的提交：內容沒變時，公開前後的引用一樣。
    SameTip,
}

#[tokio::test]
async fn an_interrupted_join_finishes_the_same_after_two_restarts() {
    // 七個檢查點全跑，並保留所有產品耦合分支：
    // - SameTip && !edited（intent.old == Some(intent.new)，意圖落盤即走 finish_checked 的未釘選／已釘選／已撤下三段）；
    // - SameTip && edited（intent.new 為新提交，未發布前走 restore_checked 還原）；
    // - None 與 Unrelated 在 edited 為真／假時對 main 還原與既有同名分支歸檔保留，並交替驗證重啟兩次與免重啟直接連線。
    let cases = [
        (Existing::SameTip, false, "objects", true),
        (Existing::SameTip, false, "pinned", false),
        (Existing::SameTip, false, "intent", true),
        (Existing::SameTip, false, "intent", false),
        (Existing::SameTip, false, "archive", true),
        (Existing::SameTip, false, "withdraw", true),
        (Existing::SameTip, false, "published", true),
        (Existing::SameTip, false, "sqlite", false),
        (Existing::SameTip, true, "pinned", true),
        (Existing::SameTip, true, "intent", true),
        (Existing::SameTip, true, "withdraw", false),
        (Existing::None, true, "objects", false),
        (Existing::None, false, "intent", true),
        (Existing::None, true, "archive", false),
        (Existing::None, true, "withdraw", true),
        (Existing::None, false, "published", true),
        (Existing::Unrelated, false, "pinned", true),
        (Existing::Unrelated, true, "withdraw", true),
        (Existing::Unrelated, true, "published", false),
        (Existing::Unrelated, false, "sqlite", true),
    ];
    for (existing, edited, point, restart) in cases {
        let why = format!("{point}，同名分支：{existing:?}，有改動：{edited}，重啟：{restart}");
        let lab = Lab::plain();
        let local = lab.share().head.unwrap();
        let old = match existing {
            Existing::None => None,
            Existing::Unrelated => Some(lab.unrelated("feature")),
            Existing::SameTip => {
                shadow_git(&lab.paths, &["update-ref", "refs/heads/feature", &local]);
                Some(local.clone())
            }
        };
        if edited {
            fs::write(lab.root.join("a.txt"), "edited\n").unwrap();
        }
        lab.init("feature");
        let source = files(&lab.root);
        let before = lab.recorded();
        super::history::INTERRUPT.with(|p| p.set(point));
        assert!(lab.open().is_err(), "{why}");
        super::history::INTERRUPT.with(|p| p.set(""));
        if restart {
            // 同名分支原本就是要公開的提交時，意圖落盤就等於已公開。
            let published = ["published", "sqlite"].contains(&point)
                || existing == Existing::SameTip
                    && !edited
                    && !["objects", "pinned"].contains(&point);
            for _ in 0..2 {
                lab.restart().await;
                if published {
                    lab.assert_adopted("feature", &local, edited, &why);
                } else {
                    // 還沒公開新分支：`main` 還原，與中斷之前相同。
                    assert_eq!(lab.recorded(), before, "{why}");
                }
            }
        }
        lab.open().unwrap();
        lab.assert_adopted("feature", &local, edited, &why);
        assert!(!lab.open().unwrap().changed, "{why}");
        assert_eq!(
            shadow_git(&lab.paths, &["rev-list", "--count", "feature"]),
            if edited { "2" } else { "1" },
            "{why}：沒有多餘的提交"
        );
        if let Some(old) = old {
            assert!(lab.archived().contains(&old), "{why}：原來的分支要保留");
        }
        assert_eq!(files(&lab.root), source, "{why}：來源不能有變化");
    }
}

/// 改到另一個由 Git 管理的資料夾時中斷，而同名分支原本就指向要公開的提交：資料庫還是原來的資料夾，照原樣還原。
#[tokio::test]
async fn an_interrupted_relink_that_joins_git_is_undone() {
    for point in ["intent", "archive", "withdraw", "published"] {
        let lab = Lab::plain();
        let local = lab.share().head.unwrap();
        shadow_git(&lab.paths, &["update-ref", "refs/heads/feature", &local]);
        let before = lab.recorded();
        let other = lab.root.with_extension("other");
        fs::create_dir_all(other.join("sub")).unwrap();
        fs::write(other.join("a.txt"), "a\n").unwrap();
        fs::write(other.join("sub/b.txt"), "b\n").unwrap();
        git_at(&other, &["init", "-q", "-b", "feature"]);
        git_at(&other, &["add", "."]);
        git_at(&other, &["commit", "-qm", "one"]);
        super::history::INTERRUPT.with(|p| p.set(point));
        let moved = shares::update(
            &lab.state,
            &lab.id,
            shares::PatchShareInput {
                path: Some(other.to_str().unwrap().into()),
                confirm: Some(true),
                ..Default::default()
            },
            Limits::default(),
        );
        super::history::INTERRUPT.with(|p| p.set(""));
        assert!(moved.is_err(), "{point}");
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(lab.recorded(), before, "{point}");
        }
        assert!(!lab.open().unwrap().changed, "{point}");
    }
}

/// 接續到一半中斷，沒有重啟就由使用者重建，重建又中斷：先做完重建，不再回頭還原已換掉的 `main`。
#[tokio::test]
async fn rebuilding_over_an_interrupted_join_finishes_the_rebuild() {
    for (join, point) in [
        ("withdraw", "intent"),
        ("published", "intent"),
        ("withdraw", "old_moved"),
        ("published", "swapped"),
        ("withdraw", "sqlite"),
        ("published", "cleanup"),
    ] {
        let why = format!("{join} → {point}");
        let lab = Lab::plain();
        lab.init("feature");
        super::history::INTERRUPT.with(|p| p.set(join));
        assert!(lab.open().is_err(), "{why}");
        super::history::INTERRUPT.with(|p| p.set(""));
        rebuild::INTERRUPT.with(|p| p.set(point));
        assert!(shares::rebuild(&lab.state, &lab.id, Limits::default()).is_err());
        rebuild::INTERRUPT.with(|p| p.set(""));
        for _ in 0..2 {
            lab.restart().await;
            lab.assert_upgraded("feature", &why);
        }
        assert!(!lab.open().unwrap().changed, "{why}");
    }
}

/// 決定升級之後 `.git` 才不見：這次作廢，不把舊歷史換成本地的 `main`。
#[test]
fn an_upgrade_is_dropped_when_git_disappears_midway() {
    let lab = Lab::local();
    // 舊歷史裡有目錄中已經刪除的檔案，換掉就找不回來。
    fs::write(lab.root.join("old.txt"), "only in history\n").unwrap();
    let old = lab.open().unwrap().head.unwrap();
    fs::remove_file(lab.root.join("old.txt")).unwrap();
    lab.open().unwrap();
    downgrade(&lab.state);
    lab.init("feature");
    let before = lab.recorded();
    let state_files = files(&lab.paths.state_dir);

    let (git, away) = (lab.root.join(".git"), lab.root.with_extension("git"));
    super::snapshot::SCAN_HOOK.with(|hook| {
        *hook.borrow_mut() = Some(Box::new(move |_| {
            if git.exists() {
                fs::rename(&git, &away).unwrap();
            }
        }));
    });
    let error = lab.open().unwrap_err();
    super::snapshot::SCAN_HOOK.with(|hook| *hook.borrow_mut() = None);
    assert!(!lab.root.join(".git").exists(), "掛點要真的移走 .git");
    assert_eq!(error.code, "busy");
    assert_eq!(lab.recorded(), before, "世代、格式、引用都不變");
    // 只多了升級時取得的接收鎖，它是空檔，一直留著。
    let mut left = files(&lab.paths.state_dir);
    let lock = left.remove(&lab.paths.state_dir.join("receive.lock"));
    assert!(lock.is_none_or(|content| content.is_empty()));
    assert_eq!(left, state_files);
    assert_eq!(
        shadow_git(&lab.paths, &["show", &format!("{old}:old.txt")]),
        "only in history"
    );
    lab.assert_clean("升級作廢");

    lab.restore_git();
    assert_eq!(lab.open().unwrap_err().code, "rebuilt");
    lab.assert_upgraded("feature", "放回之後");
    assert!(!lab.open().unwrap().changed);
    lab.assert_upgraded("feature", "只升級一次");
}
