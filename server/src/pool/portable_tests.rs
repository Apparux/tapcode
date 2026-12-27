//! 兩個平台都能編譯的等待、處理衝突與放棄測試：來源是真的 Git 倉庫，推送由合成的事務代替（引用已推進、尚未寫回）。
//! 中斷是子程序在檢查點自行中止。Unix 上更細的組合在 `receive/tests.rs`。
use super::{
    abandon,
    history::Target,
    journal::{Artifacts, Blob, Item, Journal, Phase},
    recover,
    resolve::{self, Action},
    shadow::{self, SharePaths},
    shares, snapshot, transactions,
    tree_io::Root,
    writeback, Limits, PoolError,
};
use crate::AppState;
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Arc,
};

const STOP: &str = "TAP_TEST_PORTABLE_STOP";
const WORK: &str = "TAP_TEST_PORTABLE_WORK";
const BASE: &str = "TAP_TEST_PORTABLE_BASE";
/// 中止前留下的檔案：證明子程序真的走到那個檢查點，不是因為別的原因失敗。
const STOPPED: &str = "stopped-at";

/// 只有測試自己開的子程序帶 `STOP`：到達那個檢查點時留下標記並立刻中止，不做任何收尾。
pub(super) fn reached(point: &str) {
    if std::env::var(STOP).is_ok_and(|stop| stop == point) {
        let base = PathBuf::from(std::env::var_os(BASE).unwrap());
        fs::write(base.join(STOPPED), point).unwrap();
        std::process::abort();
    }
}

type Files = BTreeMap<String, Vec<u8>>;

struct Lab {
    _dir: Option<tempfile::TempDir>,
    base: PathBuf,
    repo: PathBuf,
    state: Arc<AppState>,
    paths: SharePaths,
    id: String,
}

