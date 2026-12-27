//! 真的 Git 接收、真的 hook 程序與對帳，全部在暫存目錄的合成倉庫裡。中斷與切換分支在具名檢查點注入，不靠計時。
use super::super::{abandon, resolve, transactions, writeback::Point};
use super::*;
use resolve::Action;
use sha2::{Digest, Sha256};
use std::{
    cell::RefCell,
    os::unix::{
        fs::{MetadataExt, PermissionsExt},
        process::{CommandExt, ExitStatusExt},
    },
    process::Output,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

const POINTS: &str = "TAP_TEST_POOL_POINTS";
thread_local!(static DIR: RefCell<Option<PathBuf>> = const { RefCell::new(None) });
thread_local!(static HALT: RefCell<Option<Arc<AtomicBool>>> = const { RefCell::new(None) });

/// 到達檢查點：`points/<名稱>` 是只執行一次的 shell 腳本；內容是 `kill` 時強制結束目前的程序，
/// `halt` 時當成執行內核停止的寬限已過。
pub(super) fn reached(point: &str) {
    let Some(dir) = DIR
        .with(|dir| dir.borrow().clone())
        .or_else(|| std::env::var_os(POINTS).map(PathBuf::from))
    else {
        return;
    };
    let script = dir.join(point);
    let Ok(text) = fs::read_to_string(&script) else {
        return;
    };
    fs::rename(&script, dir.join(format!("{point}.done"))).unwrap();
    if text == "kill" {
        // SAFETY：只對這個測試專用的子程序自己送 SIGKILL。
        unsafe { libc::raise(libc::SIGKILL) };
        unreachable!();
    }
    if text == "halt" {
        HALT.with(|halt| {
            halt.borrow()
                .as_ref()
                .unwrap()
                .store(true, Ordering::SeqCst)
        });
        return;
    }
    Command::new("/bin/sh")
        .args(["-c", &text])
        .env_clear()
        .env("PATH", "/usr/local/bin:/usr/bin:/bin")
        .env("HOME", &dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap();
}

/// 路徑 → 權限與內容；目錄也列入，`.git` 與工作樹分開看。
type Tree = BTreeMap<String, (u32, String)>;
fn tree(root: &Path) -> Tree {
    fn walk(base: &Path, dir: &Path, out: &mut Tree) {
        for entry in fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            let meta = fs::symlink_metadata(&path).unwrap();
            let name = path.strip_prefix(base).unwrap().display().to_string();
            if meta.is_dir() {
                out.insert(name, (meta.mode(), "目录".into()));
                walk(base, &path, out);
            } else {
                let hash = format!("{:x}", Sha256::digest(fs::read(&path).unwrap()));
                out.insert(name, (meta.mode(), hash));
            }
        }
    }
    let mut out = Tree::new();
    walk(root, root, &mut out);
    out
}
fn files(root: &Path) -> Tree {
    let mut all = tree(root);
    all.retain(|name, _| name != ".git" && !name.starts_with(".git/"));
    all
}

struct Pushed {
    stream: String,
    journal: Option<Journal>,
    refusal: Option<Refusal>,
    output: String,
}

#[derive(Serialize, Deserialize, Clone)]
struct Job {
    id: String,
    work: PathBuf,
    updates: Vec<(String, String, String)>,
    /// 有值時子程序改為處理這筆事務的衝突。
    #[serde(default)]
    resolve: Option<(String, Action)>,
    /// 有值時子程序改為放棄這筆事務。
    #[serde(default)]
    abandon: Option<String>,
}

struct Lab {
    /// 子程序借用父程序的目錄時沒有。
    _dir: Option<tempfile::TempDir>,
    base: PathBuf,
    state: Arc<AppState>,
    /// 倉庫的工作樹；共享的可以是其中的子資料夾或另一個 worktree。
    repo: PathBuf,
    root: PathBuf,
    id: String,
    paths: SharePaths,
}

impl Lab {
    /// `main` 與 `feature-a` 的 `same.txt`、`gone.txt` 內容相同，`own.txt` 不同；目前在 `feature-a`。
    fn new() -> Self {
        Self::with(|_, repo| repo.to_owned())
    }

    fn with(root: impl FnOnce(&Self, &Path) -> PathBuf) -> Self {
        Self::init(&[], root)
    }

    /// 引用以 reftable 保存：切換分支時 `HEAD` 檔不變。這台的 git 還不支援時是 `None`。
    fn reftable() -> Option<Self> {
        let probe = tempfile::tempdir().unwrap();
        let supported = Command::new("git")
            .args(["init", "-q", "--ref-format=reftable"])
            .current_dir(probe.path())
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success();
        supported.then(|| Self::init(&["--ref-format=reftable"], |_, repo| repo.to_owned()))
    }

    fn init(format: &[&str], root: impl FnOnce(&Self, &Path) -> PathBuf) -> Self {
        let mut lab = Self::empty();
        let repo = lab.repo.clone();
        for (name, text) in [
            ("own.txt", "main"),
            ("same.txt", "shared"),
            ("gone.txt", "to delete"),
            ("sub/deep.txt", "deep"),
        ] {
            fs::create_dir_all(repo.join(name).parent().unwrap()).unwrap();
            fs::write(repo.join(name), text).unwrap();
        }
        lab.git(&[&["init", "-q", "-b", "main"], format].concat());
        lab.git(&["add", "."]);
        lab.git(&["commit", "-qm", "main"]);
        lab.git(&["switch", "-q", "-c", "feature-a"]);
        fs::write(repo.join("own.txt"), "feature-a").unwrap();
        lab.git(&["commit", "-qam", "feature-a"]);
        let root = root(&lab, &repo);
        lab.share(root);
        lab
    }

    fn empty() -> Self {
        let dir = tempfile::Builder::new()
            .prefix("tap-pool-receive-")
            .tempdir()
            .unwrap();
        let base = dir.path().canonicalize().unwrap();
        let repo = base.join("source");
        for path in [repo.clone(), base.join("points"), base.join("home")] {
            fs::create_dir(path).unwrap();
        }
        DIR.with(|dir| *dir.borrow_mut() = Some(base.join("points")));
        let state = AppState::for_test(&base);
        HALT.with(|halt| *halt.borrow_mut() = Some(state.pool_flows.halted()));
        Self {
            state,
            paths: SharePaths::for_share(&base, "00000000-0000-4000-8000-000000000000"),
            root: repo.clone(),
            repo,
            id: String::new(),
            base,
            _dir: Some(dir),
        }
    }

    fn share(&mut self, root: PathBuf) {
        self.id = shares::create(
            &self.state,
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
        self.root = root;
        self.paths = SharePaths::for_share(&self.data(), &self.id);
    }

    fn data(&self) -> PathBuf {
        shares::data_dir(&self.state.store).unwrap()
    }
    fn row(&self) -> ShareRecord {
        shares::load_share(&self.state.store, &self.id)
            .unwrap()
            .unwrap()
    }
    fn run(&self, cwd: &Path, args: &[&str]) -> Output {
        Command::new("git")
            .env_clear()
            .env("PATH", "/usr/local/bin:/usr/bin:/bin")
            .env("HOME", self.base.join("home"))
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .args(["-c", "user.name=test", "-c", "user.email=test@example.org"])
            .args(args)
            .current_dir(cwd)
            .output()
            .unwrap()
    }
    fn at_dir(&self, cwd: &Path, args: &[&str]) -> String {
        let out = self.run(cwd, args);
        let error = String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success(), "git {args:?}：{error}");
        String::from_utf8(out.stdout).unwrap().trim().into()
    }
    fn git(&self, args: &[&str]) -> String {
        self.at_dir(&self.repo, args)
    }
    fn git_dir(&self) -> PathBuf {
        self.at_dir(&self.root, &["rev-parse", "--absolute-git-dir"])
            .into()
    }
    fn refs(&self) -> String {
        self.at_dir(&self.paths.shadow_git, &["for-each-ref", "refs/heads"])
    }
    fn tip(&self, branch: &str) -> Option<String> {
        shadow::read_head(&self.paths, branch).unwrap()
    }

    /// 在檢查點執行；`git` 以共享的倉庫為工作目錄。
    fn on(&self, point: &str, script: &str) {
        let text = if ["kill", "halt"].contains(&script) {
            script.into()
        } else {
            format!(
                "cd '{}' || exit 1\ngit() {{ command git -c user.name=test -c user.email=test@example.org \"$@\"; }}\n{script}\n",
                self.repo.display()
            )
        };
        fs::write(self.base.join("points").join(point), text).unwrap();
    }
    fn fired(&self, point: &str) -> bool {
        self.base
            .join("points")
            .join(format!("{point}.done"))
            .exists()
    }

    /// B 的副本：改兩個檔、加一個、刪一個。回傳副本與新提交。
    fn work(&self, branch: &str) -> (PathBuf, String) {
        let work = self.base.join(format!("work-{}", uuid::Uuid::new_v4()));
        let shadow = self.paths.shadow_git.to_str().unwrap();
        self.at_dir(
            &self.base,
            &["clone", "-q", "-b", branch, shadow, work.to_str().unwrap()],
        );
        let new = self.change(&work, "from b");
        (work, new)
    }
    fn change(&self, work: &Path, text: &str) -> String {
        if let Ok(old) = fs::read_to_string(work.join("same.txt")) {
            fs::write(work.join("same.txt"), format!("{old} {text}")).unwrap();
        }
        fs::create_dir_all(work.join("new/dir")).unwrap();
        fs::write(work.join("new/dir/file.txt"), text).unwrap();
        let _ = fs::remove_file(work.join("gone.txt"));
        self.at_dir(work, &["add", "-A"]);
        self.at_dir(work, &["commit", "-qm", text]);
        self.at_dir(work, &["rev-parse", "HEAD"])
    }

    fn install_hook(&self) {
        let quoted = |path: &Path| format!("'{}'", path.display());
        fs::write(
            self.paths.shadow_git.join("hooks/pre-receive"),
            format!(
                "#!/bin/sh\nexport {POINTS}={} TAP_TEST_POOL_HOOK={} TAP_TEST_POOL_SHARE={}\nexec {} --exact pool::receive::tests::hook_worker --nocapture\n",
                quoted(&self.base.join("points")),
                quoted(&self.data()),
                self.id,
                quoted(&std::env::current_exe().unwrap()),
            ),
        )
        .unwrap();
        fs::set_permissions(
            self.paths.shadow_git.join("hooks/pre-receive"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
    }

    fn prepare(&self) -> Result<Receive, PoolError> {
        self.install_hook();
        let peer = || uuid::Uuid::new_v4().to_string();
        Receive::prepare(&self.state, &self.id, &peer(), peer(), peer(), None, || {
            Ok(())
        })
    }

    /// 走完整的一次推送。`receive-pack` 自成程序組，檢查點可以一次結束整組。
    fn push(&self, job: &Job) -> Result<Pushed, PoolError> {
        let mut receive = self.prepare()?;
        reached("opened");
        let output = self.send(&mut receive, job);
        reached("received");
        let journal = receive.settle_with_hook(&self.state, |point: Point, _| {
            reached(&format!("{point:?}"));
            Ok(())
        })?;
        Ok(Pushed {
            stream: receive.id.clone(),
            journal,
            refusal: receive.refusal.clone(),
            output,
        })
    }

    fn send(&self, receive: &mut Receive, job: &Job) -> String {
        let mut child = receive
            .command()
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut out = child.stdout.take().unwrap();
        loop {
            let mut size = [0; 4];
            out.read_exact(&mut size).unwrap();
            let size = usize::from_str_radix(std::str::from_utf8(&size).unwrap(), 16).unwrap();
            if size == 0 {
                break;
            }
            out.read_exact(&mut vec![0; size - 4]).unwrap();
        }
        let mut request = Vec::new();
        let mut revs = String::new();
        for (i, (old, new, name)) in job.updates.iter().enumerate() {
            let caps = if i == 0 { "\0report-status" } else { "" };
            let line = format!("{old} {new} {name}{caps}");
            write!(request, "{:04x}{line}", line.len() + 4).unwrap();
            if new != ZERO {
                revs.push_str(&format!("{new}\n"));
            }
        }
        request.extend(b"0000");
        let mut input = child.stdin.take().unwrap();
        let _ = input.write_all(&request);
        reached("transfer");
        if !revs.is_empty() {
            let mut pack = Command::new("git")
                .args(["pack-objects", "--stdout", "--revs", "-q"])
                .current_dir(&job.work)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            pack.stdin
                .take()
                .unwrap()
                .write_all(revs.as_bytes())
                .unwrap();
            let _ = input.write_all(&pack.wait_with_output().unwrap().stdout);
        }
        drop(input);
        let mut report = String::new();
        out.read_to_string(&mut report).unwrap();
        let rest = child.wait_with_output().unwrap();
        report + &String::from_utf8_lossy(&rest.stderr)
    }

    fn job(&self, branch: &str) -> Job {
        let (work, new) = self.work(branch);
        self.job_of(work, new, branch)
    }
    fn job_of(&self, work: PathBuf, new: String, branch: &str) -> Job {
        Job {
            id: self.id.clone(),
            work,
            updates: vec![(
                self.tip(branch).unwrap_or(ZERO.into()),
                new,
                format!("refs/heads/{branch}"),
            )],
            resolve: None,
            abandon: None,
        }
    }

    /// 後端換成獨立的子程序，才能在檢查點強制結束它。
    fn push_in_child(&self, job: &Job) -> std::process::ExitStatus {
        fs::write(self.base.join("job"), serde_json::to_vec(job).unwrap()).unwrap();
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "pool::receive::tests::backend_worker"])
            .env("TAP_TEST_POOL_LAB", &self.base)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
    }

    /// 每次都用全新的狀態，與真的重啟相同。
    async fn restart(&self) {
        let state = AppState::for_test(&self.base);
        super::super::recover::startup(state).await.unwrap();
    }

    /// 重啟過程中在檢查點強制結束。
    fn restart_in_child(&self) -> std::process::ExitStatus {
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "pool::receive::tests::restart_worker"])
            .env("TAP_TEST_POOL_LAB", &self.base)
            .env(POINTS, self.base.join("points"))
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
    }

    fn sync(&self) {
        shares::snapshot_share_inner(&self.state, &self.id, Limits::default()).unwrap();
    }
    fn status(&self, stream: &str) -> serde_json::Value {
        let query = transactions::Status {
            stream: Some(stream.into()),
            commit: None,
        };
        transactions::status(&self.state, &self.id, query).unwrap()
    }
    fn resolve(&self, tx: &str, action: Action) -> Result<serde_json::Value, PoolError> {
        let detail = transactions::detail(&self.state, &self.id, tx, true).unwrap();
        let input = resolve::Input {
            action,
            seen: detail["seen"].as_str().map(Into::into),
            theirs: Vec::new(),
        };
        resolve::resolve_with_hook(&self.state, &self.id, tx, input, |point, _| {
            reached(&format!("{point:?}"));
            Ok(())
        })
    }
    fn only_journal(&self) -> Journal {
        let mut all = self.journals();
        assert_eq!(all.len(), 1);
        all.pop().unwrap()
    }

    fn journals(&self) -> Vec<Journal> {
        fs::read_dir(&self.paths.recovery_dir)
            .unwrap()
            .filter_map(|entry| {
                let id = entry.unwrap().file_name().into_string().unwrap();
                Journal::validated(&Artifacts::new(&self.paths, &id), &self.id, &id).ok()
            })
            .collect()
    }

    /// 自己的鎖、鎖的暫存檔與鎖的紀錄都沒有留下。
    fn assert_unlocked(&self, label: &str) {
        let git_dir = self.git_dir();
        assert!(!git_dir.join("index.lock").exists(), "{label}：鎖還在");
        for entry in fs::read_dir(&git_dir).unwrap() {
            let name = entry.unwrap().file_name().into_string().unwrap();
            assert!(!name.starts_with(".tap-pool-"), "{label}：留下 {name}");
        }
        for entry in fs::read_dir(&self.paths.recovery_dir).unwrap() {
            let path = entry.unwrap().path();
            assert!(!branch::recorded(&path), "{label}：留下鎖的紀錄");
        }
    }
}

