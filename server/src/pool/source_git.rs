//! 在 A 的頁面查看、切換被共享資料夾的本地分支。
//!
//! 核心池只有這裡會改來源倉庫的 HEAD，而且一定是使用者在本機頁面明確要求的。檢查與切換都在快照、寫回用的
//! 同一把目錄鎖裡完成，不會與它們交錯；不自動暫存，也不強制切換。
use super::{
    branch, local_name,
    receive::{receive_lock, ReceiveLock},
    recover,
    shadow::{acquire_existing_folder_lock, maybe_schedule_repack, FolderLockGuard, SharePaths},
    shares::{self, ShareRecord},
    snapshot, Limits, PoolError,
};
use crate::{
    git::{
        cmd::{self, GitError, Kind, Opts, Repo},
        refs, write,
    },
    AppState,
};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// 等快照或寫回讓出鎖的上限。使用者正看著頁面，逾時就說明原因，不照其他操作等 30 秒。
const LOCK_WAIT: Duration = Duration::from_secs(3);
/// 會被覆蓋的檔案最多列出幾個。
const LISTED: usize = 20;

#[derive(Deserialize)]
pub(super) struct Checkout {
    branch: String,
    /// 使用者已確認會影響正在這個資料夾執行的會話。
    #[serde(default)]
    confirm: bool,
}

/// 目前分支與本地分支；在別的工作樹簽出的分支帶 `worktree`。
pub(super) fn branches(state: &AppState, id: &str) -> Result<Value, PoolError> {
    let share = load(state, id)?;
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    let (_, repo) = open(state, &share, &paths)?;
    let found = wait(refs::list(&repo)).map_err(failed)?;
    Ok(json!({"current": found.current, "head": found.head, "local": found.local}))
}

pub(super) fn checkout(
    state: &AppState,
    id: &str,
    input: &Checkout,
    limits: Limits,
) -> Result<Value, PoolError> {
    load(state, id)?;
    let paths = SharePaths::for_share(&shares::data_dir(&state.store)?, id);
    let (_folder, _receive) = locks(id, &paths, LOCK_WAIT)?;
    let share = load(state, id)?;

    // 上次中斷的寫回可能把自己的 `index.lock` 留在來源；兩把鎖都在手上時才能清。
    recover::clean_source_locks(&paths);
    writeback_done(state, &share, &paths, &input.branch)?;

    let (seen, repo) = open(state, &share, &paths)?;
    let _exclusive = wait(async {
        tokio::time::timeout(LOCK_WAIT, repo.exclusive())
            .await
            .map_err(|_| git_busy())
    })?;
    no_operation(&seen, &repo)?;

    let found = wait(refs::list(&repo)).map_err(failed)?;
    let target = found
        .local
        .iter()
        .find(|branch| branch.name == input.branch)
        .ok_or_else(|| {
            PoolError::conflict(
                "branch_missing",
                format!("本机没有名为「{}」的分支", input.branch),
            )
        })?;
    if target.current {
        return Ok(json!({
            "branch": target.name,
            "changed": false,
            "message": format!("本机已在 {} 分支", target.name),
        }));
    }
    if let Some(worktree) = &target.worktree {
        return Err(PoolError::conflict(
            "branch_in_use",
            format!("{} 已在另一个工作树中签出，无法在此切换", target.name),
        )
        .with_extra(extra(json!({"worktree": worktree}))));
    }
    clean(&repo)?;
    if !input.confirm {
        no_sessions(state, &repo)?;
    }

    // 先為目前的分支記一次，否則 A 提交後還沒同步的那一段，對方在原分支看不到。失敗不擋切換。
    record(state, &share, &paths, limits);
    // 掃描期間可能又有改動。
    clean(&repo)?;
    let done = wait(write::checkout_held(
        &repo,
        &write::CheckoutRequest {
            branch: target.name.clone(),
            remote: false,
            autostash: false,
        },
        true,
    ));
    // 切換失敗也要通知：`post-checkout` 失敗或逾時的時候，HEAD 可能已經換了。
    record(state, &share, &paths, limits);
    state.pool_flows.share_changed(id, "source_changed");
    super::reverse_notify_catalog(state, None);
    done.map_err(failed)?;
    crate::log_info!("已在本机页面切换共享文件夹 {} 的分支", id);
    Ok(json!({
        "branch": target.name,
        "changed": true,
        "message": format!("本机已切换到 {} 分支", target.name),
    }))
}