impl Lab {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().to_path_buf();
        let repo = base.join("source");
        fs::create_dir_all(repo.join("nested")).unwrap();
        fs::write(base.join("gitconfig"), "").unwrap();
        for (name, text) in [
            ("a.txt", "old a"),
            ("gone.txt", "bye"),
            ("nested/b.txt", "old b"),
        ] {
            fs::write(repo.join(name), text).unwrap();
        }
        let state = AppState::for_test(&base);
        let mut lab = Self {
            _dir: Some(dir),
            paths: SharePaths::for_share(&base, ""),
            base,
            repo,
            state,
            id: String::new(),
        };
        lab.git(&["init", "-q", "-b", "feature-a"]);
        lab.git(&["add", "."]);
        lab.git(&["commit", "-qm", "start"]);
        lab.git(&["branch", "main"]);
        let input = shares::CreateShareInput {
            path: lab.repo.to_string_lossy().into(),
            name: None,
            excludes: vec![],
            use_gitignore: false,
            peers: vec![],
        };
        lab.id = shares::create(&lab.state, input, Limits::default())
            .unwrap()
            .id;
        lab.paths = SharePaths::for_share(&shares::data_dir(&lab.state.store).unwrap(), &lab.id);
        lab
    }

    fn git(&self, args: &[&str]) {
        let out = Command::new("git")
            .args(["-c", "user.name=test", "-c", "user.email=test@example.org"])
            .args(args)
            .current_dir(&self.repo)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", self.base.join("gitconfig"))
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?}：{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
    fn head_to(&self, branch: &str) {
        self.git(&["symbolic-ref", "HEAD", &format!("refs/heads/{branch}")]);
    }

    fn row(&self) -> shares::ShareRecord {
        shares::load_share(&self.state.store, &self.id)
            .unwrap()
            .unwrap()
    }
    fn artifacts(&self, tx: &str) -> Artifacts {
        Artifacts::new(&self.paths, tx)
    }
    fn journal(&self, tx: &str) -> Journal {
        Journal::validated(&self.artifacts(tx), &self.id, tx).unwrap()
    }
    fn detail(&self, tx: &str) -> serde_json::Value {
        transactions::detail(&self.state, &self.id, tx, true).unwrap()
    }

    /// 引用已推進到對方的提交；寫完 `written` 項之後來源切到 `main`，寫回停在等待。
    fn waiting(&self, written: usize) -> String {
        let desired = self.base.join("desired");
        fs::create_dir_all(desired.join("nested")).unwrap();
        for (name, text) in [
            ("a.txt", "new a"),
            ("nested/b.txt", "new b"),
            ("z.txt", "new z"),
        ] {
            fs::write(desired.join(name), text).unwrap();
        }
        let share = self.row();
        let target = Target {
            share: &share.id,
            epoch: share.epoch,
            branch: "feature-a",
            versioned: Some(true),
            source_head: None,
        };
        let (_, identity) = snapshot::open_root_identity(&desired, None, "Test").unwrap();
        let author = snapshot::SnapshotAuthor {
            name: "Test".into(),
            backend_id: share.id.clone(),
        };
        let new = snapshot::take_snapshot(
            target,
            &desired,
            identity,
            &[],
            false,
            &self.paths,
            &author,
            "Test",
            Limits::default(),
        )
        .unwrap()
        .head
        .unwrap();
        recover::snapshot_committed(&self.paths).unwrap();
        let old = share.head.clone().unwrap();
        let blob = |commit: &str, path: &str, text: &str| {
            let mut git =
                shadow::isolated_git_cmd(Some(&self.paths.shadow_git), &self.paths.git_home);
            git.args(["rev-parse", &format!("{commit}:{path}")]);
            let oid = shadow::run_git_checked(git, "git rev-parse").unwrap();
            Blob {
                mode: 0o100644,
                oid: String::from_utf8(oid).unwrap().trim().into(),
                bytes: text.len() as u64,
            }
        };
        let items = [
            ("a.txt", Some("old a"), Some("new a")),
            ("gone.txt", Some("bye"), None),
            ("nested/b.txt", Some("old b"), Some("new b")),
            ("z.txt", None, Some("new z")),
        ]
        .map(|(path, before, after)| Item {
            native_name: None,
            path: path.into(),
            before: before.map(|text| blob(&old, path, text)),
            after: after.map(|text| blob(&new, path, text)),
        })
        .into();
        let id = uuid::Uuid::new_v4().to_string();
        let artifacts = self.artifacts(&id);
        shadow::ensure_dir_0700(&artifacts.root).unwrap();
        let j = Journal {
            branch: Some("feature-a".into()),
            versioned: Some(true),
            source_head: None,
            source: None,
            adopted: None,
            reason: None,
            unblock: None,
            id: id.clone(),
            share: share.id.clone(),
            identity: share.identity(),
            epoch: share.epoch,
            backend: uuid::Uuid::new_v4().to_string(),
            device: uuid::Uuid::new_v4().to_string(),
            session: None,
            old: share.head.clone(),
            new,
            phase: Phase::Prepared,
            received: false,
            check_ms: 0,
            items,
            resolution: None,
            resolved_head: None,
            skipped: vec![],
            theirs: Vec::new(),
            completed: vec![],
            message: None,
            created_at: 1,
            updated_at: 1,
        };
        let root = Root::open(&self.repo, share.identity(), "Test").unwrap();
        writeback::back_up(&root, &artifacts, &j.items).unwrap();
        drop(root);
        j.save(&artifacts).unwrap();
        let mut done = 0;
        let settled = recover::settle_with_hook(
            &self.state,
            &share,
            &self.paths,
            &artifacts,
            &id,
            |point, _| {
                done += usize::from(point == writeback::Point::AfterItem);
                if done >= written {
                    self.head_to("main");
                }
                Ok(())
            },
        );
        let j = settled.unwrap().unwrap();
        assert!(j.waiting(), "{:?}", j.message);
        assert_eq!(self.row().state, "blocked");
        id
    }

    fn resolve(&self, tx: &str, action: Action) -> Result<serde_json::Value, PoolError> {
        let input = resolve::Input {
            action,
            seen: self.detail(tx)["seen"].as_str().map(Into::into),
            theirs: Vec::new(),
        };
        resolve::resolve_with_hook(&self.state, &self.id, tx, input, |point, _| {
            reached(&format!("{point:?}"));
            Ok(())
        })
    }
    fn abandon(&self, tx: &str) -> Result<serde_json::Value, PoolError> {
        let seen = self.detail(tx)["abandonSeen"].as_str().unwrap().into();
        abandon::abandon(&self.state, &self.id, tx, abandon::Input { seen })
    }

    /// 在子程序裡做 `work`（處理方式或 `abandon`），到 `stop` 時中止。
    fn aborted(&self, tx: &str, work: &str, stop: &str) {
        let status = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "pool::portable_tests::worker"])
            .env(WORK, format!("{}|{tx}|{work}", self.id))
            .env(BASE, &self.base)
            .env(STOP, stop)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(!status.success(), "{work} 沒有在 {stop} 中止");
        let marker = self.base.join(STOPPED);
        assert_eq!(fs::read_to_string(&marker).unwrap(), stop, "{work}");
        fs::remove_file(marker).unwrap();
    }

    async fn restart(&self) {
        recover::startup(AppState::for_test(&self.base))
            .await
            .unwrap();
    }

    fn files(&self) -> Files {
        fn walk(base: &Path, dir: &Path, out: &mut Files) {
            for entry in fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path == base.join(".git") {
                    continue;
                }
                if path.is_dir() {
                    walk(base, &path, out);
                } else {
                    let name = path.strip_prefix(base).unwrap().to_string_lossy();
                    out.insert(name.replace('\\', "/"), fs::read(&path).unwrap());
                }
            }
        }
        let mut out = Files::new();
        walk(&self.repo, &self.repo, &mut out);
        out
    }
    fn assert_unlocked(&self) {
        assert!(!self.repo.join(".git/index.lock").exists());
    }
}