impl Drop for Lab {
    fn drop(&mut self) {
        DIR.with(|dir| *dir.borrow_mut() = None);
        HALT.with(|halt| *halt.borrow_mut() = None);
    }
}

#[test]
fn hook_worker() {
    let Some(data) = std::env::var_os("TAP_TEST_POOL_HOOK") else {
        return;
    };
    let share = std::env::var("TAP_TEST_POOL_SHARE").unwrap();
    let result = hook(Path::new(&data), &share, std::io::stdin().lock());
    if let Err(error) = &result {
        eprintln!("tap-pool: {}", error.message);
    }
    std::process::exit(i32::from(result.is_err()));
}

#[test]
fn backend_worker() {
    let Some(base) = std::env::var_os("TAP_TEST_POOL_LAB") else {
        return;
    };
    let base = PathBuf::from(base);
    let job: Job = serde_json::from_slice(&fs::read(base.join("job")).unwrap()).unwrap();
    DIR.with(|dir| *dir.borrow_mut() = Some(base.join("points")));
    let state = AppState::for_test(&base);
    let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &job.id);
    let lab = Lab {
        _dir: None,
        repo: base.join("source"),
        root: base.join("source"),
        id: job.id.clone(),
        base,
        paths,
        state,
    };
    if let Some((tx, action)) = &job.resolve {
        lab.resolve(tx, *action).unwrap();
    } else if let Some(tx) = &job.abandon {
        lab.abandon(tx).unwrap();
    } else {
        lab.push(&job).unwrap();
    }
    std::process::exit(0);
}

#[tokio::test]
async fn restart_worker() {
    let Some(base) = std::env::var_os("TAP_TEST_POOL_LAB") else {
        return;
    };
    let state = AppState::for_test(Path::new(&base));
    super::super::recover::startup(state).await.unwrap();
    std::process::exit(0);
}

const SWITCH: &str = "git switch -q main";
/// 不看索引鎖的切換：檔案不動，只有 `HEAD` 改指另一個分支。
const POINT_ELSEWHERE: &str = "git symbolic-ref HEAD refs/heads/main";

/// 全部寫回之後，`work` 加上的內容。
fn assert_written(lab: &Lab, text: &str) {
    let read = |name: &str| fs::read_to_string(lab.root.join(name)).unwrap();
    assert_eq!(read("same.txt"), format!("shared {text}"));
    assert_eq!(read("new/dir/file.txt"), text);
    assert!(!lab.root.join("gone.txt").exists());
    let files = files(&lab.root);
    assert!(!files.keys().any(|name| name.contains(".tap-pool-")));
}

fn assert_synced(lab: &Lab, new: &str, branch: &str) {
    let row = lab.row();
    assert_eq!(row.state, "active");
    assert_eq!(row.source.branch.as_deref(), Some(branch));
    assert_eq!(row.head.as_deref(), Some(new));
    assert_eq!(row.applied_commit.as_deref(), Some(new));
    assert_eq!(lab.tip(branch).as_deref(), Some(new));
}

#[test]
fn a_push_to_the_current_branch_is_written_back_and_leaves_git_untouched() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let git = tree(&lab.git_dir());
    let result = lab.push(&job).unwrap();
    let j = result.journal.unwrap();
    assert_eq!(j.phase, Phase::Synced, "{}", result.output);
    assert_eq!(j.branch.as_deref(), Some("feature-a"));
    assert_eq!(j.versioned, Some(true));
    assert_eq!(j.source_head, Some(lab.git(&["rev-parse", "HEAD"])));
    assert_written(&lab, "from b");
    assert_synced(&lab, &job.updates[0].1, "feature-a");
    assert_eq!(tree(&lab.git_dir()), git);
    lab.assert_unlocked("写回后");
    lab.git(&["add", "-A"]);
    lab.git(&["commit", "-qm", "accept"]);
    let status = lab.status(&result.stream);
    assert_eq!(status["state"], "synced");
    assert_eq!(status["branch"], "feature-a");
    assert_eq!(status["tip"], job.updates[0].1);
    let row = lab.state.store.0.lock().unwrap().query_row(
        "SELECT branch FROM pool_transactions WHERE id=?1",
        [&j.id],
        |row| row.get::<_, String>(0),
    );
    assert_eq!(row.unwrap(), "feature-a");
}

#[test]
fn other_targets_rewrites_and_foreign_histories_are_refused_without_changes() {
    let lab = Lab::new();
    lab.git(&["switch", "-q", "main"]);
    lab.sync();
    lab.git(&["switch", "-q", "feature-a"]);
    lab.sync();
    let (work, new) = lab.work("feature-a");
    let old = lab.tip("feature-a").unwrap();
    let main = lab.tip("main").unwrap();
    let rewrite = lab.at_dir(&work, &["commit-tree", "-m", "rewrite", "HEAD^{tree}"]);
    let (other, foreign) = lab.work("main");
    lab.at_dir(&work, &["fetch", "-q", other.to_str().unwrap(), "HEAD"]);
    lab.at_dir(
        &work,
        &[
            "merge",
            "-q",
            "--allow-unrelated-histories",
            "-X",
            "ours",
            "-m",
            "merge",
            &foreign,
        ],
    );
    let merged = lab.at_dir(&work, &["rev-parse", "HEAD"]);
    let up =
        |old: &str, new: &str, name: &str| (old.into(), new.into(), format!("refs/heads/{name}"));
    let source = tree(&lab.repo);
    let refs = lab.refs();
    for (label, updates, code, text) in [
        (
            "別的分支",
            vec![up(&main, &foreign, "main")],
            "branch_mismatch",
            "切换回 main",
        ),
        (
            "新的分支",
            vec![up(ZERO, &new, "feature-b")],
            "branch_mismatch",
            "只能写入当前分支 feature-a，请先切换到 feature-a 再推送",
        ),
        (
            "強推",
            vec![up(&old, &rewrite, "feature-a")],
            "receive_rejected",
            "快进",
        ),
        (
            "刪除",
            vec![up(&old, ZERO, "feature-a")],
            "receive_rejected",
            "删除分支",
        ),
        (
            "多個引用",
            vec![up(&old, &new, "feature-a"), up(&main, &foreign, "main")],
            "receive_rejected",
            "一次只能更新一个引用",
        ),
        (
            "別的起點",
            vec![up(&old, &merged, "feature-a")],
            "receive_rejected",
            "其他仓库的历史",
        ),
    ] {
        let job = Job {
            id: lab.id.clone(),
            work: work.clone(),
            updates,
            resolve: None,
            abandon: None,
        };
        lab.at_dir(&work, &["fetch", "-q", other.to_str().unwrap(), "HEAD"]);
        let result = lab.push(&job).unwrap();
        assert!(result.journal.is_none(), "{label}");
        let refusal = result
            .refusal
            .unwrap_or_else(|| panic!("{label}：{}", result.output));
        assert_eq!(refusal.code, code, "{label}");
        assert!(
            refusal.message.contains(text),
            "{label}：{}",
            refusal.message
        );
        assert_eq!(tree(&lab.repo), source, "{label}");
        assert_eq!(lab.refs(), refs, "{label}");
        assert_eq!(lab.row().state, "active", "{label}");
        lab.assert_unlocked(label);
    }
    assert!(lab.journals().is_empty());
}

#[test]
fn switching_before_the_lock_refuses_the_push_and_keeps_the_other_branch() {
    for point in ["opened", "transfer", "hook"] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let refs = lab.refs();
        lab.on(point, SWITCH);
        let result = lab.push(&job).unwrap();
        assert!(lab.fired(point) && result.journal.is_none(), "{point}");
        let refusal = result.refusal.unwrap();
        assert_eq!(refusal.code, "branch_mismatch", "{point}");
        for text in ["当前在分支 main", "不能写入 feature-a", "提交已保留在本地"] {
            assert!(
                refusal.message.contains(text),
                "{point}：{}",
                refusal.message
            );
        }
        assert_eq!(lab.git(&["status", "--porcelain"]), "", "{point}");
        assert_eq!(lab.git(&["branch", "--show-current"]), "main");
        assert_eq!(lab.refs(), refs, "{point}");
        assert_eq!(lab.row().state, "active");
        lab.assert_unlocked(point);
        // 斷線後以傳輸標識查詢，仍說得出原因與分支。
        let status = lab.status(&result.stream);
        assert_eq!(status["state"], "not_received");
        assert_eq!(status["message"], refusal.message);
        assert_eq!(status["branch"], "feature-a");
        assert!(status.get("items").is_none());
    }
}

#[test]
fn git_cannot_switch_or_commit_while_the_push_holds_the_lock() {
    for point in [
        "locked", "backup", "prepared", "received", "claimed", "OldMoved", "applied",
    ] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        lab.on(
            point,
            "git switch -q main; echo $? > ../switch\ngit commit -q --allow-empty -m x; echo $? > ../commit\ngit rev-parse HEAD > ../head",
        );
        let head = lab.git(&["rev-parse", "HEAD"]);
        let result = lab.push(&job).unwrap();
        for name in ["switch", "commit"] {
            let code = fs::read_to_string(lab.base.join(name)).unwrap();
            assert_ne!(code.trim(), "0", "{point}：{name} 應該被鎖擋住");
        }
        assert_eq!(
            fs::read_to_string(lab.base.join("head")).unwrap().trim(),
            head
        );
        assert_eq!(result.journal.unwrap().phase, Phase::Synced, "{point}");
        assert_written(&lab, "from b");
        lab.assert_unlocked(point);
    }
}

#[test]
fn head_moved_under_the_lock_before_acceptance_refuses_the_push() {
    for point in ["locked", "backup"] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let (source, refs) = (files(&lab.repo), lab.refs());
        lab.on(point, POINT_ELSEWHERE);
        let result = lab.push(&job).unwrap();
        assert!(lab.fired(point) && result.journal.is_none(), "{point}");
        assert_eq!(result.refusal.unwrap().code, "branch_mismatch", "{point}");
        assert_eq!(files(&lab.repo), source, "{point}");
        assert_eq!(lab.refs(), refs, "{point}");
        lab.assert_unlocked(point);
    }
}

#[test]
fn head_moved_after_acceptance_pauses_without_another_write() {
    pauses_after_acceptance(|| Some(Lab::new()));
}

/// reftable 的 `HEAD` 檔不隨切換改變，逐檔的核對要看表清單才發現得了。
#[test]
fn head_moved_in_a_reftable_repository_is_noticed_before_the_next_write() {
    pauses_after_acceptance(Lab::reftable);
}

fn pauses_after_acceptance(lab: impl Fn() -> Option<Lab>) {
    for point in [
        "prepared",
        "received",
        "claimed",
        "BeforeStage",
        "BeforeReplace",
        "OldMoved",
        "AfterItem",
        "BeforeFlush",
        "applied",
    ] {
        let Some(lab) = lab() else { return };
        let job = lab.job("feature-a");
        lab.on(point, &format!("{POINT_ELSEWHERE}\ncp -a . ../frozen"));
        let result = lab.push(&job).unwrap();
        let j = result.journal.unwrap();
        assert_eq!(j.phase, Phase::RecoveryRequired, "{point}");
        assert!(j.waiting() && j.received, "{point}：{:?}", j.message);
        assert_eq!(files(&lab.repo), files(&lab.base.join("frozen")), "{point}");
        assert_eq!(lab.row().state, "blocked", "{point}");
        assert_eq!(lab.tip("feature-a").as_ref(), Some(&job.updates[0].1));
        let artifacts = Artifacts::new(&lab.paths, &j.id);
        assert_eq!(fs::read(artifacts.backup("same.txt")).unwrap(), b"shared");
        assert_eq!(
            fs::read(artifacts.incoming("new/dir/file.txt")).unwrap(),
            b"from b"
        );
        lab.assert_unlocked(point);
        let status = lab.status(&result.stream);
        assert_eq!(status["state"], "conflict", "{point}");
        assert_eq!(status["reason"], "waiting_branch");
        let message = status["message"].as_str().unwrap();
        assert!(message.starts_with("推送已接收，写回已暂停"), "{message}");
    }
}

#[test]
fn replaced_lock_stops_the_writeback_and_is_not_deleted() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on(
        "OldMoved",
        "rm .git/index.lock; printf other > .git/index.lock; cp -a . ../frozen",
    );
    let j = lab.push(&job).unwrap().journal.unwrap();
    assert_eq!(j.phase, Phase::RecoveryRequired);
    assert!(!j.waiting());
    assert_eq!(files(&lab.repo), files(&lab.base.join("frozen")));
    let lock = lab.repo.join(".git/index.lock");
    assert_eq!(fs::read(&lock).unwrap(), b"other");
}