/// 呼叫端在 `spawn_blocking` 裡：目錄鎖是阻塞式的，git 命令是非同步的。
fn wait<T>(task: impl Future<Output = T>) -> T {
    tokio::runtime::Handle::current().block_on(task)
}

fn extra(value: Value) -> Map<String, Value> {
    match value {
        Value::Object(map) => map,
        _ => Map::new(),
    }
}

fn load(state: &AppState, id: &str) -> Result<ShareRecord, PoolError> {
    if !super::frame::valid_id(id) {
        return Err(PoolError::not_shared());
    }
    shares::load_share(&state.store, id)?.ok_or_else(PoolError::not_shared)
}

/// 目錄鎖與接收鎖一起拿到才算數。推送先持有接收鎖再等目錄鎖，所以拿不到接收鎖時要先放開目錄鎖再試。
fn locks(
    id: &str,
    paths: &SharePaths,
    limit: Duration,
) -> Result<(FolderLockGuard, ReceiveLock), PoolError> {
    let until = Instant::now() + limit;
    loop {
        let left = until.saturating_duration_since(Instant::now());
        let found = acquire_existing_folder_lock(id, paths, left)
            .and_then(|folder| Ok((folder, receive_lock(paths, Duration::ZERO)?)));
        match found {
            Err(error) if error.code == "busy" && Instant::now() < until => {
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(error) if error.code == "busy" => {
                return Err(PoolError::conflict(
                    "busy",
                    "共享文件夹正在同步或写回，请稍后再切换分支",
                ));
            }
            other => return other,
        }
    }
}

fn writeback_done(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
    target: &str,
) -> Result<(), PoolError> {
    if super::rebuild::file(paths).try_exists().unwrap_or(true) {
        return Err(PoolError::conflict(
            "blocked",
            "共享历史尚未重建完成，暂不可切换分支",
        ));
    }
    if share.state != "blocked"
        && !recover::has_block_marker(paths)
        && !recover::has_unhandled_writeback(state, &share.id, paths)
    {
        return Ok(());
    }
    let blocked = |message: String| PoolError::conflict("blocked", message);
    let general = || blocked("本机文件夹有未完成的写回或写回冲突，暂不可切换分支".into());
    let Some(branch) = recover::waiting_branch(state, &share.id, paths) else {
        return Err(general());
    };
    // 只放行切換回去；接著寫回仍由使用者照原本的流程繼續。
    if branch == target {
        return Ok(());
    }
    let seen = branch::observe(Path::new(&share.path), &paths.git_home);
    if seen.is_ok_and(|seen| matches!(&seen.state, branch::State::Branch(now) if *now == branch)) {
        // 已經切換回去、還沒接著寫回：不能再請使用者切換回去。
        return Err(general());
    }
    Err(blocked(format!(
        "写回已暂停，正在等待本机切换回 {branch}，暂不可切换到其他分支"
    ))
    .with_extra(extra(json!({"waiting": branch}))))
}

/// 開啟共享資料夾所在的倉庫；資料夾已經換成另一個目錄時不碰它。
fn open(
    state: &AppState,
    share: &ShareRecord,
    paths: &SharePaths,
) -> Result<(branch::Observation, Repo), PoolError> {
    let root = Path::new(&share.path);
    shares::check_share_boundary(&state.store, root)?;
    snapshot::probe_root_identity(root, Some(share.identity()), &local_name(state)).map_err(
        |error| match error.code {
            "missing" => PoolError::conflict("missing", "找不到共享的文件夹，请先重新关联"),
            _ => error,
        },
    )?;
    let seen = branch::observe(root, &paths.git_home).map_err(|error| match error.code {
        "busy" => git_busy(),
        _ => error,
    })?;
    if matches!(seen.state, branch::State::Local) {
        return Err(PoolError::conflict(
            "no_git",
            "本机文件夹未使用 Git，或找不到原来的 Git 仓库，无法切换分支",
        ));
    }
    let repo = wait(Repo::open(root)).map_err(failed)?;
    Ok((seen, repo))
}

fn no_operation(seen: &branch::Observation, repo: &Repo) -> Result<(), PoolError> {
    let has = |name: &str| repo.git_dir.join(name).try_exists().unwrap_or(true);
    let kind = match crate::git::operation(&repo.git_dir) {
        Some(operation) => operation.kind,
        None if matches!(seen.state, branch::State::Rebase) || has("rebase-merge") => "rebase",
        // `git am` 停在一半，仍在原本的分支上。
        None if has("rebase-apply") => "am",
        None if has("BISECT_LOG") => "bisect",
        None => return Ok(()),
    };
    let name = match kind {
        "rebase" => "变基",
        "merge" => "合并",
        "cherry-pick" => "拣选提交",
        "revert" => "还原提交",
        "am" => "应用补丁",
        _ => "二分查找",
    };
    Err(PoolError::conflict(
        "git_operation",
        format!("本机仓库正在{name}，请先完成或中止后再切换分支"),
    )
    .with_extra(extra(json!({"operation": kind}))))
}

/// 整個倉庫都不能有未提交的改動（切換影響整個工作樹，不只共享的子資料夾）。未追蹤的也算：寫回的新檔在 A 就是
/// 未追蹤，帶到另一個分支會被記成那個分支的改動。被忽略的不算。
fn clean(repo: &Repo) -> Result<(), PoolError> {
    let out = wait(cmd::run(
        &repo.top,
        [
            "status",
            "--porcelain",
            "-z",
            "--untracked-files=all",
            // 改名算成刪除加新增，輸出的每一段才剛好是一個檔案。
            "--no-renames",
        ],
        Opts::read(),
    ))
    .map_err(failed)?;
    let count = out.stdout.split(|b| *b == 0).filter(|s| !s.is_empty());
    match count.count() {
        0 => Ok(()),
        count => Err(PoolError::conflict(
            "dirty",
            format!("本机文件夹有 {count} 个未提交的改动，请先提交或撤销后再切换分支"),
        )
        .with_extra(extra(json!({"count": count})))),
    }
}

/// 正在這個工作樹裡執行的會話；附屬終端算在主會話上。
fn no_sessions(state: &AppState, repo: &Repo) -> Result<(), PoolError> {
    let top = repo.top.canonicalize().map_err(PoolError::internal)?;
    let runtimes = state.sessions.live_runtimes();
    let mut found = BTreeMap::<String, String>::new();
    for runtime in &runtimes {
        let info = runtime.info.lock().unwrap().clone();
        if info.status != "running" {
            continue;
        }
        let pending = runtime.reconnect.lock().unwrap().directory.clone();
        let parent = info.parent.clone();
        let dirs = [state.sessions.work_dir(&info.id).ok().flatten(), pending];
        let parent_dir = parent
            .as_deref()
            .and_then(|id| state.sessions.work_dir(id).ok().flatten());
        if !dirs
            .into_iter()
            .chain([parent_dir])
            .flatten()
            .any(|dir| worktree_of(&dir).as_ref() == Some(&top))
        {
            continue;
        }
        let owner = parent.and_then(|id| state.store.session(&id).ok());
        let owner = owner.unwrap_or(info);
        found.insert(owner.id, owner.title);
    }
    let Some(first) = found.values().next() else {
        return Ok(());
    };
    let count = found.len();
    let message = format!(
        "本机有 {count} 个会话正在此文件夹运行（如「{first}」），切换分支会立即改变它们看到的文件"
    );
    let sessions: Vec<Value> = found
        .iter()
        .map(|(id, title)| json!({"id": id, "title": title}))
        .collect();
    Err(PoolError::conflict("sessions_running", message)
        .with_extra(extra(json!({"count": count, "sessions": sessions}))))
}

/// 目錄屬於哪個工作樹：往上找到的第一個 `.git`。會話自己的 worktree 有自己的 `.git`，就算放在專案底下也不同。
fn worktree_of(dir: &Path) -> Option<PathBuf> {
    let dir = dir.canonicalize().ok()?;
    let top = dir.ancestors().find(|dir| dir.join(".git").exists())?;
    Some(top.to_path_buf())
}

/// 盡力記一次快照：暫停中、超過上限、還沒升級的共享都只是略過，下一次連線時照常同步。
fn record(state: &AppState, share: &ShareRecord, paths: &SharePaths, limits: Limits) {
    if shares::ensure_allows_snapshot(share, "").is_err() {
        return;
    }
    match shares::snapshot_locked(state, share, paths, limits) {
        Ok(outcome) if outcome.changed => {
            maybe_schedule_repack(share.id.clone(), paths.clone());
        }
        Ok(_) => (),
        Err(error) => {
            crate::log_info!(
                "切换分支时未能记录共享文件夹 {} 的快照：{}",
                share.id,
                error.code
            );
        }
    }
}

fn git_busy() -> PoolError {
    PoolError::conflict("busy", "本机仓库正在执行其他 Git 操作，请稍后再切换分支")
}

/// 目標分支會蓋掉的檔案。呼叫前已確認沒有未提交的改動，git 仍說會蓋掉未追蹤的檔案時，就是被忽略的檔案。
fn overwritten(detail: &str) -> Vec<&str> {
    let mut listing = false;
    let mut files = Vec::new();
    for line in detail.lines() {
        match line.strip_prefix('\t') {
            Some(file) if listing => files.push(file),
            Some(_) => (),
            // 被忽略的目錄在目標分支是檔案時是後一句。
            None => {
                listing = line.contains("untracked working tree files would be")
                    || line.contains("would lose untracked files in them");
            }
        }
    }
    files
}

fn failed(error: GitError) -> PoolError {
    let files = overwritten(&error.detail);
    if let Some(first) = files.first() {
        let count = files.len();
        let which = match count {
            1 => format!("「{first}」"),
            _ => format!("「{first}」等 {count} 个文件"),
        };
        return PoolError::conflict(
            "ignored_conflict",
            format!("切换会覆盖本机被忽略的文件{which}，请先移走或改名后再切换分支"),
        )
        .with_extra(extra(json!({
            "count": count,
            "files": files.iter().take(LISTED).collect::<Vec<_>>(),
        })));
    }
    let found = match error.kind {
        Kind::Locked => return git_busy(),
        Kind::Dirty => PoolError::conflict("dirty", "切换会覆盖本机未提交的改动，请先提交或撤销"),
        Kind::CheckedOut => PoolError::conflict(
            "branch_in_use",
            "此分支已在另一个工作树中签出，无法在此切换",
        ),
        _ => PoolError::conflict("checkout_failed", error.message),
    };
    if error.detail.is_empty() {
        return found;
    }
    found.with_extra(extra(json!({"detail": error.detail})))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::pool::{shares::CreateShareInput, writeback::tests::Test};
    use std::{fs, process::Command, sync::Arc};

    fn git(cwd: &Path, args: &[&str]) -> String {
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

    /// 來源在 `one`，另有內容不同的 `two`；`.gitignore` 忽略 `*.log`。
    struct Lab {
        runtime: tokio::runtime::Runtime,
        dir: tempfile::TempDir,
        state: Arc<AppState>,
        paths: SharePaths,
        /// 倉庫的根目錄。
        top: PathBuf,
        id: String,
    }

    impl Lab {
        fn new(sub: &str) -> Self {
            let dir = tempfile::tempdir().unwrap();
            let top = dir.path().canonicalize().unwrap().join("source");
            fs::create_dir_all(top.join("sub")).unwrap();
            fs::write(top.join("sub/a.txt"), "one\n").unwrap();
            fs::write(top.join(".gitignore"), "*.log\n").unwrap();
            git(&top, &["init", "-q", "-b", "one"]);
            git(&top, &["add", "."]);
            git(&top, &["commit", "-qm", "one"]);
            git(&top, &["switch", "-qc", "two"]);
            fs::write(top.join("sub/a.txt"), "two\n").unwrap();
            git(&top, &["commit", "-qam", "two"]);
            git(&top, &["switch", "-q", "one"]);
            let state = AppState::for_test(dir.path());
            let id = shares::create(
                &state,
                CreateShareInput {
                    path: top.join(sub).to_str().unwrap().into(),
                    name: None,
                    excludes: vec![],
                    use_gitignore: true,
                    peers: vec![],
                },
                Limits::default(),
            )
            .unwrap()
            .id;
            let paths = SharePaths::for_share(&shares::data_dir(&state.store).unwrap(), &id);
            let runtime = tokio::runtime::Runtime::new().unwrap();
            Self {
                runtime,
                dir,
                state,
                paths,
                top,
                id,
            }
        }

        fn switch(&self, branch: &str) -> Result<Value, PoolError> {
            let _enter = self.runtime.enter();
            let input = Checkout {
                branch: branch.into(),
                confirm: false,
            };
            checkout(&self.state, &self.id, &input, Limits::default())
        }

        /// 被拒絕，而且來源的分支、內容都沒有變。
        fn refused(&self, code: &str) -> PoolError {
            let before = (
                fs::read(self.top.join(".git/HEAD")).unwrap(),
                git(&self.top, &["status", "--porcelain"]),
            );
            let error = self.switch("two").unwrap_err();
            assert_eq!(error.code, code, "{}", error.message);
            assert_eq!(error.status, axum::http::StatusCode::CONFLICT);
            let after = (
                fs::read(self.top.join(".git/HEAD")).unwrap(),
                git(&self.top, &["status", "--porcelain"]),
            );
            assert_eq!(before, after);
            error
        }

        fn content(&self) -> String {
            fs::read_to_string(self.top.join("sub/a.txt")).unwrap()
        }

        fn tips(&self) -> BTreeMap<String, String> {
            super::super::shadow::references(&self.paths, "refs/heads")
                .unwrap()
                .into_iter()
                .collect()
        }
    }

    #[test]
    fn switching_records_both_branches_and_announces_the_change() {
        let lab = Lab::new("");
        // 提交後還沒有同步就切走。
        fs::write(lab.top.join("late.txt"), "late\n").unwrap();
        git(&lab.top, &["add", "."]);
        git(&lab.top, &["commit", "-qm", "late"]);
        let old = lab.tips();
        let mut events = lab.state.pool_flows.subscribe();

        let done = lab.switch("two").unwrap();
        assert_eq!(
            (&done["branch"], &done["changed"]),
            (&json!("two"), &json!(true))
        );
        assert_eq!(lab.content(), "two\n");
        assert_eq!(git(&lab.top, &["symbolic-ref", "--short", "HEAD"]), "two");
        let tips = lab.tips();
        assert_ne!(
            tips["refs/heads/one"], old["refs/heads/one"],
            "切走前的提交要記下來"
        );
        assert!(tips.contains_key("refs/heads/two"));
        let share = load(&lab.state, &lab.id).unwrap();
        assert_eq!(share.source.branch.as_deref(), Some("two"));
        assert_eq!(share.head.as_ref(), Some(&tips["refs/heads/two"]));
        let event = serde_json::to_value(events.try_recv().unwrap()).unwrap();
        assert_eq!(event, json!({"shareId": lab.id, "state": "source_changed"}));

        // 已在這個分支上：不算錯誤，也不再通知。
        assert_eq!(lab.switch("two").unwrap()["changed"], false);
        assert!(events.try_recv().is_err());
    }

    #[test]
    fn every_uncommitted_change_in_the_repository_counts_except_ignored_files() {
        let lab = Lab::new("sub");
        fs::write(lab.top.join("sub/x.log"), "ignored").unwrap();
        fs::create_dir(lab.top.join("sub/new")).unwrap();
        fs::write(lab.top.join("sub/new/written back.txt"), "new").unwrap();
        fs::write(lab.top.join("sub/new/other"), "new").unwrap();
        // 在共享的子資料夾以外，切換一樣會動到。
        fs::write(lab.top.join(".gitignore"), "*.log\n*.tmp\n").unwrap();
        let error = lab.refused("dirty");
        assert_eq!(error.extra.unwrap()["count"], 3);
        assert!(error.message.contains("3 个"), "{}", error.message);
        fs::remove_dir_all(lab.top.join("sub/new")).unwrap();
        git(&lab.top, &["checkout", "-q", "--", ".gitignore"]);
        lab.switch("two").unwrap();
        assert_eq!(fs::read(lab.top.join("sub/x.log")).unwrap(), b"ignored");
    }

    #[test]
    fn operations_missing_git_and_unavailable_branches_are_refused() {
        let lab = Lab::new("");
        let marker = |name: &str| lab.top.join(".git").join(name);
        let tip = git(&lab.top, &["rev-parse", "HEAD"]);
        for (name, kind) in [
            ("MERGE_HEAD", "merge"),
            ("CHERRY_PICK_HEAD", "cherry-pick"),
            ("BISECT_LOG", "bisect"),
        ] {
            fs::write(marker(name), format!("{tip}\n")).unwrap();
            let error = lab.refused("git_operation");
            assert_eq!(error.extra.unwrap()["operation"], kind);
            fs::remove_file(marker(name)).unwrap();
        }
        for (name, kind) in [("rebase-merge", "rebase"), ("rebase-apply", "rebase")] {
            fs::create_dir(marker(name)).unwrap();
            let error = lab.refused("git_operation");
            assert_eq!(error.extra.unwrap()["operation"], kind);
            fs::remove_dir(marker(name)).unwrap();
        }

        fs::write(marker("index.lock"), "").unwrap();
        lab.refused("busy");
        assert!(marker("index.lock").exists(), "不得刪除別人的鎖");
        fs::remove_file(marker("index.lock")).unwrap();

        assert_eq!(lab.switch("none").unwrap_err().code, "branch_missing");
        assert_eq!(lab.switch("--detach").unwrap_err().code, "branch_missing");
        let other = lab.dir.path().join("other");
        git(
            &lab.top,
            &["worktree", "add", "-q", other.to_str().unwrap(), "two"],
        );
        lab.refused("branch_in_use");
        {
            let _enter = lab.runtime.enter();
            let list = branches(&lab.state, &lab.id).unwrap();
            assert_eq!(list["current"], "one");
            let two = &list["local"].as_array().unwrap()[1];
            assert_eq!(two["name"], "two");
            assert!(two["worktree"].as_str().unwrap().ends_with("other"));
        }

        fs::rename(lab.top.join(".git"), lab.dir.path().join("moved")).unwrap();
        assert_eq!(lab.switch("two").unwrap_err().code, "no_git");
        assert_eq!(lab.content(), "one\n");
    }

    #[test]
    fn ignored_files_are_never_overwritten() {
        let lab = Lab::new("");
        // `two` 追蹤了在 `one` 被忽略的檔案與目錄。
        git(&lab.top, &["switch", "-q", "two"]);
        fs::create_dir(lab.top.join("as-dir.log")).unwrap();
        for name in ["my env.log", "as-dir.log/x", "as-file.log"] {
            fs::write(lab.top.join(name), "tracked").unwrap();
        }
        git(&lab.top, &["add", "-f", "."]);
        git(&lab.top, &["commit", "-qm", "tracked"]);
        git(&lab.top, &["switch", "-q", "one"]);

        let file = lab.top.join("my env.log");
        fs::write(&file, "mine").unwrap();
        let error = lab.refused("ignored_conflict");
        assert!(
            error.message.contains("「my env.log」"),
            "{}",
            error.message
        );
        assert_eq!(
            Value::Object(error.extra.unwrap()),
            json!({"count": 1, "files": ["my env.log"]})
        );
        assert_eq!(fs::read(&file).unwrap(), b"mine");
        fs::remove_file(&file).unwrap();

        // 檔案變成目錄、目錄變成檔案。
        let (dir, plain) = (lab.top.join("as-file.log"), lab.top.join("as-dir.log"));
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("inside"), "mine").unwrap();
        lab.refused("ignored_conflict");
        assert_eq!(fs::read(dir.join("inside")).unwrap(), b"mine");
        fs::write(&plain, "mine").unwrap();
        assert_eq!(lab.refused("ignored_conflict").extra.unwrap()["count"], 2);
        fs::remove_dir_all(&dir).unwrap();
        lab.refused("ignored_conflict");
        assert_eq!(fs::read(&plain).unwrap(), b"mine");
        assert_eq!(lab.content(), "one\n");
        fs::remove_file(&plain).unwrap();
        lab.switch("two").unwrap();
    }

    #[test]
    fn a_snapshot_or_writeback_in_progress_only_delays_the_answer_briefly() {
        let lab = Lab::new("");
        let folder = acquire_existing_folder_lock(&lab.id, &lab.paths, LOCK_WAIT).unwrap();
        let start = Instant::now();
        lab.refused("busy");
        assert!(start.elapsed() < Duration::from_secs(10));
        drop(folder);
        let receiving = receive_lock(&lab.paths, Duration::ZERO).unwrap();
        lab.refused("busy");
        // 很快就讓出來時不必使用者再按一次。
        std::thread::scope(|scope| {
            scope.spawn(move || {
                std::thread::sleep(Duration::from_millis(200));
                drop(receiving);
            });
            lab.switch("two").unwrap();
        });
    }

    #[test]
    fn unfinished_writeback_conflicts_and_rebuilds_are_refused() {
        let t = Test::new();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let _enter = runtime.enter();
        let input = Checkout {
            branch: "two".into(),
            confirm: true,
        };
        let error = checkout(&t.state, &t.share.id, &input, Limits::default()).unwrap_err();
        assert_eq!(error.code, "blocked", "{}", error.message);

        let lab = Lab::new("");
        let set = |state: &str| {
            let conn = lab.state.store.0.lock().unwrap();
            conn.execute("UPDATE pool_shares SET state=?1", [state])
                .unwrap();
        };
        set("blocked");
        lab.refused("blocked");
        // 使用者暫停共享時仍可切換自己的分支，只是不記快照。
        set("paused");
        let old = lab.tips();
        lab.switch("two").unwrap();
        assert_eq!(lab.tips(), old);
        set("active");
        fs::write(super::super::rebuild::file(&lab.paths), "{}").unwrap();
        assert_eq!(lab.switch("one").unwrap_err().code, "blocked");
        assert_eq!(lab.content(), "two\n");
    }
}