#[test]
fn worker() {
    let Ok(work) = std::env::var(WORK) else {
        return;
    };
    let base = PathBuf::from(std::env::var_os(BASE).unwrap());
    let [id, tx, action] = work.split('|').collect::<Vec<_>>()[..] else {
        panic!("{work}");
    };
    let state = AppState::for_test(&base);
    let lab = Lab {
        _dir: None,
        repo: base.join("source"),
        paths: SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), id),
        base,
        state,
        id: id.into(),
    };
    if action == "abandon" {
        lab.abandon(tx).unwrap();
    } else {
        lab.resolve(tx, action_of(action)).unwrap();
    }
    std::process::exit(0);
}

const ACTIONS: [Action; 4] = [
    Action::Retry,
    Action::ApplyB,
    Action::KeepA,
    Action::Restore,
];
fn action_of(name: &str) -> Action {
    ACTIONS
        .into_iter()
        .find(|action| action.name() == name)
        .unwrap()
}

/// 處理途中被強制結束、來源又切走：重啟後一項都不寫；切換回去後由「重试」或重啟接著做完，結果與沒有中斷時相同。
#[tokio::test]
async fn portable_an_interrupted_resolution_finishes_after_switching_back() {
    // 四種處理方式與兩個檢查點／兩種補完入口輪流搭配；ApplyB 同時保留 OldMoved（尚未搬入 replaced）與 AfterItem（已搬入 replaced）。
    for (action, cases) in [
        (Action::Retry, &[("OldMoved", false)][..]),
        (
            Action::ApplyB,
            &[("OldMoved", false), ("AfterItem", true)][..],
        ),
        (Action::KeepA, &[("AfterItem", true)][..]),
        (Action::Restore, &[("OldMoved", false)][..]),
    ] {
        // 還原要有寫過的檔案才有事可做。
        let written = if action == Action::Restore { 4 } else { 1 };
        let expected = {
            let lab = Lab::new();
            let tx = lab.waiting(written);
            lab.head_to("feature-a");
            lab.resolve(&tx, action).unwrap();
            lab.files()
        };
        for &(point, by_restart) in cases {
            let label = format!("{action:?} {point}");
            let lab = Lab::new();
            let tx = lab.waiting(written);
            lab.head_to("feature-a");
            // 「重试」接著做的是原本的寫回，其他三種存下自己的計畫；兩者都從同一個檢查點中止。
            lab.aborted(&tx, action.name(), point);
            lab.head_to("main");
            let source = lab.files();
            for _ in 0..2 {
                lab.restart().await;
                assert_eq!(lab.files(), source, "{label}");
                assert!(lab.journal(&tx).waiting(), "{label}");
                assert_eq!(lab.row().state, "blocked", "{label}");
            }
            let error = lab.resolve(&tx, Action::Retry).unwrap_err();
            assert_eq!(error.code, "waiting_branch", "{label}");
            assert_eq!(lab.files(), source, "{label}");
            lab.head_to("feature-a");
            if by_restart {
                lab.restart().await;
            } else {
                lab.resolve(&tx, Action::Retry).unwrap();
            }
            assert_eq!(lab.files(), expected, "{label}");
            let j = lab.journal(&tx);
            assert!(j.finished() && j.resolution == Some(action), "{label}");
            assert_eq!(lab.row().state, "active", "{label}");
            lab.assert_unlocked();
        }
    }
}