/// 衝突處理做到一半被強制結束，重啟時來源已在別的分支：計畫留著、一項都不寫，切換回去再重啟才做完。
#[tokio::test]
async fn interrupted_resolution_waits_for_its_branch_and_then_finishes() {
    for (action, point) in [
        (Action::Retry, "BeforeStage"),
        (Action::ApplyB, "OldMoved"),
        (Action::KeepA, "BeforeReplace"),
        (Action::Restore, "OldMoved"),
    ] {
        let label = format!("{action:?} {point}");
        let lab = Lab::new();
        let mut job = lab.job("feature-a");
        // 停在第二個檢查點之後：已刪除一項，其餘還沒寫。
        let stop = if action == Action::Restore {
            "applied"
        } else {
            "BeforeStage"
        };
        lab.on(stop, POINT_ELSEWHERE);
        let j = lab.push(&job).unwrap().journal.unwrap();
        assert!(j.waiting(), "{label}");
        lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);

        job.resolve = Some((j.id.clone(), action));
        let _ = fs::remove_file(lab.base.join(format!("points/{point}.done")));
        lab.on(point, "kill");
        assert_eq!(
            lab.push_in_child(&job).signal(),
            Some(libc::SIGKILL),
            "{label}"
        );
        fs::remove_file(lab.repo.join(".git/index.lock")).unwrap();
        lab.git(&["symbolic-ref", "HEAD", "refs/heads/main"]);
        let source = tree(&lab.repo);
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(tree(&lab.repo), source, "{label}");
            let j = lab.only_journal();
            assert_eq!(j.phase, Phase::RecoveryRequired, "{label}");
            assert!(j.waiting(), "{label}：{:?}", j.message);
            assert_eq!(lab.row().state, "blocked");
        }

        lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
        let git = tree(&lab.git_dir());
        for _ in 0..2 {
            lab.restart().await;
            let j = lab.only_journal();
            assert_eq!(j.resolution, Some(action), "{label}：{:?}", j.message);
            assert!(j.finished() && j.reason.is_none(), "{label}");
            let row = lab.row();
            assert_eq!(row.state, "active", "{label}");
            assert_eq!(row.head, j.resolved_head, "{label}");
            assert_eq!(row.source.versioned, Some(true), "{label}");
            assert_eq!(lab.tip("feature-a"), j.resolved_head, "{label}");
            assert_eq!(tree(&lab.git_dir()), git, "{label}");
            lab.assert_unlocked(&label);
        }
        if action == Action::Restore {
            assert_eq!(lab.git(&["status", "--porcelain"]), "", "{label}");
        } else {
            assert_written(&lab, "from b");
        }
    }
}

#[test]
fn a_lock_taken_over_before_writeback_stops_without_writing() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let source = files(&lab.repo);
    lab.on(
        "received",
        "rm .git/index.lock; printf other > .git/index.lock",
    );
    let result = lab.push(&job).unwrap();
    let j = result.journal.unwrap();
    assert_eq!(j.phase, Phase::RecoveryRequired);
    assert!(j.received && !j.message.unwrap().contains("重试"));
    assert_eq!(files(&lab.repo), source);
    assert_eq!(
        fs::read(lab.repo.join(".git/index.lock")).unwrap(),
        b"other"
    );
    assert_eq!(lab.status(&result.stream)["state"], "conflict");
}

#[test]
fn a_lock_held_by_someone_else_is_busy_and_nothing_is_received() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let lock = lab.repo.join(".git/index.lock");
    fs::write(&lock, "other").unwrap();
    assert_eq!(lab.prepare().err().unwrap().code, "busy");
    fs::remove_file(&lock).unwrap();

    let (source, refs) = (files(&lab.repo), lab.refs());
    lab.on("hook", "printf other > .git/index.lock");
    let result = lab.push(&job).unwrap();
    assert!(result.journal.is_none());
    assert_eq!(result.refusal.unwrap().code, "busy");
    assert_eq!(fs::read(&lock).unwrap(), b"other");
    assert_eq!(files(&lab.repo), source);
    assert_eq!(lab.refs(), refs);
    assert_eq!(lab.row().state, "active");
    fs::remove_file(&lock).unwrap();
    lab.assert_unlocked("別人的鎖放開後");
    assert_eq!(
        lab.push(&job).unwrap().journal.unwrap().phase,
        Phase::Synced
    );
}

#[test]
fn a_reference_that_cannot_be_updated_aborts_and_releases_the_lock() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let (source, refs) = (tree(&lab.repo), lab.refs());
    let lock = lab.paths.shadow_git.join("refs/heads/feature-a.lock");
    lab.on("prepared", &format!(": > '{}'", lock.display()));
    let j = lab.push(&job).unwrap().journal.unwrap();
    assert_eq!(j.phase, Phase::Aborted);
    assert_eq!(tree(&lab.repo), source);
    assert_eq!(lab.refs(), refs);
    lab.assert_unlocked("未收下");
    assert_eq!(
        lab.push(&job).unwrap().journal.unwrap().phase,
        Phase::Synced
    );
}

const HOOK_POINTS: [&str; 9] = [
    "hook",
    "record",
    "temporary",
    "partial",
    "renamed",
    "created",
    "locked",
    "backup",
    "prepared",
];

#[test]
fn killed_receive_leaves_the_source_as_before_and_no_lock() {
    for point in HOOK_POINTS {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let (source, refs) = (tree(&lab.repo), lab.refs());
        lab.on(point, "kill -KILL 0");
        let result = lab.push(&job).unwrap();
        assert!(lab.fired(point), "{point}");
        assert!(
            result.journal.is_none_or(|j| j.phase == Phase::Aborted),
            "{point}"
        );
        assert_eq!(tree(&lab.repo), source, "{point}");
        assert_eq!(lab.refs(), refs, "{point}");
        assert_eq!(lab.row().state, "active", "{point}");
        lab.assert_unlocked(point);
        let again = lab.push(&job).unwrap().journal.unwrap();
        assert_eq!(again.phase, Phase::Synced, "{point}");
    }
}

#[tokio::test]
async fn receive_and_backend_both_killed_recover_to_before_after_two_restarts() {
    for point in HOOK_POINTS {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let (source, refs) = (tree(&lab.repo), lab.refs());
        lab.on(point, "kill -KILL 0");
        lab.on("received", "kill");
        assert_eq!(
            lab.push_in_child(&job).signal(),
            Some(libc::SIGKILL),
            "{point}"
        );
        assert!(lab.fired(point), "{point}");
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(tree(&lab.repo), source, "{point}");
            assert_eq!(lab.refs(), refs, "{point}");
            assert_eq!(lab.row().state, "active", "{point}");
            lab.assert_unlocked(point);
        }
    }
}

#[tokio::test]
async fn killed_backend_finishes_the_same_push_after_two_restarts() {
    for point in [
        "received",
        "claimed",
        "BeforeStage",
        "BeforeReplace",
        "OldMoved",
        "AfterItem",
        "BeforeFlush",
        "applied",
        "synced",
        "release",
    ] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let git = tree(&lab.git_dir());
        lab.on(point, "kill");
        assert_eq!(
            lab.push_in_child(&job).signal(),
            Some(libc::SIGKILL),
            "{point}"
        );
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(lab.only_journal().phase, Phase::Synced, "{point}");
            assert_written(&lab, "from b");
            assert_synced(&lab, &job.updates[0].1, "feature-a");
            assert_eq!(tree(&lab.git_dir()), git, "{point}");
            lab.assert_unlocked(point);
        }
    }
}

#[tokio::test]
async fn recovery_killed_while_locking_or_finishing_still_completes() {
    for point in [
        "record", "partial", "created", "claimed", "applied", "synced", "release",
    ] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        lab.on("AfterItem", "kill");
        assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
        let _ = fs::remove_file(lab.base.join(format!("points/{point}.done")));
        lab.on(point, "kill");
        assert_eq!(
            lab.restart_in_child().signal(),
            Some(libc::SIGKILL),
            "{point}"
        );
        for _ in 0..2 {
            lab.restart().await;
            assert_written(&lab, "from b");
            assert_synced(&lab, &job.updates[0].1, "feature-a");
            lab.assert_unlocked(point);
        }
    }
}

#[tokio::test]
async fn restart_in_another_branch_writes_nothing_and_can_finish_after_switching_back() {
    for point in ["BeforeStage", "BeforeReplace", "OldMoved", "AfterItem"] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        lab.on(point, "kill");
        assert_eq!(
            lab.push_in_child(&job).signal(),
            Some(libc::SIGKILL),
            "{point}"
        );
        // 使用者自己刪掉殘留的鎖並強制切換；兩個分支的 same.txt 內容相同，只比對內容擋不住寫錯分支。
        fs::remove_file(lab.repo.join(".git/index.lock")).unwrap();
        lab.git(&["switch", "-q", "-f", "main"]);
        let source = tree(&lab.repo);
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(tree(&lab.repo), source, "{point}");
            let j = lab.only_journal();
            assert_eq!(j.phase, Phase::RecoveryRequired, "{point}");
            assert!(j.waiting(), "{point}：{:?}", j.message);
            assert!(j.message.unwrap().contains("切换回 feature-a"));
            assert_eq!(lab.row().state, "blocked");
            let artifacts = Artifacts::new(&lab.paths, &j.id);
            assert_eq!(fs::read(artifacts.backup("same.txt")).unwrap(), b"shared");
            assert_eq!(
                fs::read(artifacts.backup("gone.txt")).unwrap(),
                b"to delete"
            );
        }
        let tx = lab.only_journal().id;
        let detail = transactions::detail(&lab.state, &lab.id, &tx, true).unwrap();
        assert!(detail["reason"]
            .as_str()
            .unwrap()
            .contains("切换回 feature-a"));
        assert!(detail["seen"].is_null());
        for action in [
            Action::Retry,
            Action::ApplyB,
            Action::KeepA,
            Action::Restore,
        ] {
            let input = resolve::Input {
                action,
                seen: Some("x".into()),
                theirs: Vec::new(),
            };
            let error = resolve::resolve(&lab.state, &lab.id, &tx, input).unwrap_err();
            assert_eq!(error.code, "waiting_branch", "{point} {action:?}");
            assert_eq!(tree(&lab.repo), source, "{point} {action:?}");
        }

        // 強制切換已把寫過的檔換回舊內容，重試會被擋下；保留 A 的內容則可以收尾。
        lab.git(&["switch", "-q", "-f", "feature-a"]);
        let main = lab.tip("main");
        let git = tree(&lab.git_dir());
        let keep = || lab.resolve(&tx, Action::KeepA);
        if let Err(error) = keep() {
            // 移開的舊版本與重新出現的檔案並存：先收進恢復區，請使用者重新查看後再選一次。
            assert_eq!(error.code, "file_changed", "{point}");
            keep().unwrap();
        }
        let j = lab.only_journal();
        assert_eq!(j.phase, Phase::Resolved, "{point}");
        assert!(j.reason.is_none());
        let row = lab.row();
        assert_eq!(row.state, "active", "{point}");
        assert_eq!(row.source.branch.as_deref(), Some("feature-a"));
        assert_eq!(row.head, j.resolved_head);
        assert_eq!(lab.tip("feature-a"), j.resolved_head);
        assert_eq!(lab.tip("main"), main);
        assert!(!files(&lab.repo)
            .keys()
            .any(|name| name.contains(".tap-pool-")));
        assert_eq!(fs::read(lab.repo.join("own.txt")).unwrap(), b"feature-a");
        assert_eq!(tree(&lab.git_dir()), git, "{point}");
        lab.assert_unlocked(point);
        lab.sync();
    }
}

#[tokio::test]
async fn residue_without_a_journal_does_not_block_another_branch() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("backup", "kill -KILL 0");
    lab.on("received", "kill");
    assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
    fs::remove_file(lab.repo.join(".git/index.lock")).unwrap();
    lab.git(&["switch", "-q", "main"]);
    let source = tree(&lab.repo);
    for _ in 0..2 {
        lab.restart().await;
        assert_eq!(lab.row().state, "active");
        assert_eq!(tree(&lab.repo), source);
    }
    lab.sync();
    assert_eq!(lab.row().source.branch.as_deref(), Some("main"));
}

#[tokio::test]
async fn finished_transactions_of_another_branch_do_not_touch_the_current_summary() {
    let lab = Lab::new();
    lab.git(&["switch", "-q", "main"]);
    lab.sync();
    let job = lab.job("main");
    let j = lab.push(&job).unwrap().journal.unwrap();
    assert_eq!(j.phase, Phase::Synced);
    lab.git(&["add", "-A"]);
    lab.git(&["commit", "-qm", "accept"]);
    lab.git(&["switch", "-q", "feature-a"]);
    lab.sync();
    let head = lab.tip("feature-a");
    let applied = lab.row().applied_commit;
    for _ in 0..2 {
        lab.restart().await;
        let row = lab.row();
        assert_eq!(row.state, "active");
        assert_eq!(row.source.branch.as_deref(), Some("feature-a"));
        assert_eq!(row.head, head);
        assert_eq!(row.applied_commit, applied);
        assert_eq!(lab.tip("main").as_ref(), Some(&job.updates[0].1));
    }
}

#[tokio::test]
async fn startup_waits_for_a_foreign_lock_then_finishes() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("claimed", "kill");
    assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
    let lock = lab.repo.join(".git/index.lock");
    fs::remove_file(&lock).unwrap();
    fs::write(&lock, "other").unwrap();
    let source = tree(&lab.repo);
    lab.restart().await;
    assert_eq!(tree(&lab.repo), source);
    assert_eq!(lab.row().state, "blocked");
    assert_eq!(lab.only_journal().phase, Phase::Accepted);
    fs::remove_file(&lock).unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    while lab.row().state != "active" {
        assert!(Instant::now() < deadline, "等待重試沒有完成");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_written(&lab, "from b");
    assert_synced(&lab, &job.updates[0].1, "feature-a");
    lab.assert_unlocked("重試後");
}

#[test]
fn linked_worktree_and_subfolder_lock_their_own_index() {
    let lab = Lab::with(|lab, _| {
        let tree = lab.base.join("linked");
        lab.git(&[
            "worktree",
            "add",
            "-q",
            tree.to_str().unwrap(),
            "-b",
            "topic/x",
        ]);
        tree
    });
    let job = lab.job("topic/x");
    let main = files(&lab.repo);
    lab.on(
        "locked",
        "cd ../linked; git add -A; echo $? > ../linked-add; cd ../source; git add -A; echo $? > ../source-add",
    );
    assert_eq!(
        lab.push(&job).unwrap().journal.unwrap().phase,
        Phase::Synced
    );
    let code = |name: &str| fs::read_to_string(lab.base.join(name)).unwrap();
    assert_ne!(code("linked-add").trim(), "0");
    assert_eq!(code("source-add").trim(), "0");
    assert_written(&lab, "from b");
    assert_eq!(files(&lab.repo), main);
    lab.assert_unlocked("worktree");

    let lab = Lab::with(|_, repo| repo.join("sub"));
    let (work, _) = lab.work("feature-a");
    fs::write(work.join("deep.txt"), "from b").unwrap();
    let new = lab.change(&work, "more");
    let mut before = files(&lab.repo);
    let j = lab
        .push(&lab.job_of(work, new, "feature-a"))
        .unwrap()
        .journal
        .unwrap();
    assert_eq!(j.phase, Phase::Synced);
    assert_eq!(fs::read(lab.root.join("deep.txt")).unwrap(), b"from b");
    let mut after = files(&lab.repo);
    before.retain(|name, _| !name.starts_with("sub/"));
    after.retain(|name, _| !name.starts_with("sub/"));
    assert_eq!(after, before);
    lab.assert_unlocked("子資料夾");
}