/// 切換回去後有檔案既不是前像也不是後像：一項都不寫，轉成一般衝突，再由使用者選擇。
#[test]
fn portable_a_changed_file_is_never_overwritten() {
    for written in [0, 1, 4] {
        let lab = Lab::new();
        let tx = lab.waiting(written);
        fs::write(lab.repo.join("nested/b.txt"), "mine").unwrap();
        lab.head_to("feature-a");
        let source = lab.files();
        assert_eq!(
            lab.resolve(&tx, Action::Retry).unwrap_err().code,
            "conflict_changed"
        );
        assert_eq!(lab.files(), source);
        let j = lab.journal(&tx);
        assert!(!j.waiting() && j.message.unwrap().contains("nested/b.txt"));
        assert_eq!(lab.row().state, "blocked");
        lab.resolve(&tx, Action::KeepA).unwrap();
        assert_eq!(lab.files()["nested/b.txt"], b"mine");
        assert_eq!(lab.row().state, "active");
        lab.assert_unlocked();
    }
}

/// 衝突檔案對照得出兩邊的內容；單獨改為採用對方的版本時，本機被取代的內容仍留著。
#[test]
fn portable_a_conflict_is_compared_and_replaced_alone() {
    let lab = Lab::new();
    let tx = lab.waiting(0);
    fs::write(lab.repo.join("a.txt"), "mine a\n").unwrap();
    fs::write(lab.repo.join("nested/b.txt"), "mine b\n").unwrap();
    lab.head_to("feature-a");
    lab.resolve(&tx, Action::Retry).unwrap_err();
    let compare = |path: &str| {
        let query = super::compare::Query { path: path.into() };
        serde_json::json!(super::compare::diff(&lab.state, &lab.id, &tx, &query).unwrap())
    };
    let both = compare("nested/b.txt");
    let text = both["diff"].as_str().unwrap();
    assert!(
        text.contains("\n-mine b\n") && text.contains("\n+new b\n"),
        "{both}"
    );
    let added = compare("z.txt");
    assert!(
        added["diff"].as_str().unwrap().contains("\n+new z\n"),
        "{added}"
    );
    let input = resolve::Input {
        action: Action::KeepA,
        seen: lab.detail(&tx)["seen"].as_str().map(Into::into),
        theirs: vec!["nested/b.txt".into()],
    };
    resolve::resolve(&lab.state, &lab.id, &tx, input).unwrap();
    let files = lab.files();
    assert_eq!(files["a.txt"], b"mine a\n");
    assert_eq!(files["nested/b.txt"], b"new b");
    let kept = fs::read_dir(lab.artifacts(&tx).root.join("replaced"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap();
    assert_eq!(
        fs::read(kept.path().join("nested/b.txt")).unwrap(),
        b"mine b\n"
    );
    assert_eq!(lab.row().state, "active");
    lab.assert_unlocked();
}

/// 放棄的每一個寫入點中止：重啟兩次都是已放棄，來源不動；未完成的計畫已封存，暫存檔逐一列得出原本的路徑。
#[tokio::test]
async fn portable_an_aborted_abandonment_is_completed_and_lists_leftovers() {
    for point in [
        "abandoned",
        "plan archived",
        "abandon recorded",
        "abandon unblocked",
        "abandon settled",
    ] {
        let lab = Lab::new();
        let tx = lab.waiting(0);
        lab.head_to("feature-a");
        lab.aborted(&tx, "apply_b", "OldMoved");
        lab.head_to("elsewhere");
        lab.restart().await;
        let source = lab.files();
        let moved: Vec<_> = source
            .keys()
            .filter(|name| name.contains(".tap-pool-"))
            .collect();
        assert!(!moved.is_empty());
        lab.aborted(&tx, "abandon", point);
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(lab.files(), source, "{point}");
            let j = lab.journal(&tx);
            assert!(
                j.phase == Phase::Abandoned && j.unblock.is_none(),
                "{point}"
            );
            assert_eq!(lab.row().state, "active", "{point}");
            assert!(!recover::has_block_marker(&lab.paths), "{point}");
            let root = lab.artifacts(&tx).root;
            assert!(!root.join("resolution.json").exists(), "{point}");
            assert!(root.join("resolution-abandoned.json").is_file(), "{point}");
            assert!(root.join("backup/a.txt").is_file(), "{point}");
        }
        let detail = lab.detail(&tx);
        let rows = detail["leftovers"].as_array().unwrap();
        let mut listed: Vec<_> = rows
            .iter()
            .map(|row| row["file"].as_str().unwrap())
            .collect();
        listed.sort();
        assert_eq!(listed, moved, "{point}");
        assert!(rows
            .iter()
            .any(|row| row["kind"] == "original" && row["occupied"] == false));
        shares::delete(&lab.state, &lab.id).unwrap();
    }
}