#[test]
fn unborn_plain_and_legacy_sources_keep_working() {
    for kind in ["unborn", "plain", "legacy"] {
        let mut lab = Lab::empty();
        for name in ["same.txt", "gone.txt"] {
            fs::write(lab.repo.join(name), "shared").unwrap();
        }
        if kind == "unborn" {
            lab.git(&["init", "-q", "-b", "feature-a"]);
        }
        lab.share(lab.repo.clone());
        if kind == "legacy" {
            lab.state.store.0.lock().unwrap().execute_batch(
                "UPDATE pool_shares SET format=0,branch=NULL,versioned=NULL; DELETE FROM pool_share_branches;",
            ).unwrap();
        }
        let branch = if kind == "unborn" {
            "feature-a"
        } else {
            "main"
        };
        let job = lab.job(branch);
        let record = lab.paths.recovery_dir.display().to_string();
        lab.on(
            "locked",
            &format!("ls '{record}'/*/source-lock.json > ../records"),
        );
        let j = lab.push(&job).unwrap().journal.unwrap();
        assert_eq!(j.phase, Phase::Synced, "{kind}");
        assert_written(&lab, "from b");
        let locked = !fs::read(lab.base.join("records")).unwrap().is_empty();
        assert_eq!(locked, kind == "unborn", "{kind}");
        // 升級前的舊共享在收下之前就地補上分支。
        assert_eq!(j.branch.as_deref(), Some(branch), "{kind}");
        assert_eq!((lab.row().format, lab.row().epoch), (1, 1), "{kind}");
        assert_eq!(lab.row().state, "active");
        assert_eq!(lab.row().applied_commit, Some(job.updates[0].1.clone()));
        if kind == "unborn" {
            assert!(!lab.run(&lab.repo, &["rev-parse", "HEAD"]).status.success());
            lab.assert_unlocked(kind);
        }
    }
}

#[test]
fn pushing_to_an_old_git_share_upgrades_it_and_receives_nothing() {
    let lab = Lab::new();
    lab.state
        .store
        .0
        .lock()
        .unwrap()
        .execute_batch(
            "UPDATE pool_shares SET format=0,branch=NULL,versioned=NULL; DELETE FROM pool_share_branches;",
        )
        .unwrap();
    shadow_update(
        &lab.paths,
        "refs/heads/main",
        lab.row().head.as_deref().unwrap(),
    );
    let source = files(&lab.repo);
    assert_eq!(lab.prepare().err().unwrap().code, "rebuilt");
    assert_eq!((lab.row().format, lab.row().epoch), (1, 2));
    assert_eq!(files(&lab.repo), source);
    assert_eq!(fs::read_dir(&lab.paths.recovery_dir).unwrap().count(), 0);
    lab.assert_unlocked("升級");
    // 重新取得之後照常推送。
    let job = lab.job("feature-a");
    assert_eq!(
        lab.push(&job).unwrap().journal.unwrap().phase,
        Phase::Synced
    );
}

/// 本地的 `main` 接續成別的分支之後，已收下的提交同時屬於兩個分支：B 斷線後以提交查詢仍要得到當時的那一次。
#[test]
fn a_push_received_before_joining_git_is_still_found_by_its_commits() {
    let mut lab = Lab::empty();
    fs::write(lab.repo.join("same.txt"), "one").unwrap();
    lab.share(lab.repo.clone());
    let by_commit = |lab: &Lab, commit: &str| {
        let query = transactions::Status {
            stream: None,
            commit: Some(commit.into()),
        };
        transactions::status(&lab.state, &lab.id, query).unwrap()
    };

    // 一次推送兩個提交，之後再推送一次。
    let (work, middle) = lab.work("main");
    let first = lab.change(&work, "second commit");
    let job = lab.job_of(work.clone(), first.clone(), "main");
    let one = lab.push(&job).unwrap();
    assert_eq!(one.journal.unwrap().phase, Phase::Synced, "{}", one.output);
    let second = lab.change(&work, "third commit");
    let job = lab.job_of(work.clone(), second.clone(), "main");
    let two = lab.push(&job).unwrap();
    assert_eq!(two.journal.unwrap().phase, Phase::Synced, "{}", two.output);

    lab.git(&["init", "-q", "-b", "feature"]);
    lab.git(&["add", "."]);
    lab.git(&["commit", "-qm", "one"]);
    let expect = |lab: &Lab, why: &str| {
        for (commit, tx) in [
            (&middle, &one.stream),
            (&first, &one.stream),
            (&second, &two.stream),
        ] {
            let found = by_commit(lab, commit);
            assert_eq!(found["state"], "synced", "{why}：{found}");
            assert_eq!(found["tx"].as_str(), Some(tx.as_str()), "{why}：{found}");
            assert_eq!(found["branch"], "main", "{why}：{found}");
        }
        assert_eq!(lab.status(&one.stream)["state"], "synced", "{why}");
    };
    expect(&lab, "還沒接續");

    // 對方還在 `main`：接續成目前的分支，這次推送不收，來源不動。
    let source = files(&lab.repo);
    let third = lab.change(&work, "late");
    let job = lab.job_of(work.clone(), third.clone(), "main");
    let late = lab.push(&job).unwrap();
    assert!(late.refusal.is_some(), "{}", late.output);
    assert_eq!(files(&lab.repo), source);
    assert_eq!(lab.tip("main"), None);
    // 內容沒變：新分支就是原本最後的提交，屬於收下它的那一次推送。
    assert_eq!(lab.tip("feature").as_ref(), Some(&second));
    expect(&lab, "接續之後");
    assert_eq!(by_commit(&lab, &third)["state"], "not_received");

    // 新分支上再推送一次：較早的提交仍屬於當時的那一次。
    let job = lab.job("feature");
    let next = lab.push(&job).unwrap();
    assert_eq!(
        next.journal.unwrap().phase,
        Phase::Synced,
        "{}",
        next.output
    );
    expect(&lab, "新分支推送之後");
    let found = by_commit(&lab, &job.updates[0].1);
    assert_eq!(found["tx"].as_str(), Some(next.stream.as_str()), "{found}");
    assert_eq!(found["branch"], "feature");
    lab.assert_unlocked("接續");
}

#[test]
fn a_push_is_refused_while_the_git_folder_is_missing() {
    let lab = Lab::new();
    let before = (lab.row().head, lab.refs());
    let away = lab.base.join("away");
    fs::rename(lab.repo.join(".git"), &away).unwrap();
    let source = files(&lab.repo);
    let error = lab.prepare().err().unwrap();
    assert_eq!(error.code, "paused");
    assert!(
        error.message.contains("未找到原 Git 仓库"),
        "{}",
        error.message
    );
    assert_eq!((lab.row().head, lab.refs()), before);
    assert_eq!(files(&lab.repo), source);
    assert_eq!(fs::read_dir(&lab.paths.recovery_dir).unwrap().count(), 0);

    fs::rename(&away, lab.repo.join(".git")).unwrap();
    let job = lab.job("feature-a");
    assert_eq!(
        lab.push(&job).unwrap().journal.unwrap().phase,
        Phase::Synced
    );
}

fn shadow_update(paths: &SharePaths, name: &str, tip: &str) {
    let mut cmd = shadow::isolated_git_cmd(Some(&paths.shadow_git), &paths.git_home);
    cmd.args(["update-ref", name, tip]);
    shadow::run_git_checked(cmd, "git update-ref").unwrap();
}

#[tokio::test]
async fn stopping_the_server_pauses_at_a_checkpoint_and_releases_the_lock() {
    for point in [
        "received",
        "BeforeStage",
        "BeforeReplace",
        "OldMoved",
        "AfterItem",
        "BeforeFlush",
    ] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let source = files(&lab.repo);
        lab.on(point, "halt");
        assert_eq!(lab.push(&job).err().unwrap().code, "stopping", "{point}");
        lab.assert_unlocked(point);
        if point == "received" {
            assert_eq!(files(&lab.repo), source);
        }
        // 停在檢查點不是衝突；結束前的這段時間也不能拍到寫了一半的內容。
        assert!(!matches!(
            lab.only_journal().phase,
            Phase::RecoveryRequired | Phase::Synced
        ));
        assert!(super::super::recover::has_block_marker(&lab.paths));
        assert_eq!(lab.prepare().err().unwrap().code, "blocked", "{point}");
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(lab.only_journal().phase, Phase::Synced, "{point}");
            assert_written(&lab, "from b");
            assert_synced(&lab, &job.updates[0].1, "feature-a");
            lab.assert_unlocked(point);
        }
    }
}

#[tokio::test]
async fn stopping_during_recovery_or_resolution_keeps_the_progress() {
    // 重啟恢復途中又被要求停止。
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("OldMoved", "kill");
    assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
    let state = AppState::for_test(&lab.base);
    state.pool_flows.halted().store(true, Ordering::SeqCst);
    super::super::recover::startup(state).await.unwrap();
    assert_eq!(lab.only_journal().phase, Phase::Applying);
    lab.assert_unlocked("恢復途中停止");
    lab.restart().await;
    assert_written(&lab, "from b");
    assert_synced(&lab, &job.updates[0].1, "feature-a");

    // 衝突處理途中被要求停止：計畫留著，下次啟動接著做。
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("BeforeStage", POINT_ELSEWHERE);
    let j = lab.push(&job).unwrap().journal.unwrap();
    lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
    lab.on("OldMoved", "halt");
    let error = lab.resolve(&j.id, Action::Retry).unwrap_err();
    assert_eq!(error.code, "stopping");
    lab.assert_unlocked("衝突處理途中停止");
    for _ in 0..2 {
        lab.restart().await;
        assert_eq!(lab.only_journal().resolution, Some(Action::Retry));
        assert_written(&lab, "from b");
        assert_synced(&lab, &job.updates[0].1, "feature-a");
        lab.assert_unlocked("重啟後");
    }
}

/// 同一個倉庫只有一把索引鎖，兩個子資料夾各自共享時，重啟的恢復要輪流做完，不會互相等到封鎖。
#[tokio::test]
async fn two_shares_of_one_repository_both_recover() {
    let mut lab = Lab::with(|_, repo| {
        fs::create_dir(repo.join("other")).unwrap();
        fs::write(repo.join("other/deep.txt"), "deep").unwrap();
        repo.join("sub")
    });
    let mut shares = Vec::new();
    for name in ["sub", "other"] {
        if name == "other" {
            lab.share(lab.repo.join(name));
        }
        let job = lab.job("feature-a");
        let _ = fs::remove_file(lab.base.join("points/AfterItem.done"));
        lab.on("AfterItem", "kill");
        assert_eq!(
            lab.push_in_child(&job).signal(),
            Some(libc::SIGKILL),
            "{name}"
        );
        if name == "sub" {
            // 第一個共享留下的鎖由使用者刪除，它的紀錄還在；第二個共享留著自己的鎖。
            fs::remove_file(lab.repo.join(".git/index.lock")).unwrap();
        }
        shares.push((lab.id.clone(), lab.root.clone(), job));
    }
    for _ in 0..2 {
        lab.restart().await;
        let deadline = Instant::now() + Duration::from_secs(30);
        for (id, root, job) in &shares {
            lab.id = id.clone();
            lab.paths = SharePaths::for_share(&lab.data(), id);
            lab.root = root.clone();
            while lab.row().state != "active" {
                assert!(Instant::now() < deadline, "{}：沒有恢復", root.display());
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            assert_eq!(fs::read(root.join("new/dir/file.txt")).unwrap(), b"from b");
            assert_synced(&lab, &job.updates[0].1, "feature-a");
            assert_eq!(lab.only_journal().phase, Phase::Synced);
            lab.assert_unlocked(&root.display().to_string());
        }
    }
}

#[test]
fn refused_retries_stay_out_of_the_lists_but_keep_their_reason() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let written = lab.push(&job).unwrap().journal.unwrap();
    let (work, new) = lab.work("feature-a");
    let job = lab.job_of(work, new, "feature-a");
    let mut streams = Vec::new();
    for i in 0..25 {
        lab.on(
            "hook",
            if i == 0 {
                POINT_ELSEWHERE
            } else {
                "printf other > .git/index.lock"
            },
        );
        let result = lab.push(&job).unwrap();
        streams.push((result.stream, result.refusal.unwrap().message));
        lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
        let _ = fs::remove_file(lab.repo.join(".git/index.lock"));
    }
    for (stream, message) in &streams {
        let status = lab.status(stream);
        assert_eq!(status["state"], "not_received");
        assert_eq!(status["message"], *message);
    }
    let recent = shares::get(&lab.state, &lab.id, true).unwrap().transactions;
    assert_eq!(
        recent.iter().map(|tx| &tx.id).collect::<Vec<_>>(),
        [&written.id]
    );
    let page = transactions::list(&lab.state, &lab.id, Default::default()).unwrap();
    assert_eq!(page["transactions"].as_array().unwrap().len(), 1);
    assert_eq!(page["transactions"][0]["id"], written.id);
}

#[tokio::test]
async fn chinese_branch_names_are_shown_written_and_recovered() {
    const NAME: &str = "功能/登录页";
    let lab = Lab::new();
    lab.git(&["switch", "-q", "-c", NAME]);
    lab.sync();
    let job = lab.job(NAME);

    // 來源在別的分支：拒絕的說明照原樣顯示分支名。推送前與推送途中切換走，走的是不同的檢查。
    for before in [true, false] {
        if before {
            lab.git(&["switch", "-q", "main"]);
        } else {
            lab.on("hook", SWITCH);
        }
        let refusal = lab.push(&job).unwrap().refusal.unwrap();
        assert_eq!(refusal.code, "branch_mismatch");
        for text in [format!("不能写入 {NAME}"), format!("切换回 {NAME}")] {
            assert!(refusal.message.contains(&text), "{}", refusal.message);
        }
        assert!(!refusal.message.contains("\\u"), "{}", refusal.message);
        lab.git(&["switch", "-q", NAME]);
    }
    // 沒有共享過的分支不請使用者切換回去。
    let mut other = job.clone();
    (other.updates[0].0, other.updates[0].2) = (ZERO.into(), "refs/heads/没有的分支".into());
    let refusal = lab.push(&other).unwrap().refusal.unwrap();
    assert_eq!(
        refusal.message,
        format!("只能写入当前分支 {NAME}，请先切换到 {NAME} 再推送")
    );

    // 寫回途中強制結束，重啟後在同一個分支做完。
    lab.on("OldMoved", "kill");
    assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
    for _ in 0..2 {
        lab.restart().await;
        assert_written(&lab, "from b");
        assert_synced(&lab, &job.updates[0].1, NAME);
        lab.assert_unlocked(NAME);
    }
    assert_eq!(lab.only_journal().branch.as_deref(), Some(NAME));

    // 重啟時在別的分支：等待的說明同樣照原樣顯示。
    let new = lab.change(&job.work, "again");
    let next = lab.job_of(job.work.clone(), new, NAME);
    let _ = fs::remove_file(lab.base.join("points/OldMoved.done"));
    lab.on("OldMoved", "kill");
    assert_eq!(lab.push_in_child(&next).signal(), Some(libc::SIGKILL));
    fs::remove_file(lab.repo.join(".git/index.lock")).unwrap();
    lab.git(&["symbolic-ref", "HEAD", "refs/heads/main"]);
    lab.restart().await;
    let waiting = lab.journals().into_iter().find(|j| j.waiting()).unwrap();
    let message = waiting.message.unwrap();
    assert!(message.contains(&format!("切换回 {NAME}")), "{message}");
}

/// 在 hook 裡留下一個後代：關閉標準輸出入，仍拿著 `receive.lock` 的描述符，直到 `alive` 被刪掉。
const LINGER: &str = "(while [ -f ../alive ]; do sleep .02; done) </dev/null >/dev/null 2>&1 &";

impl Lab {
    fn linger(&self) -> PathBuf {
        let alive = self.base.join("alive");
        fs::write(&alive, "").unwrap();
        self.on("prepared", LINGER);
        alive
    }

    /// 背景重試做完為止；逾時時印出最後的狀態。
    async fn until_active(&self, label: &str) {
        let until = Instant::now() + Duration::from_secs(20);
        while self.row().state != "active" || super::super::recover::has_block_marker(&self.paths) {
            assert!(Instant::now() < until, "{label}：{:?}", self.row().state);
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    fn sql(&self, sql: &str) {
        self.state
            .store
            .0
            .lock()
            .unwrap()
            .execute_batch(sql)
            .unwrap();
    }
}

/// 組長已結束、後代還拿著接收鎖：不清理、不認領、不寫回，也不封鎖；後代離開後在背景自動做完。
#[tokio::test]
async fn a_lingering_descendant_postpones_the_writeback_until_it_leaves() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let source = files(&lab.repo);
    let alive = lab.linger();
    let mut receive = lab.prepare().unwrap();
    let output = lab.send(&mut receive, &job);
    assert!(lab.fired("prepared"), "{output}");
    receive.patience = Duration::from_millis(200);
    let error = receive.settle(&lab.state).unwrap_err();
    assert_eq!(error.code, "busy");
    assert!(super::super::recover::resumable(&error));
    let (share, paths) = (receive.share.clone(), receive.paths.clone());
    super::super::recover::postpone(&lab.state, share, paths, &error).unwrap();
    drop(receive);

    // 至少經過一次背景重試（2 秒後）仍然不動。
    tokio::time::sleep(Duration::from_millis(2600)).await;
    assert_eq!(files(&lab.repo), source);
    assert!(lab.repo.join(".git/index.lock").exists());
    assert_eq!(lab.only_journal().phase, Phase::Prepared);
    assert_eq!(lab.tip("feature-a").as_ref(), Some(&job.updates[0].1));
    assert!(super::super::recover::has_block_marker(&lab.paths));
    assert_eq!(lab.prepare().err().unwrap().code, "blocked");

    fs::remove_file(alive).unwrap();
    lab.until_active("後代離開後").await;
    assert!(!super::super::recover::has_block_marker(&lab.paths));
    assert_eq!(lab.only_journal().phase, Phase::Synced);
    for _ in 0..2 {
        assert_written(&lab, "from b");
        assert_synced(&lab, &job.updates[0].1, "feature-a");
        lab.assert_unlocked("後代離開後");
        lab.restart().await;
    }
}

/// `Receive` 被取消而析構時，子程序的鎖也不能一起放開；沒有交給子程序的鎖則立刻放開。
#[test]
fn dropping_a_receive_does_not_unlock_its_descendants() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    drop(lab.prepare().unwrap());
    drop(receive_lock(&lab.paths, Duration::ZERO).unwrap());

    let alive = lab.linger();
    let mut receive = lab.prepare().unwrap();
    lab.send(&mut receive, &job);
    drop(receive);
    let held = receive_lock(&lab.paths, Duration::ZERO);
    assert_eq!(held.err().unwrap().code, "busy");
    fs::remove_file(alive).unwrap();
    drop(receive_lock(&lab.paths, Duration::from_secs(10)).unwrap());
}

/// 執行內核要結束時不等滿後代的時限，也不記成衝突。
#[tokio::test]
async fn stopping_does_not_wait_for_a_lingering_descendant() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let alive = lab.linger();
    let mut receive = lab.prepare().unwrap();
    lab.send(&mut receive, &job);
    lab.state.pool_flows.halted().store(true, Ordering::SeqCst);
    let began = Instant::now();
    assert_eq!(receive.settle(&lab.state).unwrap_err().code, "stopping");
    assert!(began.elapsed() < Duration::from_secs(10));
    drop(receive);
    fs::remove_file(alive).unwrap();
    for _ in 0..2 {
        lab.restart().await;
        assert_written(&lab, "from b");
        assert_synced(&lab, &job.updates[0].1, "feature-a");
        lab.assert_unlocked("重啟後");
    }
}

/// 同名分支的另一個倉庫；`frozen` 是換完那一刻的樣子。`rm` 的那一種可能拿到同一個 inode。
fn replacements() -> [(&'static str, String); 2] {
    let init =
        "git init -q -b feature-a && git add -A && git commit -qm other && cp -a . ../frozen";
    [
        ("移走", format!("mv .git ../old-git && {init}")),
        ("刪掉重建", format!("rm -rf .git && {init}")),
    ]
}

/// 倉庫換了：一項都沒寫、新倉庫的 `.git` 沒被動到；使用者選擇處理方式後才在新的倉庫上完成。
fn assert_replaced_then_resolved(lab: &Lab, action: Action, label: &str) {
    let frozen = lab.base.join("frozen");
    assert_eq!(tree(&lab.repo), tree(&frozen), "{label}");
    let j = lab.only_journal();
    assert_eq!(j.phase, Phase::RecoveryRequired, "{label}");
    assert!(j.received && !j.waiting(), "{label}");
    assert!(j.message.as_ref().unwrap().contains("已被更换"), "{label}");
    assert_eq!(lab.row().state, "blocked", "{label}");
    let git = tree(&lab.git_dir());
    lab.resolve(&j.id, action).unwrap();
    assert_eq!(lab.row().state, "active", "{label}");
    assert_eq!(lab.only_journal().resolution, Some(action), "{label}");
    if action == Action::Retry {
        let file = lab.root.join("new/dir/file.txt");
        assert_eq!(fs::read_to_string(file).unwrap(), "from b", "{label}");
    }
    assert_eq!(tree(&lab.git_dir()), git, "{label}");
    lab.assert_unlocked(label);
}

#[test]
fn another_repository_with_the_same_branch_is_not_written() {
    for (label, script) in replacements() {
        for subfolder in [false, true] {
            let label = format!("{label} 子資料夾 {subfolder}");
            let lab = Lab::with(|_, repo| repo.join(if subfolder { "sub" } else { "" }));
            let job = lab.job("feature-a");
            lab.on("received", &script);
            let j = lab.push(&job).unwrap().journal.unwrap();
            assert_eq!(j.phase, Phase::RecoveryRequired, "{label}");
            assert_replaced_then_resolved(&lab, Action::Retry, &label);
        }
    }
}

#[tokio::test]
async fn another_repository_found_after_a_restart_is_not_written() {
    for (label, script) in replacements() {
        for subfolder in [false, true] {
            let label = format!("重啟 {label} 子資料夾 {subfolder}");
            let lab = Lab::with(|_, repo| repo.join(if subfolder { "sub" } else { "" }));
            let job = lab.job("feature-a");
            lab.on("received", "kill");
            assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
            lab.on("replace", &script);
            reached("replace");
            for _ in 0..2 {
                lab.restart().await;
                assert_eq!(lab.only_journal().phase, Phase::RecoveryRequired, "{label}");
            }
            assert_replaced_then_resolved(&lab, Action::Retry, &label);
        }
    }
}

/// 處理衝突途中被強制結束、倉庫又被換掉：計畫改記為停下，由使用者在新的倉庫上重新選擇，不會一直是「正忙」。
#[tokio::test]
async fn an_interrupted_resolution_stops_when_the_repository_is_replaced() {
    for step in ["applying", "snapshot"] {
        let lab = Lab::new();
        let mut job = lab.job("feature-a");
        lab.on("received", POINT_ELSEWHERE);
        let j = lab.push(&job).unwrap().journal.unwrap();
        lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
        job.resolve = Some((j.id.clone(), Action::KeepA));
        lab.on("BeforeFlush", "kill");
        assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
        let file = lab.paths.recovery_dir.join(&j.id).join("resolution.json");
        let text = fs::read_to_string(&file).unwrap();
        assert!(text.contains("applying"), "{text}");
        fs::write(&file, text.replace("applying", step)).unwrap();
        lab.on("replace", &replacements()[0].1);
        reached("replace");
        for _ in 0..2 {
            lab.restart().await;
            assert_eq!(tree(&lab.repo), tree(&lab.base.join("frozen")), "{step}");
        }
        assert_replaced_then_resolved(&lab, Action::KeepA, step);
    }
}

/// 沒有記下倉庫的舊紀錄照原本的規則：分支相同就接著做完。
#[tokio::test]
async fn journals_without_a_repository_still_recover() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("received", "kill");
    assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
    let file = Artifacts::new(&lab.paths, &lab.only_journal().id).journal();
    let mut value: serde_json::Value = journal::read_json(&file).unwrap();
    assert!(value.as_object_mut().unwrap().remove("source").is_some());
    fs::write(&file, value.to_string()).unwrap();
    for _ in 0..2 {
        lab.restart().await;
        assert_written(&lab, "from b");
        assert_synced(&lab, &job.updates[0].1, "feature-a");
    }
}

/// 處理衝突時，檔案掃描完、更新引用之前切走：不能把這份內容記到原來的分支。
#[tokio::test]
async fn switching_while_a_resolution_is_scanned_does_not_move_the_reference() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    lab.on("received", POINT_ELSEWHERE);
    let j = lab.push(&job).unwrap().journal.unwrap();
    lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
    let refs = lab.refs();
    lab.on("scanned", POINT_ELSEWHERE);
    super::super::snapshot::SCAN_HOOK
        .with(|hook| *hook.borrow_mut() = Some(Box::new(|_| reached("scanned"))));
    let result = lab.resolve(&j.id, Action::KeepA);
    super::super::snapshot::SCAN_HOOK.with(|hook| *hook.borrow_mut() = None);
    assert!(lab.fired("scanned"));
    assert_eq!(result.unwrap_err().code, "waiting_branch");
    assert_eq!(lab.refs(), refs);
    assert_eq!(lab.row().state, "blocked");
    assert!(lab.only_journal().waiting());
    lab.assert_unlocked("掃描後切走");

    lab.restart().await;
    assert_eq!(lab.refs(), refs);
    lab.git(&["symbolic-ref", "HEAD", "refs/heads/feature-a"]);
    for _ in 0..2 {
        lab.restart().await;
        assert_eq!(lab.only_journal().resolution, Some(Action::KeepA));
        assert_eq!(lab.row().state, "active");
        lab.assert_unlocked("切換回去後");
    }
}

/// 檔案都寫完、日誌已是「已同步」，只有資料庫存不進去：不能變回衝突，能存之後自動補記。
#[tokio::test]
async fn a_failed_database_write_after_syncing_is_recorded_later() {
    const REJECT: &str = "CREATE TRIGGER reject BEFORE UPDATE ON pool_transactions
        WHEN NEW.state='synced' BEGIN SELECT RAISE(ABORT, 'full'); END;";
    for restarted in [false, true] {
        let label = format!("重啟 {restarted}");
        let lab = Lab::new();
        let job = lab.job("feature-a");
        if restarted {
            lab.on("received", "kill");
            assert_eq!(lab.push_in_child(&job).signal(), Some(libc::SIGKILL));
            lab.sql(REJECT);
            lab.restart().await;
        } else {
            lab.sql(REJECT);
            let mut receive = lab.prepare().unwrap();
            lab.send(&mut receive, &job);
            let error = receive.settle(&lab.state).unwrap_err();
            assert_eq!(error.code, "unrecorded");
            let (share, paths) = (receive.share.clone(), receive.paths.clone());
            super::super::recover::postpone(&lab.state, share, paths, &error).unwrap();
        }
        for _ in 0..2 {
            assert_eq!(lab.only_journal().phase, Phase::Synced, "{label}");
            assert_written(&lab, "from b");
            lab.assert_unlocked(&label);
            assert_eq!(lab.row().state, "blocked", "{label}");
            // 等一次背景重試，仍存不進去時狀態不變。
            tokio::time::sleep(Duration::from_millis(2500)).await;
        }
        lab.sql("DROP TRIGGER reject;");
        lab.until_active(&label).await;
        assert_synced(&lab, &job.updates[0].1, "feature-a");
        let state = &transactions::detail(&lab.state, &lab.id, &lab.only_journal().id, true)
            .unwrap()["state"];
        assert_eq!(state, "synced", "{label}");
    }
}

/// 已按分支同步的共享收到沒有來源的接收內容時拒絕，不當成舊格式略過來源的鎖與核對。
#[test]
fn a_context_without_its_source_is_refused() {
    let lab = Lab::new();
    let job = lab.job("feature-a");
    let (source, refs) = (tree(&lab.repo), lab.refs());
    let mut receive = lab.prepare().unwrap();
    let file = receive.gate.0.join("context.json");
    let mut value: serde_json::Value = journal::read_json(&file).unwrap();
    assert!(value.as_object_mut().unwrap().remove("source").is_some());
    fs::write(&file, value.to_string()).unwrap();
    let output = lab.send(&mut receive, &job);
    assert!(output.contains("缺少来源分支的记录"), "{output}");
    assert!(receive.settle(&lab.state).unwrap().is_none());
    assert_eq!(tree(&lab.repo), source);
    assert_eq!(lab.refs(), refs);
}

const ACTIONS: [Action; 4] = [
    Action::Retry,
    Action::ApplyB,
    Action::KeepA,
    Action::Restore,
];
const WRITES: [&str; 4] = ["BeforeStage", "BeforeReplace", "OldMoved", "AfterItem"];

impl Lab {
    fn head_to(&self, branch: &str) {
        self.git(&["symbolic-ref", "HEAD", &format!("refs/heads/{branch}")]);
    }

    /// 停在衝突、來源在原來的分支上；還原要有寫過的檔案才有事可做。
    fn conflicted(&self, action: Action) -> String {
        self.stopped_at(if action == Action::Restore {
            "applied"
        } else {
            "received"
        })
    }

    fn stopped_at(&self, stop: &str) -> String {
        self.on(stop, POINT_ELSEWHERE);
        let j = self.push(&self.job("feature-a")).unwrap().journal.unwrap();
        assert_eq!(j.phase, Phase::RecoveryRequired);
        self.head_to("feature-a");
        for point in WRITES {
            let _ = fs::remove_file(self.base.join(format!("points/{point}.done")));
        }
        j.id
    }

    fn retry(&self, tx: &str) -> Result<serde_json::Value, PoolError> {
        let input = resolve::Input {
            action: Action::Retry,
            seen: None,
            theirs: Vec::new(),
        };
        resolve::resolve(&self.state, &self.id, tx, input)
    }

    /// 這筆事務用 `action` 處理完，共享可以繼續使用。
    fn assert_resolved(&self, action: Action, label: &str) {
        let j = self.only_journal();
        assert!(
            j.finished() && j.reason.is_none(),
            "{label}：{:?}",
            j.message
        );
        assert_eq!(j.resolution, Some(action), "{label}");
        let row = self.row();
        assert_eq!(row.state, "active", "{label}");
        assert_eq!(row.head, j.resolved_head, "{label}");
        assert_eq!(self.tip("feature-a"), j.resolved_head, "{label}");
        self.assert_unlocked(label);
    }
}

/// 沒有中斷時，每一種處理方式的最後結果。
fn uninterrupted(action: Action) -> Tree {
    let lab = Lab::new();
    let tx = lab.conflicted(action);
    lab.resolve(&tx, action).unwrap();
    lab.assert_resolved(action, "沒有中斷");
    files(&lab.repo)
}

/// 處理衝突途中切走：計畫原封不動，切換回去後不必重啟、不必重選，結果與沒有中斷時相同。
#[test]
fn switching_away_during_a_resolution_keeps_the_plan_until_switched_back() {
    let groups = [
        (Action::Retry, ["BeforeStage", "BeforeReplace"]),
        // ApplyB 在 OldMoved 尚未搬入 replaced，在 AfterItem 已搬入（續做走 detached 讀取 saved_meta）。
        (Action::ApplyB, ["OldMoved", "AfterItem"]),
        (Action::KeepA, ["BeforeStage", "AfterItem"]),
        // Restore 自 applied 反向還原既有檔案，覆蓋暫存備妥與移開原檔兩處檢查點。
        (Action::Restore, ["BeforeReplace", "OldMoved"]),
    ];
    std::thread::scope(|scope| {
        for chunk in groups.chunks(2) {
            scope.spawn(move || {
                for &(action, points) in chunk {
                    let expected = uninterrupted(action);
                    for point in points {
                        let label = format!("{action:?} {point}");
                        let lab = Lab::new();
                        let tx = lab.conflicted(action);
                        lab.on(point, &format!("{POINT_ELSEWHERE}\ncp -a . ../frozen"));
                        let error = lab.resolve(&tx, action).unwrap_err();
                        assert!(lab.fired(point), "{label}");
                        assert_eq!(error.code, "waiting_branch", "{label}");
                        let frozen = files(&lab.base.join("frozen"));
                        assert_eq!(files(&lab.repo), frozen, "{label}");
                        assert!(lab.only_journal().waiting(), "{label}");
                        // 還在別的分支時再按一次，什麼都不寫。
                        assert_eq!(lab.retry(&tx).unwrap_err().code, "waiting_branch");
                        assert_eq!(files(&lab.repo), frozen, "{label}");
                        assert_eq!(lab.row().state, "blocked", "{label}");
                        lab.assert_unlocked(&label);

                        lab.head_to("feature-a");
                        for other in ACTIONS.into_iter().filter(|a| *a != Action::Retry) {
                            let error = lab.resolve(&tx, other).unwrap_err();
                            assert_eq!(error.code, "resolution_unfinished", "{label}");
                        }
                        assert_eq!(files(&lab.repo), frozen, "{label}");
                        lab.retry(&tx).unwrap();
                        assert_eq!(files(&lab.repo), expected, "{label}");
                        lab.assert_resolved(action, &label);
                    }
                }
            });
        }
    });
}

/// 解除封鎖後恢復成停下之前的狀態，不是一律執行中。
#[test]
fn resolving_restores_the_state_before_the_block() {
    for prior in ["active", "paused"] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        let mut receive = lab.prepare().unwrap();
        lab.send(&mut receive, &job);
        lab.sql(&format!("UPDATE pool_shares SET state='{prior}'"));
        lab.git(&["symbolic-ref", "HEAD", "refs/heads/main"]);
        let j = receive.settle(&lab.state).unwrap().unwrap();
        drop(receive);
        assert!(j.waiting());
        assert_eq!(lab.row().state, "blocked");
        lab.head_to("feature-a");
        lab.resolve(&j.id, Action::Retry).unwrap();
        assert_eq!(lab.row().state, prior);
        assert!(!super::super::recover::has_block_marker(&lab.paths));
    }
}

/// 已處理完的事務在重啟時補做收尾，不能解除後來另一筆事務的封鎖。
#[tokio::test]
async fn finishing_an_older_transaction_keeps_a_newer_block() {
    let lab = Lab::new();
    let tx = lab.conflicted(Action::KeepA);
    let plan = lab.paths.recovery_dir.join(&tx).join("resolution.json");
    lab.on("BeforeFlush", &format!("cp '{}' ../plan", plan.display()));
    lab.resolve(&tx, Action::KeepA).unwrap();
    lab.on("received", POINT_ELSEWHERE);
    let newer = lab.push(&lab.job("feature-a")).unwrap().journal.unwrap();
    assert!(newer.waiting());
    fs::copy(lab.base.join("plan"), &plan).unwrap();
    for _ in 0..2 {
        lab.restart().await;
        assert_eq!(lab.row().state, "blocked");
        assert!(super::super::recover::has_block_marker(&lab.paths));
        assert!(!plan.exists());
    }
    lab.head_to("feature-a");
    lab.resolve(&newer.id, Action::Retry).unwrap();
    assert_eq!(lab.row().state, "active");
}

/// 看不出來源在哪個分支時，詳情只說明原因，不把磁碟上的檔案說成這筆事務的目前內容。
#[test]
fn details_give_only_the_reason_when_the_branch_cannot_be_read() {
    let lab = Lab::new();
    let tx = lab.conflicted(Action::KeepA);
    let detail = || transactions::detail(&lab.state, &lab.id, &tx, true).unwrap();
    assert!(detail()["seen"].is_string());
    fs::write(lab.repo.join(".git/HEAD"), "broken").unwrap();
    let broken = detail();
    assert!(broken["seen"].is_null());
    assert!(!broken["reason"].as_str().unwrap().is_empty());
    for item in broken["items"].as_array().unwrap() {
        assert!(item.get("currentModifiedAt").is_none(), "{item}");
    }
}

/// 讓停下的寫回繼續的入口。
#[derive(Clone, Copy, Debug)]
enum Entry {
    Restart,
    Retry,
    Connect,
}
const ENTRIES: [Entry; 3] = [Entry::Restart, Entry::Retry, Entry::Connect];

impl Lab {
    async fn enter(&self, entry: Entry) {
        match entry {
            Entry::Restart => self.restart().await,
            Entry::Retry => drop(self.retry(&self.only_journal().id)),
            Entry::Connect => {
                super::super::recover::continue_waiting(&self.state, &self.id).unwrap()
            }
        }
    }

    fn peers_see(&self) -> &'static str {
        super::super::recover::state_for_peers(&self.state, &self.id, &self.paths)
    }

    /// 還在別的分支時，每一種入口都不動來源、不動計畫與備份。
    async fn assert_waits(&self, label: &str) {
        let (source, kept) = (tree(&self.repo), self.kept());
        for entry in ENTRIES {
            self.enter(entry).await;
            assert_eq!(tree(&self.repo), source, "{label} {entry:?}");
            assert_eq!(self.kept(), kept, "{label} {entry:?}");
            assert!(self.only_journal().waiting(), "{label} {entry:?}");
            assert_eq!(self.row().state, "blocked", "{label} {entry:?}");
        }
        assert_eq!(self.peers_see(), "blocked", "{label}");
        self.assert_unlocked(label);
    }

    fn kept(&self) -> Tree {
        let mut kept = tree(&self.paths.recovery_dir);
        kept.retain(|_, (_, hash)| hash != "目录");
        kept
    }
}

/// 處理方式 × 一般衝突或寫到一半 × 四個寫入點 × 執行中切走或強制結束後切走（四個寫入點全跑，其餘維度輪流搭配並保留刪除項與修改項的 `.old`／`.new` 耦合）：
/// 不在原來的分支時一項都不寫，切換回去後的結果與沒有中斷時相同。
async fn interrupted_everywhere(action: Action) {
    let cases: &[(&str, &[(&str, bool)])] = match action {
        Action::Restore => &[
            // 尚未寫入任何檔案時還原無事可做（覆蓋直接執行與子程序兩種路徑）。
            ("received", &[("BeforeStage", false), ("AfterItem", true)]),
            // 已刪除一項後還原該新增項，四個寫入點全跑並輪流搭配切走與強制結束。
            (
                "AfterItem",
                &[
                    ("BeforeStage", true),
                    ("BeforeReplace", false),
                    ("OldMoved", false),
                    ("AfterItem", true),
                ],
            ),
        ],
        Action::KeepA => &[
            // received 停下時首項為刪除（gone.txt），覆蓋刪除前與移為 .old；AfterItem 停下時剩新增與修改項。
            ("received", &[("BeforeReplace", true), ("OldMoved", false)]),
            (
                "AfterItem",
                &[
                    ("BeforeStage", false),
                    ("BeforeReplace", true),
                    ("OldMoved", false),
                    ("AfterItem", true),
                ],
            ),
        ],
        Action::Retry | Action::ApplyB => &[
            ("received", &[("BeforeReplace", false), ("OldMoved", true)]),
            (
                "AfterItem",
                &[
                    ("BeforeStage", true),
                    ("BeforeReplace", false),
                    ("OldMoved", true),
                    ("AfterItem", false),
                ],
            ),
        ],
    };
    for (stop, points) in cases {
        let mut expected = None;
        for &(point, killed) in *points {
            let label = format!("{action:?} {stop} {point} 強制結束 {killed}");
            let lab = Lab::new();
            let tx = lab.stopped_at(stop);
            if killed {
                let mut job = lab.job("feature-a");
                job.resolve = Some((tx.clone(), action));
                lab.on(point, "kill");
                let status = lab.push_in_child(&job);
                assert_eq!(status.signal().is_some(), lab.fired(point), "{label}");
            } else {
                lab.on(point, POINT_ELSEWHERE);
                assert_eq!(lab.resolve(&tx, action).is_err(), lab.fired(point));
            }
            if !lab.fired(point) {
                // 還沒寫過任何檔案（或純新增項無 OldMoved）時，還原沒有停在該點。
                assert!(action == Action::Restore, "{label}");
                lab.assert_resolved(action, &label);
                continue;
            }
            let expected = expected.get_or_insert_with(|| {
                let clean = Lab::new();
                let clean_tx = clean.stopped_at(stop);
                clean.resolve(&clean_tx, action).unwrap();
                files(&clean.repo)
            });
            if killed {
                lab.head_to("main");
                lab.restart().await;
            }
            lab.assert_waits(&label).await;
            lab.head_to("feature-a");
            assert_eq!(lab.peers_see(), "active", "{label}");
            lab.enter(Entry::Connect).await;
            assert_eq!(&files(&lab.repo), expected, "{label}");
            lab.assert_resolved(action, &label);
        }
    }
}

#[tokio::test]
async fn an_interrupted_retry_finishes_after_switching_back() {
    interrupted_everywhere(Action::Retry).await;
}
#[tokio::test]
async fn an_interrupted_apply_b_finishes_after_switching_back() {
    interrupted_everywhere(Action::ApplyB).await;
}
#[tokio::test]
async fn an_interrupted_keep_a_finishes_after_switching_back() {
    interrupted_everywhere(Action::KeepA).await;
}
#[tokio::test]
async fn an_interrupted_restore_finishes_after_switching_back() {
    interrupted_everywhere(Action::Restore).await;
}

/// 每個入口都能接著做四種處理方式（不拍快照與需拍快照兩類處理方式各搭配全部入口）。
#[tokio::test]
async fn every_entry_continues_an_unfinished_resolution() {
    for (action, entries) in [
        (Action::Retry, &[Entry::Restart, Entry::Connect][..]),
        (Action::ApplyB, &[Entry::Retry][..]),
        (Action::KeepA, &[Entry::Restart, Entry::Retry][..]),
        (Action::Restore, &[Entry::Connect][..]),
    ] {
        let expected = uninterrupted(action);
        for &entry in entries {
            let label = format!("{action:?} {entry:?}");
            let lab = Lab::new();
            let tx = lab.conflicted(action);
            lab.on("OldMoved", POINT_ELSEWHERE);
            lab.resolve(&tx, action).unwrap_err();
            lab.head_to("feature-a");
            lab.enter(entry).await;
            assert_eq!(files(&lab.repo), expected, "{label}");
            lab.assert_resolved(action, &label);
        }
    }
}

/// 寫回途中切走、還沒選過處理方式：切換回去後照原本的寫回做完，與沒有切走時相同。
#[test]
fn every_entry_continues_the_original_writeback() {
    let expected = {
        let lab = Lab::new();
        lab.push(&lab.job("feature-a")).unwrap();
        files(&lab.repo)
    };
    // received 涵蓋三種入口在續做途中再次切走的分派；其餘檢查點全數執行並輪流搭配三種入口。
    let cases = [
        ("received", Entry::Restart),
        ("received", Entry::Retry),
        ("received", Entry::Connect),
        ("BeforeStage", Entry::Restart),
        ("BeforeReplace", Entry::Retry),
        ("OldMoved", Entry::Connect),
        ("AfterItem", Entry::Restart),
        ("applied", Entry::Retry),
    ];
    std::thread::scope(|scope| {
        for chunk in cases.chunks(4) {
            let expected = &expected;
            scope.spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                rt.block_on(async {
                    for &(point, entry) in chunk {
                        let label = format!("{point} {entry:?}");
                        let lab = Lab::new();
                        let job = lab.job("feature-a");
                        lab.on(point, POINT_ELSEWHERE);
                        let j = lab.push(&job).unwrap().journal.unwrap();
                        assert!(j.waiting(), "{label}");
                        lab.assert_waits(&label).await;
                        // 接著做的途中再切走一次，仍是等待；再切換回去才做完。
                        if point == "received" {
                            lab.head_to("feature-a");
                            lab.on("BeforeReplace", POINT_ELSEWHERE);
                            match entry {
                                // 檢查點只在設定它的執行緒或子程序裡生效。
                                Entry::Restart => {
                                    assert!(lab.restart_in_child().success(), "{label}")
                                }
                                _ => lab.enter(entry).await,
                            }
                            assert!(lab.fired("BeforeReplace"), "{label}");
                            lab.assert_waits(&label).await;
                        }
                        lab.head_to("feature-a");
                        let git = tree(&lab.git_dir());
                        lab.enter(entry).await;
                        assert_eq!(&files(&lab.repo), expected, "{label}");
                        assert_synced(&lab, &job.updates[0].1, "feature-a");
                        assert_eq!(tree(&lab.git_dir()), git, "{label}");
                        lab.assert_unlocked(&label);
                        lab.restart().await;
                        assert_eq!(lab.only_journal().phase, Phase::Synced, "{label}");
                        lab.sync();
                    }
                });
            });
        }
    });
}

/// 繼續的途中被強制結束：仍是等待，重啟後做完。
#[tokio::test]
async fn continuing_survives_being_killed() {
    for point in [
        "claimed",
        "BeforeStage",
        "BeforeReplace",
        "OldMoved",
        "AfterItem",
    ] {
        let lab = Lab::new();
        let job = lab.job("feature-a");
        lab.on("received", POINT_ELSEWHERE);
        lab.push(&job).unwrap();
        lab.head_to("feature-a");
        let _ = fs::remove_file(lab.base.join(format!("points/{point}.done")));
        lab.on(point, "kill");
        assert_eq!(lab.restart_in_child().signal(), Some(libc::SIGKILL));
        assert!(lab.only_journal().waiting(), "{point}");
        for _ in 0..2 {
            lab.restart().await;
            assert_written(&lab, "from b");
            assert_synced(&lab, &job.updates[0].1, "feature-a");
            lab.assert_unlocked(point);
        }
    }
}

/// 切換回去後有檔案既不是前像也不是後像：一項都不寫，立刻轉成一般衝突，B 看到的也回到封鎖。
#[tokio::test]
async fn a_changed_file_after_switching_back_becomes_an_ordinary_conflict() {
    for planned in [false, true] {
        for entry in ENTRIES {
            let label = format!("已選過處理方式 {planned} {entry:?}");
            let lab = Lab::new();
            let tx = lab.conflicted(Action::Retry);
            if planned {
                lab.on("OldMoved", POINT_ELSEWHERE);
                lab.resolve(&tx, Action::Retry).unwrap_err();
                lab.head_to("feature-a");
            }
            fs::write(lab.repo.join("same.txt"), "edited meanwhile").unwrap();
            let source = tree(&lab.repo);
            assert_eq!(lab.peers_see(), "active", "{label}");
            match entry {
                Entry::Retry => assert_eq!(lab.retry(&tx).unwrap_err().code, "conflict_changed"),
                Entry::Restart => lab.restart().await,
                Entry::Connect => {
                    let _ = super::super::recover::continue_waiting(&lab.state, &lab.id);
                }
            }
            assert_eq!(tree(&lab.repo), source, "{label}");
            let j = lab.only_journal();
            assert_eq!(j.phase, Phase::RecoveryRequired, "{label}");
            assert!(!j.waiting(), "{label}");
            assert!(j.message.unwrap().contains("same.txt"), "{label}");
            for _ in 0..2 {
                assert_eq!(lab.peers_see(), "blocked", "{label}");
                lab.enter(Entry::Connect).await;
                assert_eq!(tree(&lab.repo), source, "{label}");
            }
            if lab.resolve(&tx, Action::KeepA).is_err() {
                lab.resolve(&tx, Action::KeepA).unwrap();
            }
            let text = fs::read_to_string(lab.repo.join("same.txt")).unwrap();
            assert_eq!(text, "edited meanwhile", "{label}");
            lab.assert_resolved(Action::KeepA, &label);
        }
    }
}

/// 處理方式沒做完、切換回去時倉庫已被更換：不重啟，三個入口都一項不寫並回一般衝突，不說成等待切換。
#[tokio::test]
async fn an_unfinished_resolution_reports_a_conflict_when_the_repository_is_replaced() {
    // stop() 對 Restore 與非 Restore 有不同進度合併分支；四種處理方式與三種入口輪流搭配並覆蓋兩種分支。
    for (action, entry) in [
        (Action::Retry, Entry::Restart),
        (Action::ApplyB, Entry::Retry),
        (Action::KeepA, Entry::Connect),
        (Action::KeepA, Entry::Restart),
        (Action::Restore, Entry::Retry),
        (Action::Restore, Entry::Connect),
    ] {
        let label = format!("{action:?} {entry:?}");
        let lab = Lab::new();
        let tx = lab.conflicted(action);
        lab.on("OldMoved", POINT_ELSEWHERE);
        lab.resolve(&tx, action).unwrap_err();
        assert!(lab.only_journal().waiting(), "{label}");
        lab.shell(&replacements()[0].1);
        let source = tree(&lab.repo);
        match entry {
            Entry::Retry => {
                let error = lab.retry(&tx).unwrap_err();
                assert_eq!(error.code, "conflict_changed", "{label}");
            }
            _ => lab.enter(entry).await,
        }
        assert_eq!(tree(&lab.repo), source, "{label}");
        let j = lab.only_journal();
        assert_eq!(j.phase, Phase::RecoveryRequired, "{label}");
        assert!(!j.waiting(), "{label}");
        assert!(j.message.unwrap().contains("已被更换"), "{label}");
        assert_eq!(lab.row().state, "blocked", "{label}");
    }
}

/// 結果已寫完、只差記帳時不需要來源在那個分支上；「重试」、對方連線與重啟都能補做。
#[tokio::test]
async fn recording_a_finished_resolution_does_not_need_the_branch() {
    for (action, entry) in [
        (Action::Retry, Entry::Retry),
        (Action::Retry, Entry::Connect),
        (Action::KeepA, Entry::Restart),
        (Action::KeepA, Entry::Retry),
    ] {
        let lab = Lab::new();
        let tx = lab.conflicted(action);
        lab.sql(
            "CREATE TRIGGER reject BEFORE UPDATE ON pool_transactions
             WHEN NEW.state IN ('synced','resolved') BEGIN SELECT RAISE(ABORT, 'full'); END;",
        );
        lab.resolve(&tx, action).unwrap_err();
        assert!(lab.only_journal().finished());
        assert_eq!(lab.row().state, "blocked");
        lab.head_to("main");
        let source = tree(&lab.repo);
        lab.sql("DROP TRIGGER reject;");
        match entry {
            Entry::Retry => drop(lab.retry(&tx).unwrap()),
            _ => lab.enter(entry).await,
        }
        assert_eq!(tree(&lab.repo), source);
        lab.assert_resolved(action, "補記");
    }
}

/// 解除封鎖之後要再推送一次清單：在移除標記之前產生的那一份仍寫著封鎖，不補送的話對方會一直看到封鎖。
#[test]
fn lifting_the_block_announces_the_list_again() {
    let lab = Lab::new();
    lab.conflicted(Action::KeepA);
    assert!(super::super::recover::has_block_marker(&lab.paths));
    let sent = super::super::reverse::catalog_generation(&lab.state);
    super::super::recover::lift_and_announce(&lab.state, &lab.paths).unwrap();
    assert!(!super::super::recover::has_block_marker(&lab.paths));
    assert!(super::super::reverse::catalog_generation(&lab.state) > sent);
}

/// 快照已推進引用、還沒記下結果就中斷：之後只補記錄，不重新掃描，也不需要在那個分支上。
#[tokio::test]
async fn a_moved_reference_only_needs_recording() {
    for (branch, entry) in [
        ("feature-a", Entry::Restart),
        ("main", Entry::Restart),
        ("main", Entry::Retry),
        ("main", Entry::Connect),
    ] {
        let lab = Lab::new();
        let tx = lab.conflicted(Action::KeepA);
        super::super::history::INTERRUPT.with(|p| p.set("published"));
        let result = lab.resolve(&tx, Action::KeepA);
        super::super::history::INTERRUPT.with(|p| p.set(""));
        result.unwrap_err();
        let tip = lab.tip("feature-a");
        assert_ne!(tip.as_ref(), Some(&lab.only_journal().new));
        lab.head_to(branch);
        let source = tree(&lab.repo);
        lab.enter(entry).await;
        assert_eq!(tree(&lab.repo), source);
        assert_eq!(lab.tip("feature-a"), tip);
        let j = lab.only_journal();
        assert_eq!(j.resolution, Some(Action::KeepA), "{branch} {entry:?}");
        assert_eq!(j.resolved_head, tip);
        assert_eq!(lab.row().state, "active");
    }
}

/// 等待中的詳情：寫明來源目前在哪裡、哪些已寫入與備份位置，不提磁碟上的內容；看清單與詳情都不寫入。
#[test]
fn waiting_details_describe_progress_without_the_current_files() {
    let lab = Lab::new();
    lab.on("AfterItem", POINT_ELSEWHERE);
    let tx = lab.push(&lab.job("feature-a")).unwrap().journal.unwrap().id;
    let detail = || transactions::detail(&lab.state, &lab.id, &tx, true).unwrap();
    let (files_before, kept) = (files(&lab.repo), lab.kept());
    let away = detail();
    assert_eq!(away["branch"], "feature-a");
    assert_eq!(away["source"]["branch"], "main");
    assert_eq!(away["waiting"], true);
    assert!(away["seen"].is_null() && away["unfinished"].is_null());
    assert!(away["reason"]
        .as_str()
        .unwrap()
        .contains("切换回 feature-a"));
    let state = |name: &str| {
        let items = away["items"].as_array().unwrap();
        items.iter().find(|i| i["path"] == name).unwrap()["state"].clone()
    };
    assert_eq!(state("gone.txt"), "applied");
    assert_eq!(state("same.txt"), "pending");
    let backup = PathBuf::from(away["artifactsPath"].as_str().unwrap());
    assert!(backup.join("backup/gone.txt").is_file());

    lab.head_to("feature-a");
    let back = detail();
    assert!(back["seen"].is_string() && back["reason"].is_null());
    assert_eq!(back["source"]["branch"], "feature-a");
    // 切走再切換回去、檔案沒有變化：先前看過的版本仍然有效；人在別的分支時提交則一項都不寫。
    let input = |seen: &serde_json::Value| resolve::Input {
        action: Action::KeepA,
        seen: seen.as_str().map(Into::into),
        theirs: Vec::new(),
    };
    assert_eq!((files(&lab.repo), lab.kept()), (files_before, kept.clone()));
    lab.head_to("main");
    let source = tree(&lab.repo);
    let error = resolve::resolve(&lab.state, &lab.id, &tx, input(&back["seen"])).unwrap_err();
    assert_eq!(error.code, "waiting_branch");
    assert_eq!((tree(&lab.repo), lab.kept()), (source, kept));
    lab.head_to("feature-a");
    resolve::resolve(&lab.state, &lab.id, &tx, input(&back["seen"])).unwrap();
}

/// 一般衝突的「重试」仍要先看過。
#[test]
fn an_ordinary_conflict_still_needs_the_version_seen() {
    let lab = Lab::new();
    lab.on("received", "printf mine > same.txt");
    let tx = lab.push(&lab.job("feature-a")).unwrap().journal.unwrap().id;
    let source = tree(&lab.repo);
    assert_eq!(lab.retry(&tx).unwrap_err().code, "conflict_changed");
    assert_eq!(tree(&lab.repo), source);
}

/// 來源離開原來分支的方式；都回不去，或使用者不打算回去。
const LEFT: [(&str, &str); 4] = [
    (
        "分支刪除",
        "git reset -q --hard && git switch -q main && git branch -q -D feature-a",
    ),
    ("分支改名", "git branch -m feature-a renamed"),
    ("移除 .git", "mv .git ../old-git"),
    ("沒有分支", "git switch -q --detach"),
];
const ABANDONING: [&str; 5] = [
    "abandoned",
    "plan archived",
    "abandon recorded",
    "abandon unblocked",
    "abandon settled",
];

impl Lab {
    fn detail(&self, tx: &str) -> serde_json::Value {
        transactions::detail(&self.state, &self.id, tx, true).unwrap()
    }
    fn abandon_seen(&self, tx: &str, seen: &str) -> Result<serde_json::Value, PoolError> {
        let input = abandon::Input { seen: seen.into() };
        abandon::abandon(&self.state, &self.id, tx, input)
    }
    fn abandon(&self, tx: &str) -> Result<serde_json::Value, PoolError> {
        let seen = self.detail(tx)["abandonSeen"].as_str().unwrap().to_owned();
        self.abandon_seen(tx, &seen)
    }
    fn shell(&self, script: &str) {
        let status = Command::new("sh")
            .args(["-ec", script])
            .current_dir(&self.repo)
            .status()
            .unwrap();
        assert!(status.success(), "{script}");
    }

    /// 停在寫回途中；`planned` 時再停在處理方式的途中。最後照 `left` 離開原來的分支。
    fn left_behind(&self, stop: &str, planned: bool, left: &str) -> String {
        let tx = self.stopped_at(stop);
        if planned {
            self.on("OldMoved", POINT_ELSEWHERE);
            self.resolve(&tx, Action::ApplyB).unwrap_err();
            self.head_to("feature-a");
        }
        self.shell(left);
        tx
    }

    /// 放棄後的紀錄：共享恢復原狀，提交仍在原來的分支，備份還在，B 查得到結果。
    fn assert_abandoned(&self, prior: &str, refs: &str, label: &str) {
        let j = self.only_journal();
        assert_eq!(j.phase, Phase::Abandoned, "{label}");
        assert!(
            j.finished() && j.unblock.is_none() && j.reason.is_none(),
            "{label}"
        );
        assert_eq!(self.row().state, prior, "{label}");
        assert!(
            !super::super::recover::has_block_marker(&self.paths),
            "{label}"
        );
        assert_eq!(self.refs(), refs, "{label}");
        assert_eq!(self.tip("feature-a").as_ref(), Some(&j.new), "{label}");
        let artifacts = Artifacts::new(&self.paths, &j.id);
        assert!(!artifacts.root.join("resolution.json").exists(), "{label}");
        assert!(artifacts.backup("same.txt").is_file(), "{label}");
        let status = self.status(&j.id);
        assert_eq!(status["state"], "resolved", "{label}");
        assert_eq!(status["resolution"], "abandoned", "{label}");
        let message = status["message"].as_str().unwrap();
        assert!(
            message.ends_with("已放弃这次写回，提交仍保留在共享历史中"),
            "{message}"
        );
        let shown = self.detail(&j.id);
        assert_eq!(shown["state"], "abandoned", "{label}");
        assert!(shown["abandonSeen"].is_null() && shown["artifactsExpireAt"].is_u64());
    }
}

/// 原來的分支刪除、改名、移除 `.git`、沒有分支時都能放棄：來源（含 `.git`）與影子分支一個位元組都不動，之後可以
/// 停止共享與重建。
#[tokio::test]
async fn abandoning_leaves_the_source_and_every_reference_untouched() {
    // 四種離開方式、六種停下位置（含是否選過處理方式）與兩種封鎖前狀態輪流搭配；可同步的三種離開方式皆涵蓋 active 以驗證後續 sync。
    for ((name, left), stop, planned, prior) in [
        (LEFT[0], "BeforeStage", false, "active"),
        (LEFT[1], "OldMoved", false, "active"),
        (LEFT[2], "AfterItem", false, "active"),
        (LEFT[3], "applied", false, "paused"),
        (LEFT[0], "BeforeStage", true, "paused"),
        (LEFT[1], "AfterItem", true, "active"),
        (LEFT[2], "OldMoved", false, "paused"),
        (LEFT[3], "AfterItem", true, "active"),
    ] {
        let label = format!("{name} {stop} 選過處理方式 {planned} {prior}");
        let lab = Lab::new();
        let tx = lab.left_behind(stop, planned, left);
        fs::write(lab.paths.state_dir.join("writeback-blocked"), prior).unwrap();
        let (source, refs) = (tree(&lab.repo), lab.refs());
        let applied = lab.row().applied_commit;
        let reply = lab.abandon(&tx).unwrap();
        assert_eq!(reply["state"], "abandoned", "{label}");
        assert_eq!(tree(&lab.repo), source, "{label}");
        assert_eq!(lab.row().applied_commit, applied, "{label}");
        lab.assert_abandoned(prior, &refs, &label);
        lab.restart().await;
        lab.assert_abandoned(prior, &refs, &label);
        assert_eq!(tree(&lab.repo), source, "{label}");
        if prior == "active" && name != "沒有分支" {
            lab.sync();
            assert_eq!(lab.tip("feature-a").unwrap(), lab.only_journal().new);
        }
        shares::delete(&lab.state, &lab.id).unwrap();
    }
}

/// 在每一個寫入點強制結束：決定之後一律補完，重啟幾次結果都相同；不重啟時再按一次或由任一入口補完。
#[test]
fn an_interrupted_abandonment_is_always_completed() {
    // ABANDONING 五個檢查點全跑，並保留關鍵耦合：
    // - abandoned／plan archived 與 planned（計畫檔尚未封存 vs 已封存）；
    // - abandon recorded（資料庫已記 abandoned、封鎖標記仍在）與 B 連線／重試及兩種 prior；
    // - abandon unblocked（lift 為假、unblock 仍在）與 abandon settled（unblock 已清空）各自驗證 active／paused 不被覆寫。
    let cases = [
        (ABANDONING[0], true, "active", "重啟"),
        (ABANDONING[0], false, "paused", "再放棄一次"),
        (ABANDONING[0], true, "paused", "重试"),
        (ABANDONING[1], true, "active", "B 連線"),
        (ABANDONING[1], false, "paused", "重啟"),
        (ABANDONING[2], true, "active", "B 連線"),
        (ABANDONING[2], false, "paused", "重试"),
        (ABANDONING[3], true, "active", "再放棄一次"),
        (ABANDONING[3], false, "paused", "重啟"),
        (ABANDONING[4], true, "active", "再放棄一次"),
        (ABANDONING[4], false, "paused", "重啟"),
    ];
    std::thread::scope(|scope| {
        for chunk in cases.chunks(6) {
            scope.spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                rt.block_on(async {
                    for &(point, planned, prior, again) in chunk {
                        let label = format!("{point} {planned} {prior} {again}");
                        let lab = Lab::new();
                        let tx = lab.left_behind("AfterItem", planned, POINT_ELSEWHERE);
                        fs::write(lab.paths.state_dir.join("writeback-blocked"), prior).unwrap();
                        let (source, refs) = (tree(&lab.repo), lab.refs());
                        lab.on(point, "kill");
                        let mut job = lab.job("feature-a");
                        job.abandon = Some(tx.clone());
                        let status = lab.push_in_child(&job);
                        assert_eq!(status.signal(), Some(libc::SIGKILL), "{label}");
                        assert_eq!(lab.only_journal().phase, Phase::Abandoned, "{label}");
                        let pending = lab.only_journal().unblock.is_some();
                        assert_eq!(pending, point != "abandon settled", "{label}");
                        assert_eq!(lab.detail(&tx)["state"], "abandoned", "{label}");
                        if pending {
                            // 補完之前，停止與重建都先擋下。
                            assert_eq!(
                                shares::delete(&lab.state, &lab.id).unwrap_err().code,
                                "blocked"
                            );
                        }
                        let unblocked = !super::super::recover::has_block_marker(&lab.paths);
                        match again {
                            "再放棄一次" => drop(lab.abandon_seen(&tx, "").unwrap()),
                            "重试" if !unblocked => drop(lab.retry(&tx).unwrap()),
                            "B 連線" if !unblocked => {
                                assert_ne!(lab.peers_see(), "blocked", "{label}");
                                lab.enter(Entry::Connect).await;
                            }
                            _ => (),
                        }
                        for _ in 0..2 {
                            lab.restart().await;
                            lab.assert_abandoned(prior, &refs, &label);
                            assert_eq!(tree(&lab.repo), source, "{label}");
                        }
                    }
                });
            });
        }
    });
}

/// 補完較早的放棄時，不解除後來另一筆事務的封鎖。
#[tokio::test]
async fn completing_an_abandonment_keeps_a_newer_block() {
    let lab = Lab::new();
    let tx = lab.left_behind("received", false, POINT_ELSEWHERE);
    lab.abandon(&tx).unwrap();
    lab.head_to("feature-a");
    lab.sync();
    lab.on("received", POINT_ELSEWHERE);
    let newer = lab.push(&lab.job("feature-a")).unwrap().journal.unwrap();
    assert!(newer.waiting());
    let artifacts = Artifacts::new(&lab.paths, &tx);
    let mut old = Journal::validated(&artifacts, &lab.id, &tx).unwrap();
    old.unblock = Some("active".into());
    old.save(&artifacts).unwrap();
    for _ in 0..2 {
        lab.restart().await;
        assert_eq!(lab.row().state, "blocked");
        assert!(super::super::recover::has_block_marker(&lab.paths));
    }
    let old = Journal::validated(&artifacts, &lab.id, &tx).unwrap();
    assert!(old.unblock.is_none());
}

/// 已寫入的檔案後來又變了：重試與採用 B 的版本都會蓋掉它，說明原因並指出還能選哪兩種；那兩種都做得完。
#[test]
fn a_refused_retry_names_the_choices_that_still_work() {
    for left in [Action::KeepA, Action::Restore] {
        let lab = Lab::new();
        let tx = lab.stopped_at("applied");
        fs::write(lab.repo.join("same.txt"), "edited meanwhile").unwrap();
        assert_eq!(lab.retry(&tx).unwrap_err().code, "conflict_changed");
        let message = lab.only_journal().message.unwrap();
        assert!(
            message.contains("same.txt，未继续写回。请查看后选择处理方式"),
            "{message}"
        );
        let source = tree(&lab.repo);
        for refused in [Action::Retry, Action::ApplyB] {
            let error = lab.resolve(&tx, refused).unwrap_err();
            assert_eq!(error.code, "file_changed");
            for part in ["same.txt", "“保留本机的版本”", "“撤销这次推送”"] {
                assert!(error.message.contains(part), "{}", error.message);
            }
            assert_eq!(tree(&lab.repo), source);
        }
        lab.resolve(&tx, left).unwrap();
        let text = fs::read_to_string(lab.repo.join("same.txt")).unwrap();
        assert_eq!(text, "edited meanwhile");
        lab.assert_resolved(left, "不能重試之後");
    }
}

/// 拒絕說明裡的中文路徑照原樣顯示，控制字元轉成看得見的寫法。
#[test]
fn refusals_show_readable_paths() {
    for mode in ["120000", "160000", "040000"] {
        let message = parse_mode(mode, "文档/说明.md").unwrap_err().message;
        assert!(message.ends_with("：文档/说明.md"), "{message}");
        let message = parse_mode(mode, "文档/换\n行").unwrap_err().message;
        assert!(message.ends_with("：文档/换\\x0A行"), "{message}");
    }
}

/// 只有確定來源不在那個分支上才能放棄；看不出來時只說明原因，看過之後又變化的要重新查看。
#[test]
fn abandoning_needs_a_source_that_certainly_left() {
    let lab = Lab::new();
    let tx = lab.stopped_at("AfterItem");
    let (refs, kept) = (lab.refs(), lab.kept());
    let refuse = |seen: &str, code: &str| {
        let source = tree(&lab.repo);
        assert_eq!(lab.abandon_seen(&tx, seen).unwrap_err().code, code);
        assert_eq!((tree(&lab.repo), lab.refs()), (source, refs.clone()));
        assert_eq!(lab.kept(), kept);
        assert_eq!(lab.row().state, "blocked");
    };
    assert!(lab.detail(&tx)["abandonSeen"].is_null());
    refuse("", "source_in_branch");
    lab.head_to("main");
    let seen = lab.detail(&tx)["abandonSeen"].as_str().unwrap().to_owned();
    // 不是管理者看到的詳情與這裡相同，權限在接口擋下；換了分支要重新查看。
    lab.head_to("elsewhere");
    refuse(&seen, "conflict_changed");
    lab.head_to("feature-a");
    refuse(&seen, "source_in_branch");
    let head = lab.repo.join(".git/HEAD");
    fs::write(&head, "broken").unwrap();
    let broken = lab.detail(&tx);
    assert!(broken["abandonSeen"].is_null() && broken["reason"].is_string());
    refuse(&seen, "branch_unavailable");
    fs::write(&head, "ref: refs/heads/main\n").unwrap();
    lab.abandon_seen(&tx, &seen).unwrap();
    // 放棄之後不能再選處理方式；重複送出仍是同一個結果。
    lab.head_to("feature-a");
    assert_eq!(lab.retry(&tx).unwrap_err().code, "conflict_changed");
    assert_eq!(lab.abandon_seen(&tx, "").unwrap()["state"], "abandoned");
    lab.assert_abandoned("active", &refs, "重複放棄");
}

/// 共享的資料夾不見或已是另一個目錄時可以放棄；之後照「找不到資料夾」處理，也可以停止共享。讀不到不算。
#[test]
fn abandoning_is_possible_when_the_folder_is_gone() {
    for replaced in [false, true] {
        let lab = Lab::new();
        let tx = lab.stopped_at("OldMoved");
        let refs = lab.refs();
        let away = lab.base.join("unmounted");
        fs::rename(&lab.repo, &away).unwrap();
        if replaced {
            fs::create_dir(&lab.repo).unwrap();
        }
        let shown = lab.detail(&tx);
        assert_eq!(shown["reason"], "找不到共享的文件夹，可能尚未挂载");
        assert!(shown["leftovers"].is_null());
        assert_eq!(
            lab.abandon(&tx).unwrap()["leftovers"],
            serde_json::Value::Null
        );
        lab.assert_abandoned("active", &refs, "資料夾不在");
        let error = shares::snapshot_share_inner(&lab.state, &lab.id, Limits::default());
        assert_eq!(error.unwrap_err().code, "missing");
        assert_eq!(lab.row().state, "missing");
        shares::delete(&lab.state, &lab.id).unwrap();
    }
    // 上層目錄變成檔案：開啟會失敗，但不是「不存在」，不能當成已離開。
    let lab = Lab::with(|_, repo| repo.join("sub"));
    let tx = lab.stopped_at("received");
    fs::rename(lab.repo.join("sub"), lab.repo.join("moved")).unwrap();
    fs::remove_dir_all(&lab.repo).unwrap();
    fs::write(&lab.repo, "file").unwrap();
    assert!(lab.detail(&tx)["abandonSeen"].is_null());
    let error = lab.abandon_seen(&tx, "").unwrap_err();
    assert_eq!(error.code, "folder_unreadable");
    assert_eq!(lab.row().state, "blocked");
}

/// 引用已推進的處理方式只差記帳：先補完，不能放棄。
#[test]
fn a_published_resolution_is_completed_instead_of_abandoned() {
    let lab = Lab::new();
    let tx = lab.conflicted(Action::KeepA);
    super::super::history::INTERRUPT.with(|p| p.set("published"));
    let result = lab.resolve(&tx, Action::KeepA);
    super::super::history::INTERRUPT.with(|p| p.set(""));
    result.unwrap_err();
    lab.head_to("main");
    assert!(lab.detail(&tx)["abandonSeen"].is_null());
    assert_eq!(
        lab.abandon_seen(&tx, "").unwrap_err().code,
        "conflict_changed"
    );
    lab.assert_resolved(Action::KeepA, "引用已推進");
}

/// 同名分支重新出現：第一次同步接在保留的提交後面，內容以來源為準。
#[test]
fn a_recreated_branch_continues_from_the_kept_commit() {
    let lab = Lab::new();
    let tx = lab.left_behind("received", false, LEFT[0].1);
    lab.abandon(&tx).unwrap();
    let kept = lab.only_journal().new;
    lab.sync();
    let main = lab.push(&lab.job("main")).unwrap();
    assert_eq!(
        main.journal.unwrap().phase,
        Phase::Synced,
        "{}",
        main.output
    );
    lab.git(&["commit", "-qam", "from b on main"]);
    lab.git(&["switch", "-q", "-c", "feature-a"]);
    fs::write(lab.repo.join("own.txt"), "again").unwrap();
    lab.sync();
    let tip = lab.tip("feature-a").unwrap();
    assert_ne!(tip, kept);
    assert!(transactions::ancestor(&lab.paths, &kept, &tip));
    let pushed = lab.push(&lab.job("feature-a")).unwrap();
    assert_eq!(
        pushed.journal.unwrap().phase,
        Phase::Synced,
        "{}",
        pushed.output
    );
    shares::rebuild(&lab.state, &lab.id, Limits::default()).unwrap();
    assert_eq!(lab.row().state, "active");
}

/// 留在現場的暫存檔逐一列出：原本的路徑、是移開的原內容還是尚未放上的新內容、原位置有沒有檔案。
#[test]
fn leftovers_say_where_every_moved_file_belongs() {
    let expected = |lab: &Lab| {
        let mut names: Vec<_> = files(&lab.repo).into_keys().collect();
        names.retain(|name| name.contains(".tap-pool-"));
        names
    };
    let listed = |value: &serde_json::Value| {
        let rows = value["leftovers"].as_array().unwrap().clone();
        let mut names: Vec<_> = rows
            .iter()
            .map(|row| row["file"].as_str().unwrap().to_owned())
            .collect();
        names.sort();
        (rows, names)
    };
    for planned in [false, true] {
        let lab = Lab::new();
        let tx = lab.left_behind("OldMoved", planned, POINT_ELSEWHERE);
        let before = listed(&lab.detail(&tx));
        assert!(!before.1.is_empty());
        assert_eq!(before.1, expected(&lab));
        let moved = before
            .0
            .iter()
            .find(|row| row["kind"] == "original")
            .unwrap();
        assert_eq!(moved["path"], "gone.txt");
        assert_eq!(moved["occupied"], false);
        // 使用者自己放回檔案之後，原位置有檔案；放棄後仍列得出來。
        fs::write(lab.repo.join("gone.txt"), "restored").unwrap();
        let after = listed(&lab.abandon(&tx).unwrap());
        assert_eq!(after.1, before.1);
        assert!(after
            .0
            .iter()
            .any(|row| row["path"] == "gone.txt" && row["occupied"] == true));
        assert_eq!(listed(&lab.detail(&tx)).1, before.1);
    }
    // 只改一個檔、停在發布之前：新內容已備妥，原檔還在原位。
    let lab = Lab::new();
    let (work, _) = lab.work("feature-a");
    lab.at_dir(&work, &["reset", "-q", "--hard", "HEAD~1"]);
    fs::write(work.join("same.txt"), "only this").unwrap();
    lab.at_dir(&work, &["commit", "-qam", "one file"]);
    let new = lab.at_dir(&work, &["rev-parse", "HEAD"]);
    lab.on("BeforeReplace", POINT_ELSEWHERE);
    let job = lab.job_of(work, new, "feature-a");
    let tx = lab.push(&job).unwrap().journal.unwrap().id;
    let (rows, names) = listed(&lab.detail(&tx));
    assert_eq!(names, expected(&lab));
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["path"], "same.txt");
    assert_eq!(rows[0]["kind"], "incoming");
    assert_eq!(rows[0]["occupied"], true);
}
