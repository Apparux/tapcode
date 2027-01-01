//! 每個會話一個 git worktree：新建會話時可以在專案底下的 `.tap-code/worktrees/<名稱>` 開一個
//! 自己的工作目錄與分支 `tap/<名稱>`，CLI 在裡面工作，不會和同一個專案的其他會話互相改到；
//! 做完再合併回 base 分支（在主工作目錄執行），或從 base 同步、刪除。
//!
//! 兩個 CLI 都由這裡用 git 建立 worktree（不用 Claude Code 的 `--worktree`）：行為一致，
//! CLI 結束時也不會停在「保留還是刪除 worktree」的詢問上。
//! 所有 git 命令都不經過 shell、路徑前加 `--`、不等任何輸入（GIT_TERMINAL_PROMPT=0、stdin 為空、
//! GIT_EDITOR=true），30 秒沒有結束就停掉。

use crate::storage::{Project, SessionInfo, Store};
use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    io::Read,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{mpsc, Mutex},
    time::{Duration, Instant},
};

mod setup;
pub use setup::{
    apply_worktree_setup, canonical_project_key, commands_hash, detect_candidates, parse_config,
    read_project_config, SetupCandidates, SetupConfig,
};

/// 每個 git 命令最多等多久。
pub const TIMEOUT: Duration = Duration::from_secs(30);
/// worktree 分支的前綴：`tap/<名稱>`。
pub const BRANCH_PREFIX: &str = "tap/";
/// 名稱最多幾個字元。
pub const NAME_LIMIT: usize = 40;
/// 新建會話的表單最多列出幾個分支。
const BRANCH_LIMIT: usize = 200;
/// 錯誤訊息最多帶多少 git 的輸出。
const MESSAGE_LIMIT: usize = 400;

/// 會改動倉庫的操作（建立、合併、同步、刪除）一次只做一個：按兩下、兩台裝置同時按都不會交錯。
static WRITE: Mutex<()> = Mutex::new(());

/// 會話的 worktree（存在會話資料裡）。
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Worktree {
    /// 名稱，也是目錄名：`<專案>/.tap-code/worktrees/<名稱>`。
    pub name: String,
    /// worktree 的根目錄（絕對路徑）。
    pub path: String,
    /// `tap/<名稱>`。
    pub branch: String,
    /// 從哪個分支開出來：合併回去、同步的對象。
    pub base: String,
    /// 建立時 base 的提交。
    pub base_commit: String,
    /// 專案是倉庫裡的子目錄時，它在倉庫裡的位置（例如 `web`）：CLI 在 worktree 裡對應的目錄工作。
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub prefix: String,
    /// 從 Tap-Code 刪掉的時間（毫秒）；之後這個會話就像一般會話，恢復時在專案目錄裡啟動。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub removed_at: Option<u64>,
    /// 建立時已連結共享的依賴路徑。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub linked: Vec<String>,
    /// 建立時已複製的環境檔路徑。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub copied: Vec<String>,
    /// 初始化命令狀態：`untrusted`、`ok` 或 `failed`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup_state: Option<String>,
    /// 初始化命令失敗原因。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup_error: Option<String>,
}

impl Worktree {
    /// CLI 的工作目錄。
    pub fn dir(&self) -> PathBuf {
        if self.prefix.is_empty() {
            PathBuf::from(&self.path)
        } else {
            Path::new(&self.path).join(&self.prefix)
        }
    }

    /// 還沒從 Tap-Code 刪掉。
    pub fn live(&self) -> bool {
        self.removed_at.is_none()
    }

    /// 目錄還在（worktree 的根目錄有 git 寫的 `.git` 檔）。
    pub fn exists(&self) -> bool {
        Path::new(&self.path).join(".git").is_file()
    }

    fn heads(&self) -> (String, String) {
        (heads(&self.branch), heads(&self.base))
    }
}

/// 新建會話時要求的 worktree。
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub name: String,
    /// 從哪個本地分支開出來；省略時用主工作目錄目前的分支。
    #[serde(default)]
    pub base: Option<String>,
}

/// CLI 在哪個目錄啟動：worktree（刪掉了也一樣，對話紀錄依當時的目錄存放），否則是專案目錄。
/// 讀對話紀錄、縮短紀錄裡的路徑用。
pub fn cli_dir(info: &SessionInfo, projects: &[Project]) -> Option<String> {
    if let Some(directory) = &info.directory {
        return Some(directory.clone());
    }
    match &info.worktree {
        Some(worktree) => Some(worktree.dir().to_string_lossy().into_owned()),
        None => projects
            .iter()
            .find(|project| project.id == info.project_id)
            .map(|project| project.path.clone()),
    }
}

/// `cwd` 是不是這個專案的目錄，或專案底下某個 worktree 裡的目錄（歷史對話歸到原本的專案）。
/// Windows 路徑（含 `\\?\` 前綴、正反斜線與磁碟代號大小寫差異，例如 Antigravity URI 轉出的 `c:\…` 對 `C:\…`）
/// 統一依 `winpath::comparison_key` 比對；POSIX 路徑維持區分大小寫。
pub fn within(project: &str, cwd: &str) -> bool {
    if cfg!(windows) || (crate::winpath::is_absolute(project) && crate::winpath::is_absolute(cwd)) {
        let project_key = crate::winpath::comparison_key(project);
        let project_key = project_key.trim_end_matches('/');
        let cwd_key = crate::winpath::comparison_key(cwd);
        let cwd_key = cwd_key.trim_end_matches('/');
        if project_key.is_empty() {
            return false;
        }
        return cwd_key == project_key
            || cwd_key
                .strip_prefix(project_key)
                .and_then(|rest| rest.strip_prefix("/.tap-code/worktrees/"))
                .is_some_and(|rest| !rest.is_empty());
    }
    let project = project.trim_end_matches('/');
    let cwd = cwd.trim_end_matches('/');
    !project.is_empty()
        && (cwd == project
            || cwd
                .strip_prefix(project)
                .and_then(|rest| rest.strip_prefix("/.tap-code/worktrees/"))
                .is_some_and(|rest| !rest.is_empty()))
}

fn exact_project_match(project: &str, cwd: &str) -> bool {
    if cfg!(windows) || (crate::winpath::is_absolute(project) && crate::winpath::is_absolute(cwd)) {
        let p = crate::winpath::comparison_key(project);
        let c = crate::winpath::comparison_key(cwd);
        let p = p.trim_end_matches('/');
        !p.is_empty() && p == c.trim_end_matches('/')
    } else {
        project == cwd
    }
}

/// `cwd` 屬於哪個專案：路徑完全相同的優先，其次是在它的 worktree 裡。
pub fn owner<'a>(projects: &'a [Project], cwd: &str) -> Option<&'a Project> {
    projects
        .iter()
        .find(|project| exact_project_match(&project.path, cwd))
        .or_else(|| projects.iter().find(|project| within(&project.path, cwd)))
}

/// 名稱：1–40 個英文字母、數字、`.`、`_`、`-`，以字母或數字開頭；分支名稱再交給 `git check-ref-format`。
pub fn validate_name(name: &str) -> Result<()> {
    let valid = !name.is_empty()
        && name.len() <= NAME_LIMIT
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        && name.starts_with(|c: char| c.is_ascii_alphanumeric())
        && !name.ends_with('.')
        && !name.ends_with(".lock")
        && !name.contains("..");
    if !valid {
        bail!("名称只能用英文字母、数字和 . _ -，以字母或数字开头，最多 {NAME_LIMIT} 个字符");
    }
    Ok(())
}

pub fn branch_name(name: &str) -> String {
    format!("{BRANCH_PREFIX}{name}")
}

fn heads(branch: &str) -> String {
    format!("refs/heads/{branch}")
}

/// git 執行的結果。
#[derive(Debug)]
pub(crate) struct Output {
    pub ok: bool,
    pub stdout: String,
    pub stderr: String,
}

/// 組出一次 git 命令（不經過 shell）：不等任何輸入、訊息用英文（好判斷），不分頁、不上色。
pub(crate) fn command(dir: &Path, args: &[&str]) -> Command {
    let mut command = Command::new("git");
    command
        .arg("-C")
        .arg(dir)
        .args(["-c", "core.quotepath=off", "-c", "color.ui=never"])
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_EDITOR", "true")
        .env("GIT_MERGE_AUTOEDIT", "no")
        .env("GIT_PAGER", "cat")
        .env("LC_ALL", "C.UTF-8")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

/// 執行一次 git，最多等 30 秒；超過就停掉它。結束碼不是 0 不算錯誤（由呼叫端看 `ok`）。
pub(crate) fn run(dir: &Path, args: &[&str]) -> Result<Output> {
    let mut child = command(dir, args).spawn().context("无法执行 git")?;
    // 標準輸出與錯誤另外讀，輸出很多時 git 不會卡在寫不出去；讀完的結果從通道送回來。
    let (sender, receiver) = mpsc::channel::<(bool, Vec<u8>)>();
    let pipes: [(bool, Option<Box<dyn Read + Send>>); 2] = [
        (
            false,
            child
                .stdout
                .take()
                .map(|pipe| Box::new(pipe) as Box<dyn Read + Send>),
        ),
        (
            true,
            child
                .stderr
                .take()
                .map(|pipe| Box::new(pipe) as Box<dyn Read + Send>),
        ),
    ];
    for (error, pipe) in pipes {
        let Some(mut pipe) = pipe else { continue };
        let sender = sender.clone();
        std::thread::spawn(move || {
            let mut buffer = Vec::new();
            let _ = pipe.read_to_end(&mut buffer);
            let _ = sender.send((error, buffer));
        });
    }
    drop(sender);
    let deadline = Instant::now() + TIMEOUT;
    let mut pause = Duration::from_millis(1);
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!(
                "git {} 超过 30 秒没有结束，已经停止",
                args.first().unwrap_or(&"")
            );
        }
        std::thread::sleep(pause);
        pause = (pause * 2).min(Duration::from_millis(25));
    };
    let (mut stdout, mut stderr) = (Vec::new(), Vec::new());
    // git 結束後管線就關了；萬一被它的子程序（hook）握著，最多再等到期限。
    for _ in 0..2 {
        let wait = deadline
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(200));
        match receiver.recv_timeout(wait) {
            Ok((true, buffer)) => stderr = buffer,
            Ok((false, buffer)) => stdout = buffer,
            Err(_) => break,
        }
    }
    Ok(Output {
        ok: status.success(),
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
    })
}

/// 執行 git，失敗時以 git 的訊息當錯誤；成功傳回標準輸出。
pub(crate) fn git(dir: &Path, args: &[&str]) -> Result<String> {
    let output = run(dir, args)?;
    if !output.ok {
        bail!("{}", brief(&output));
    }
    Ok(output.stdout)
}

/// git 失敗時給人看的那一段：標準錯誤（沒有時用標準輸出），去掉空行，太長就截斷。
fn brief(output: &Output) -> String {
    let text = if output.stderr.trim().is_empty() {
        &output.stdout
    } else {
        &output.stderr
    };
    let joined = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let mut clipped: String = joined.chars().take(MESSAGE_LIMIT).collect();
    if clipped.len() < joined.len() {
        clipped.push('…');
    }
    if clipped.is_empty() {
        "git 没有说明原因".into()
    } else {
        clipped
    }
}

/// 以 -z 分隔的路徑清單。
fn paths(raw: &str) -> Vec<String> {
    raw.split('\0')
        .filter(|path| !path.is_empty())
        .map(String::from)
        .collect()
}

/// 用 git 檢查分支名稱（`git check-ref-format --branch`），不接受會被展開的寫法（例如 `@{-1}`）。
fn check_branch(dir: &Path, branch: &str) -> Result<()> {
    let output = run(dir, &["check-ref-format", "--branch", branch])?;
    if !output.ok || output.stdout.trim() != branch {
        bail!("「{branch}」不能当作分支名称");
    }
    Ok(())
}

/// 目前所在的分支；不在任何分支上（detached HEAD）時是 `None`。
fn current_branch(dir: &Path) -> Result<Option<String>> {
    let output = run(dir, &["symbolic-ref", "--quiet", "--short", "HEAD"])?;
    Ok(output
        .ok
        .then(|| output.stdout.trim().to_string())
        .filter(|branch| !branch.is_empty()))
}

fn ref_exists(dir: &Path, reference: &str) -> bool {
    run(dir, &["rev-parse", "--verify", "--quiet", reference]).is_ok_and(|output| output.ok)
}

/// 沒提交的改動（含還沒加入的新檔）涉及的檔案，路徑相對倉庫根目錄；改名的新舊路徑都算。
fn dirty(dir: &Path) -> Result<Vec<String>> {
    let raw = git(
        dir,
        &[
            "status",
            "--porcelain=v1",
            "-z",
            "--untracked-files=all",
            "--ignore-submodules=none",
        ],
    )?;
    Ok(parse_porcelain(&raw))
}

/// `git status --porcelain=v1 -z`：每筆是「XY 路徑」，改名與複製的下一欄是原路徑。
fn parse_porcelain(raw: &str) -> Vec<String> {
    let mut files = Vec::new();
    let mut fields = raw.split('\0');
    while let Some(entry) = fields.next() {
        if entry.len() < 4 {
            continue;
        }
        let (code, path) = entry.split_at(3);
        files.push(path.to_string());
        if code.contains('R') || code.contains('C') {
            if let Some(original) = fields.next().filter(|path| !path.is_empty()) {
                files.push(original.to_string());
            }
        }
    }
    files
}

/// 還沒解決的衝突檔案。
fn conflicts(dir: &Path) -> Vec<String> {
    git(dir, &["diff", "--name-only", "--diff-filter=U", "-z"])
        .map(|raw| paths(&raw))
        .unwrap_or_default()
}

/// 停在合併、變基、cherry-pick 或 revert 的中途時是哪一種。
fn pending(dir: &Path) -> Option<&'static str> {
    [
        ("MERGE_HEAD", "合并"),
        ("rebase-merge", "变基"),
        ("rebase-apply", "变基"),
        ("CHERRY_PICK_HEAD", "cherry-pick"),
        ("REVERT_HEAD", "revert"),
    ]
    .into_iter()
    .find(|(name, _)| {
        git(dir, &["rev-parse", "--git-path", name])
            .is_ok_and(|path| dir.join(path.trim()).exists())
    })
    .map(|(_, label)| label)
}

/// 暫存區有沒有東西（和 HEAD 不同）。
fn staged(dir: &Path) -> bool {
    run(dir, &["diff", "--cached", "--quiet"]).is_ok_and(|output| !output.ok)
}

fn count(dir: &Path, range: &str) -> Option<u32> {
    git(dir, &["rev-list", "--count", range])
        .ok()?
        .trim()
        .parse()
        .ok()
}

/// 分支的改動是不是都已經在 base 裡：合併過（分支是 base 的祖先），或壓縮合併過
/// （把分支併進 base 不會再改變任何檔案）。
fn merged(dir: &Path, branch: &str, base: &str) -> bool {
    if run(dir, &["merge-base", "--is-ancestor", branch, base]).is_ok_and(|output| output.ok) {
        return true;
    }
    let Ok(tree) = git(dir, &["merge-tree", "--write-tree", base, branch]) else {
        return false;
    };
    let Ok(base_tree) = git(dir, &["rev-parse", &format!("{base}^{{tree}}")]) else {
        return false;
    };
    tree.lines().next().map(str::trim) == Some(base_tree.trim())
}

/// `<專案>/.tap-code/`：沒有就建立，裡面放一個只有 `*` 的 .gitignore（和上傳檔案共用），
/// 整個資料夾不會出現在主倉庫的 git 狀態裡。是連結時拒絕，不會寫到專案外面。
fn tap_dir(project: &Path) -> Result<PathBuf> {
    let root = project.join(".tap-code");
    let worktrees = root.join("worktrees");
    for path in [&root, &worktrees] {
        if path
            .symlink_metadata()
            .is_ok_and(|metadata| !metadata.is_dir())
        {
            bail!(
                "{} 不是文件夹（可能是链接），无法在里面建立 worktree",
                path.display()
            );
        }
    }
    std::fs::create_dir_all(&worktrees).context("无法在项目里建立 .tap-code/worktrees")?;
    let ignore = root.join(".gitignore");
    if !ignore.exists() {
        std::fs::write(
            &ignore,
            "# Tap-Code 的上传文件与 worktree，不进版本控制\n*\n",
        )?;
    }
    Ok(worktrees)
}

/// 新建會話的表單要的倉庫資訊：是不是倉庫、有沒有提交、目前的分支，以及可以當 base 的本地分支
/// （最近有提交的在前；已經在別的 worktree 裡打開的分支不列：合併回去時主工作目錄切不過去）。
#[derive(Serialize, Default, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Bases {
    pub repo: bool,
    pub commits: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    pub branches: Vec<String>,
}

pub fn bases(project: &Path) -> Bases {
    let inside = git(project, &["rev-parse", "--is-inside-work-tree"]);
    if !inside.is_ok_and(|inside| inside.trim() == "true") {
        return Bases::default();
    }
    let branch = current_branch(project).ok().flatten();
    let commits = ref_exists(project, "HEAD^{commit}");
    let top = git(project, &["rev-parse", "--show-toplevel"]).unwrap_or_default();
    let elsewhere = checked_out_elsewhere(project, top.trim());
    let branches = git(
        project,
        &[
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname:short)",
            "refs/heads/",
        ],
    )
    .unwrap_or_default()
    .lines()
    .map(str::trim)
    .filter(|name| !name.is_empty() && !elsewhere.contains(*name))
    .take(BRANCH_LIMIT)
    .map(String::from)
    .collect();
    Bases {
        repo: true,
        commits,
        branch,
        branches,
    }
}

/// 在主工作目錄以外的 worktree 裡打開著的分支。
fn checked_out_elsewhere(project: &Path, top: &str) -> HashSet<String> {
    let listing = git(project, &["worktree", "list", "--porcelain"]).unwrap_or_default();
    let mut found = HashSet::new();
    let mut current: Option<&str> = None;
    for line in listing.lines() {
        if let Some(path) = line.strip_prefix("worktree ") {
            current = Some(path);
        } else if let Some(branch) = line.strip_prefix("branch refs/heads/") {
            if current.is_some_and(|path| path != top) {
                found.insert(branch.to_string());
            }
        }
    }
    found
}

/// `git worktree add -b <分支> -- <路徑> <base 的提交>`。
pub(crate) fn add_args<'a>(branch: &'a str, path: &'a str, commit: &'a str) -> Vec<&'a str> {
    vec!["worktree", "add", "-b", branch, "--", path, commit]
}

/// 為新會話建立 worktree：`<專案>/.tap-code/worktrees/<名稱>`，分支 `tap/<名稱>`，
/// 從 base（省略時是主工作目錄目前的分支）目前的提交開出來。
pub fn create(project: &Path, name: &str, base: Option<&str>) -> Result<Worktree> {
    create_with_store(project, name, base, None)
}

/// 同 [`create`]，並依專案的 `tap-code.json` 套用依賴共享、環境檔複製與經 `store` 核對信任的初始化命令。
pub fn create_with_store(
    project: &Path,
    name: &str,
    base: Option<&str>,
    store: Option<&Store>,
) -> Result<Worktree> {
    let name = name.trim();
    validate_name(name)?;
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let inside = git(project, &["rev-parse", "--is-inside-work-tree"]);
    if !inside.is_ok_and(|inside| inside.trim() == "true") {
        bail!("项目不是 git 仓库，不能建立 worktree");
    }
    if !ref_exists(project, "HEAD^{commit}") {
        bail!("仓库还没有任何提交，先提交一次再建立 worktree");
    }
    let main_repo_root = PathBuf::from(git(project, &["rev-parse", "--show-toplevel"])?.trim());
    let branch = branch_name(name);
    check_branch(project, &branch)?;
    let base = match base.map(str::trim).filter(|base| !base.is_empty()) {
        Some(base) => base.to_string(),
        None => {
            current_branch(project)?.context("主工作目录现在不在任何分支上，请选一个基于的分支")?
        }
    };
    check_branch(project, &base)?;
    let base_commit = git(
        project,
        &[
            "rev-parse",
            "--verify",
            "--quiet",
            &format!("{}^{{commit}}", heads(&base)),
        ],
    )
    .map_err(|_| anyhow!("分支 {base} 不存在"))?
    .trim()
    .to_string();
    if ref_exists(project, &heads(&branch)) {
        bail!("分支 {branch} 已经存在，换一个名称");
    }
    let prefix = git(project, &["rev-parse", "--show-prefix"])?
        .trim()
        .trim_end_matches('/')
        .to_string();
    let path = tap_dir(project)?.join(name);
    if path.symlink_metadata().is_ok() {
        bail!("worktree {name} 已经存在，换一个名称");
    }
    let path = path
        .to_str()
        .context("项目路径不是 UTF-8，不能建立 worktree")?
        .to_string();
    // 失敗（含逾時、post-checkout hook 失敗）時收回這次建立的目錄與分支：兩者在這之前都不存在。
    let cleanup = || {
        let _ = run(project, &remove_args(&path, true));
        let _ = run(project, &["worktree", "prune"]);
        if ref_exists(project, &heads(&branch)) {
            let _ = run(project, &delete_branch_args(&branch, true));
        }
    };
    let output = match run(project, &add_args(&branch, &path, &base_commit)) {
        Ok(output) => output,
        Err(error) => {
            cleanup();
            return Err(error.context("建立 worktree 失败"));
        }
    };
    if !output.ok {
        cleanup();
        bail!("建立 worktree 失败：{}", brief(&output));
    }
    let mut worktree = Worktree {
        name: name.into(),
        path,
        branch,
        base,
        base_commit,
        prefix,
        removed_at: None,
        linked: Vec::new(),
        copied: Vec::new(),
        setup_state: None,
        setup_error: None,
    };
    drop(_write);
    apply_worktree_setup(&main_repo_root, &mut worktree, store);
    Ok(worktree)
}

/// 收回剛為啟動失敗的會話建立的 worktree（還沒有任何改動）：刪目錄、刪分支。
pub fn discard(project: &Path, worktree: &Worktree) {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    #[cfg(windows)]
    setup::unlink_windows_junctions(worktree);
    let _ = run(project, &remove_args(&worktree.path, true));
    let _ = run(project, &["worktree", "prune"]);
    let _ = run(project, &delete_branch_args(&worktree.branch, true));
}

/// worktree 與分支現在的狀態：相對 base 領先、落後幾個提交，有沒有沒提交的改動、沒解決的衝突，
/// 以及主工作目錄目前在哪個分支（合併回去要在 base 上）。
#[derive(Serialize, Default, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    /// 目錄還在。
    pub exists: bool,
    /// worktree 目前所在的分支（應該是 `tap/<名稱>`）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub head: Option<String>,
    /// 相對 base 的提交數；base 或分支不見了時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ahead: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub behind: Option<u32>,
    /// 分支的改動都已經在 base 裡（合併過或壓縮合併過）。
    pub merged: bool,
    /// worktree 裡沒提交的檔案數（含還沒加入的新檔）。
    pub changes: u32,
    /// worktree 停在合併中（從 base 同步有衝突）。
    pub merging: bool,
    /// 還沒解決的衝突檔案。
    pub conflicts: Vec<String>,
    /// 主工作目錄目前所在的分支。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub main_branch: Option<String>,
    /// 主工作目錄沒提交的檔案數。
    pub main_changes: u32,
    /// 已連結的依賴路徑。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub linked: Vec<String>,
    /// 已複製的環境檔路徑。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub copied: Vec<String>,
    /// 初始化命令狀態：`untrusted`、`ok` 或 `failed`。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup_state: Option<String>,
    /// 初始化命令失敗原因。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub setup_error: Option<String>,
}

pub fn status(project: &Path, worktree: &Worktree) -> Status {
    Status {
        main_branch: current_branch(project).ok().flatten(),
        main_changes: dirty(project).map_or(0, |files| files.len() as u32),
        ..branch_status(project, worktree)
    }
}

/// 同 `status`，但不看主工作目錄（`main_branch`、`main_changes` 留空）：團隊一次看好幾個成員的分支時，
/// 主工作目錄的 `git status` 不必每個成員各跑一次。
pub fn branch_status(project: &Path, worktree: &Worktree) -> Status {
    let (branch, base) = worktree.heads();
    let mut status = Status {
        exists: worktree.exists(),
        linked: worktree.linked.clone(),
        copied: worktree.copied.clone(),
        setup_state: worktree.setup_state.clone(),
        setup_error: worktree.setup_error.clone(),
        ..Status::default()
    };
    if let Ok(counts) = git(
        project,
        &[
            "rev-list",
            "--left-right",
            "--count",
            &format!("{base}...{branch}"),
        ],
    ) {
        let mut parts = counts.split_whitespace().map(|part| part.parse().ok());
        status.behind = parts.next().flatten();
        status.ahead = parts.next().flatten();
        status.merged = merged(project, &branch, &base);
    }
    if status.exists {
        let dir = Path::new(&worktree.path);
        status.head = current_branch(dir).ok().flatten();
        status.changes = dirty(dir).map_or(0, |files| files.len() as u32);
        status.merging = pending(dir) == Some("合并");
        status.conflicts = conflicts(dir);
    }
    status
}

/// 分支上還有沒進 base 的東西：有還沒合併的提交，或 worktree 裡有沒提交的改動。比 `status` 少跑幾個
/// git（團隊摘要的「未合并分支数」在背景定時算）。
pub fn pending_work(project: &Path, worktree: &Worktree) -> bool {
    if worktree.exists() && dirty(Path::new(&worktree.path)).is_ok_and(|files| !files.is_empty()) {
        return true;
    }
    let (branch, base) = worktree.heads();
    count(project, &format!("{base}..{branch}")).is_some_and(|ahead| ahead > 0)
        && !merged(project, &branch, &base)
}

/// 新的 worktree 用得了的名稱：`name` 的分支（`tap/<名稱>`）與目錄都還不在時就用它，不然依序試
/// `name-2`、`name-3`…（團隊成員的會話被刪掉、重新啟動時，舊的 worktree 與分支還在）。
/// 只看現在的狀態，建立時 `create` 照樣再檢查一次。
pub fn free_name(project: &Path, name: &str) -> String {
    let taken = |candidate: &str| {
        ref_exists(project, &heads(&branch_name(candidate)))
            || project
                .join(".tap-code")
                .join("worktrees")
                .join(candidate)
                .symlink_metadata()
                .is_ok()
    };
    if !taken(name) {
        return name.to_string();
    }
    for n in 2..100 {
        let suffix = format!("-{n}");
        let head: String = name
            .chars()
            .take(NAME_LIMIT.saturating_sub(suffix.len()))
            .collect();
        let candidate = format!("{}{suffix}", head.trim_end_matches(['-', '.']));
        if !taken(&candidate) {
            return candidate;
        }
    }
    name.to_string()
}

/// 列出 worktree 相對 base 分支已提交以及尚未提交的所有變更檔案（去重、排序），供團隊衝突預檢使用。
pub(crate) fn touched_files(project: &Path, worktree: &Worktree) -> Vec<String> {
    let mut set = std::collections::BTreeSet::new();
    let (branch, base) = worktree.heads();
    if let Ok(raw) = git(
        project,
        &["diff", "--name-only", "-z", &format!("{base}...{branch}")],
    ) {
        for path in paths(&raw) {
            set.insert(path);
        }
    }
    if worktree.exists() {
        if let Ok(files) = dirty(Path::new(&worktree.path)) {
            for path in files {
                set.insert(path);
            }
        }
    }
    set.into_iter().collect()
}

/// 合併回 base 的方式。
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// `git merge --no-ff`：在 base 上加一個合併提交，分支上的每個提交都保留。
    Merge,
    /// `git merge --squash` 再提交一次：分支的改動合成 base 上的一個提交。
    Squash,
}

/// 拒絕或衝突：網頁依 `code` 顯示，衝突時附上檔案。
#[derive(Debug, PartialEq, Eq)]
pub struct Refused {
    /// `conflict`：合併有衝突（已還原）；`dirty`：有沒提交的改動；`unmerged`：分支還沒合併；
    /// `running`：會話的 CLI 還在跑。
    pub code: &'static str,
    pub message: String,
    pub files: Vec<String>,
}

impl std::fmt::Display for Refused {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for Refused {}

fn refused(code: &'static str, message: String, files: Vec<String>) -> anyhow::Error {
    Refused {
        code,
        message,
        files,
    }
    .into()
}

/// 列出前幾個檔案（訊息裡用）。
fn listing(files: &[String]) -> String {
    let shown = files.iter().take(5).cloned().collect::<Vec<_>>().join("、");
    if files.len() > 5 {
        format!("{shown} 等 {} 个文件", files.len())
    } else {
        shown
    }
}

/// 合併回 base 的命令。
pub(crate) fn merge_args<'a>(mode: Mode, branch: &'a str, message: &'a str) -> Vec<&'a str> {
    match mode {
        Mode::Merge => vec!["merge", "--no-ff", "--no-edit", "-m", message, "--", branch],
        Mode::Squash => vec!["merge", "--squash", "--", branch],
    }
}

/// 合併的預設訊息：保留提交時和 git 自己的寫法一樣；壓縮合併時寫出分支。
pub fn default_message(mode: Mode, worktree: &Worktree) -> String {
    match mode {
        Mode::Merge => format!("Merge branch '{}'", worktree.branch),
        Mode::Squash => format!("合并 {}", worktree.branch),
    }
}

/// 合併完成。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Merged {
    /// base 上新的提交（短的 ID）。
    pub commit: String,
    /// 合併進去的提交數。
    pub commits: u32,
    pub mode: Mode,
}

/// 合併前的檢查（不改任何東西）：主工作目錄要在 base 上、沒有做到一半的合併或變基、暫存區是空的，
/// 沒提交的改動不能碰到這次合併會改的檔案；分支要有還沒合併的改動。傳回要合併的提交數。
pub fn check_merge(project: &Path, worktree: &Worktree) -> Result<u32> {
    let (branch, base) = worktree.heads();
    if !ref_exists(project, &branch) {
        bail!("分支 {} 已经不存在", worktree.branch);
    }
    if !ref_exists(project, &base) {
        bail!("base 分支 {} 已经不存在", worktree.base);
    }
    match current_branch(project)? {
        Some(current) if current == worktree.base => {}
        Some(current) => bail!(
            "主工作目录现在在 {current} 分支上，不是 {}：先在主工作目录切换到 {} 再合并",
            worktree.base,
            worktree.base
        ),
        None => bail!(
            "主工作目录现在不在任何分支上：先切换到 {} 再合并",
            worktree.base
        ),
    }
    if let Some(operation) = pending(project) {
        bail!("主工作目录有一个没做完的{operation}，先处理完再合并");
    }
    let commits = count(project, &format!("{base}..{branch}")).unwrap_or(0);
    if commits == 0 {
        if worktree.exists() && !dirty(Path::new(&worktree.path))?.is_empty() {
            bail!("worktree 里的改动还没提交：先提交（可以请 agent 提交）再合并");
        }
        bail!("{} 还没有新的提交可以合并", worktree.branch);
    }
    if merged(project, &branch, &base) {
        bail!("{} 的改动已经都在 {} 里了", worktree.branch, worktree.base);
    }
    if staged(project) {
        bail!("主工作目录有已暂存的改动：先提交或取消暂存再合并");
    }
    let touched: HashSet<String> = paths(&git(
        project,
        &["diff", "--name-only", "-z", &format!("{base}...{branch}")],
    )?)
    .into_iter()
    .collect();
    let overlap: Vec<String> = dirty(project)?
        .into_iter()
        .filter(|path| touched.contains(path))
        .collect();
    if !overlap.is_empty() {
        return Err(refused(
            "dirty",
            format!(
                "主工作目录里这些文件有没提交的改动，会和这次合并冲突：{}。先提交或 stash 再合并",
                listing(&overlap)
            ),
            overlap,
        ));
    }
    Ok(commits)
}

/// 合併前「先提交」：把 worktree 裡沒提交的改動都提交（`git add -A` 再提交，照專案的 git hook）。
/// 沒有改動時什麼都不做，傳回有沒有提交。
pub fn commit_all(worktree: &Worktree, message: &str) -> Result<bool> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let dir = Path::new(&worktree.path);
    if !worktree.exists() || dirty(dir)?.is_empty() {
        return Ok(false);
    }
    let message = message.trim();
    if message.is_empty() {
        bail!("填写提交信息");
    }
    let added = run(dir, &["add", "-A"])?;
    if !added.ok {
        bail!("没能加入改动：{}", brief(&added));
    }
    let committed = run(dir, &["commit", "-m", message])?;
    if !committed.ok {
        bail!("提交失败：{}", brief(&committed));
    }
    Ok(true)
}

/// 合併前替你提交的那一次：提交前的 HEAD 與暫存區（`git write-tree`），合併沒成功時照它撤銷。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoCommit {
    head: String,
    index: String,
}

/// 團隊合併前的「先提交」：跟 `commit_all` 一樣把沒提交的改動都提交，另記下提交前
/// 的 HEAD 與暫存區，合併沒成功時用 `undo_commit` 回到提交前（改動照舊在 worktree 裡、沒提交，暫存區跟原本一樣）。
/// 沒有改動時傳回 None。
pub fn commit_undoable(worktree: &Worktree, message: &str) -> Result<Option<AutoCommit>> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let dir = Path::new(&worktree.path);
    if !worktree.exists() || dirty(dir)?.is_empty() {
        return Ok(None);
    }
    let message = message.trim();
    if message.is_empty() {
        bail!("填写提交信息");
    }
    if let Some(operation) = pending(dir) {
        bail!("worktree 里有一个没做完的{operation}，未自动提交");
    }
    let head = git(dir, &["rev-parse", "--verify", "HEAD"])?
        .trim()
        .to_string();
    // 暫存區有沒解決的衝突時寫不出樹：不提交。
    let index = git(dir, &["write-tree"])
        .map_err(|_| anyhow!("worktree 里有没解决的冲突，未自动提交"))?
        .trim()
        .to_string();
    let added = run(dir, &["add", "-A"])?;
    if !added.ok {
        let _ = run(dir, &["read-tree", &index]);
        bail!("没能加入改动：{}", brief(&added));
    }
    let committed = run(dir, &["commit", "-m", message])?;
    if !committed.ok {
        let _ = run(dir, &["read-tree", &index]);
        bail!("提交失败：{}", brief(&committed));
    }
    Ok(Some(AutoCommit { head, index }))
}

/// 撤銷 `commit_undoable` 的提交：分支回到提交前（`reset --soft`），暫存區回到提交前（`read-tree`）；
/// worktree 裡的檔案不動。分支在這之後又多了提交時不撤銷（回錯）。
pub fn undo_commit(worktree: &Worktree, commit: &AutoCommit) -> Result<()> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let dir = Path::new(&worktree.path);
    let parent = git(dir, &["rev-parse", "--verify", "HEAD^"])?;
    if parent.trim() != commit.head {
        bail!("分支在自动提交之后又有新的提交，未撤销自动提交");
    }
    git(dir, &["reset", "--soft", &commit.head])?;
    git(dir, &["read-tree", &commit.index])?;
    Ok(())
}

/// 在主工作目錄把 worktree 的分支合併回 base。有衝突時還原（`merge --abort`，壓縮合併是
/// `reset --merge`），主工作目錄回到合併前的樣子，傳回衝突的檔案。
pub fn merge(
    project: &Path,
    worktree: &Worktree,
    mode: Mode,
    message: Option<&str>,
) -> Result<Merged> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let commits = check_merge(project, worktree)?;
    let message = message
        .map(str::trim)
        .filter(|message| !message.is_empty())
        .map(String::from)
        .unwrap_or_else(|| default_message(mode, worktree));
    let (branch, _) = worktree.heads();
    let output = run(project, &merge_args(mode, &branch, &message))?;
    if !output.ok {
        let files = conflicts(project);
        restore(project, mode);
        if !files.is_empty() {
            return Err(refused(
                "conflict",
                format!(
                    "合并有冲突，已经还原，{} 没有改动：{}",
                    worktree.base,
                    listing(&files)
                ),
                files,
            ));
        }
        bail!("合并失败：{}", brief(&output));
    }
    if mode == Mode::Squash {
        if !staged(project) {
            bail!("没有需要合并的改动");
        }
        let commit = run(project, &["commit", "--no-edit", "-m", &message])?;
        if !commit.ok {
            restore(project, mode);
            bail!("提交失败，已经还原：{}", brief(&commit));
        }
    }
    let commit = git(project, &["rev-parse", "--short", "HEAD"])?
        .trim()
        .to_string();
    Ok(Merged {
        commit,
        commits,
        mode,
    })
}

/// 合併沒成功時回到合併前：保留提交的合併有 MERGE_HEAD，用 `merge --abort`；
/// 壓縮合併沒有，用 `reset --merge`（同樣只還原這次合併碰到的檔案）。
fn restore(project: &Path, mode: Mode) {
    if mode == Mode::Merge && pending(project) == Some("合并") {
        let _ = run(project, &["merge", "--abort"]);
    } else {
        let _ = run(project, &["reset", "--merge"]);
    }
}

/// 同步的結果。有衝突時 worktree 停在合併中，讓那個會話的 CLI 去解決。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Synced {
    /// 從 base 合併進來的提交數；0 表示已經是最新。
    pub commits: u32,
    pub conflicts: Vec<String>,
}

pub(crate) fn sync_args(base: &str) -> Vec<&str> {
    vec!["merge", "--no-edit", "--", base]
}

/// 在 worktree 裡把 base 合併進來。有衝突就停在那裡（不還原），由會話的 CLI 解決後提交。
pub fn sync(worktree: &Worktree) -> Result<Synced> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if !worktree.exists() {
        bail!("worktree 目录已经不在了：{}", worktree.path);
    }
    let dir = Path::new(&worktree.path);
    let (branch, base) = worktree.heads();
    if !ref_exists(dir, &base) {
        bail!("base 分支 {} 已经不存在", worktree.base);
    }
    if let Some(operation) = pending(dir) {
        if operation == "合并" {
            let files = conflicts(dir);
            return Err(refused(
                "conflict",
                "上一次同步的冲突还没解决：可以请 agent 解决冲突并提交".into(),
                files,
            ));
        }
        bail!("worktree 里有一个没做完的{operation}，先处理完再同步");
    }
    match current_branch(dir)? {
        Some(current) if current == worktree.branch => {}
        current => bail!(
            "worktree 现在不在 {} 分支上（在 {}），先切回来再同步",
            worktree.branch,
            current.as_deref().unwrap_or("detached HEAD")
        ),
    }
    let commits = count(dir, &format!("{branch}..{base}")).unwrap_or(0);
    if commits == 0 {
        return Ok(Synced {
            commits: 0,
            conflicts: Vec::new(),
        });
    }
    if staged(dir) {
        bail!("worktree 有已暂存的改动：先提交再同步");
    }
    let touched: HashSet<String> = paths(&git(
        dir,
        &["diff", "--name-only", "-z", &format!("{branch}...{base}")],
    )?)
    .into_iter()
    .collect();
    let overlap: Vec<String> = dirty(dir)?
        .into_iter()
        .filter(|path| touched.contains(path))
        .collect();
    if !overlap.is_empty() {
        return Err(refused(
            "dirty",
            format!(
                "worktree 里这些文件有没提交的改动，会和 {} 的改动冲突：{}。先提交再同步",
                worktree.base,
                listing(&overlap)
            ),
            overlap,
        ));
    }
    let output = run(dir, &sync_args(&worktree.base))?;
    if !output.ok {
        let files = conflicts(dir);
        if files.is_empty() {
            if pending(dir) == Some("合并") {
                let _ = run(dir, &["merge", "--abort"]);
            }
            bail!("同步失败：{}", brief(&output));
        }
        return Ok(Synced {
            commits,
            conflicts: files,
        });
    }
    Ok(Synced {
        commits,
        conflicts: Vec::new(),
    })
}

/// 刪除 worktree 的選項。
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Removal {
    /// 有沒提交的改動也刪（`git worktree remove --force`）。
    #[serde(default)]
    pub force: bool,
    /// 一起刪分支（`git branch -d`）。
    #[serde(default)]
    pub delete_branch: bool,
    /// 分支還沒合併也刪（`git branch -D`）。
    #[serde(default)]
    pub force_branch: bool,
}

/// 刪除的結果。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Removed {
    pub branch_deleted: bool,
}

pub(crate) fn remove_args(path: &str, force: bool) -> Vec<&str> {
    if force {
        vec!["worktree", "remove", "--force", "--", path]
    } else {
        vec!["worktree", "remove", "--", path]
    }
}

pub(crate) fn delete_branch_args(branch: &str, force: bool) -> Vec<&str> {
    vec!["branch", if force { "-D" } else { "-d" }, "--", branch]
}

/// 刪除前的檢查（不改任何東西）：有沒提交的改動要 `force`，要刪的分支還沒合併要 `force_branch`。
pub fn check_remove(project: &Path, worktree: &Worktree, options: Removal) -> Result<()> {
    if worktree.exists() && !options.force {
        let files = dirty(Path::new(&worktree.path))?;
        if !files.is_empty() {
            return Err(refused(
                "dirty",
                format!(
                    "worktree 里有 {} 个没提交的改动，删除后会丢失：{}",
                    files.len(),
                    listing(&files)
                ),
                files,
            ));
        }
    }
    let (branch, base) = worktree.heads();
    if options.delete_branch
        && !options.force_branch
        && ref_exists(project, &branch)
        && !merged(project, &branch, &base)
    {
        let commits = count(project, &format!("{base}..{branch}")).unwrap_or(0);
        return Err(refused(
            "unmerged",
            format!(
                "分支 {} 有 {commits} 个提交还没合并到 {}，删除后这些提交会丢失",
                worktree.branch, worktree.base
            ),
            Vec::new(),
        ));
    }
    Ok(())
}

/// 刪除 worktree（`git worktree remove`），選擇一起刪分支時再刪分支。目錄已經不在時只清掉 git 的登記。
pub fn remove(project: &Path, worktree: &Worktree, options: Removal) -> Result<Removed> {
    let _write = WRITE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    check_remove(project, worktree, options)?;
    if Path::new(&worktree.path).exists() {
        #[cfg(windows)]
        setup::unlink_windows_junctions(worktree);
        let output = run(project, &remove_args(&worktree.path, options.force))?;
        if !output.ok {
            bail!("删除 worktree 失败：{}", brief(&output));
        }
    }
    let _ = run(project, &["worktree", "prune"]);
    let (branch, base) = worktree.heads();
    if !options.delete_branch || !ref_exists(project, &branch) {
        return Ok(Removed {
            branch_deleted: false,
        });
    }
    // `-d` 以主工作目錄目前的分支判斷合併過沒有；主工作目錄不在 base 上、或是壓縮合併過的分支，
    // 前面已經確認改動都在 base 裡，改用 -D 也不會丟掉任何提交。
    let safe = options.force_branch || merged(project, &branch, &base);
    let mut output = run(project, &delete_branch_args(&worktree.branch, false))?;
    if !output.ok && safe {
        output = run(project, &delete_branch_args(&worktree.branch, true))?;
    }
    if !output.ok {
        bail!(
            "worktree 已经删除，但分支 {} 没删掉：{}",
            worktree.branch,
            brief(&output)
        );
    }
    Ok(Removed {
        branch_deleted: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 測試用的 git：固定作者，失敗時直接讓測試失敗。
    fn sh(dir: &Path, args: &[&str]) -> String {
        let output = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).into_owned()
    }

    /// 有兩個提交的倉庫（main），作者寫在倉庫設定裡，合併提交也用得到。
    fn repository() -> (tempfile::TempDir, PathBuf) {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap().join("app");
        std::fs::create_dir_all(&root).unwrap();
        sh(&root, &["init", "-q", "-b", "main"]);
        sh(&root, &["config", "user.name", "t"]);
        sh(&root, &["config", "user.email", "t@example.com"]);
        std::fs::write(root.join("a.txt"), "one\n").unwrap();
        sh(&root, &["add", "."]);
        sh(&root, &["commit", "-q", "-m", "init"]);
        std::fs::write(root.join("b.txt"), "two\n").unwrap();
        sh(&root, &["add", "."]);
        sh(&root, &["commit", "-q", "-m", "second"]);
        (directory, root)
    }

    fn commit(dir: &Path, file: &str, text: &str, message: &str) {
        std::fs::write(dir.join(file), text).unwrap();
        sh(dir, &["add", file]);
        sh(dir, &["commit", "-q", "-m", message]);
    }

    fn refusal(error: anyhow::Error) -> Refused {
        error.downcast::<Refused>().expect("应该是 Refused")
    }

    #[test]
    fn names_are_checked_before_git_sees_them() {
        for name in [
            "wt-1016-a3f2",
            "fix_login",
            "v2.1",
            "A",
            &"a".repeat(NAME_LIMIT),
        ] {
            assert!(validate_name(name).is_ok(), "{name}");
        }
        for name in [
            "",
            "-x",
            ".x",
            "x.",
            "x.lock",
            "a..b",
            "a/b",
            "a b",
            "中文",
            "@{-1}",
            "x~1",
            "x^",
            "x:y",
            "x\\y",
            &"a".repeat(NAME_LIMIT + 1),
        ] {
            assert!(validate_name(name).is_err(), "{name:?}");
        }
        assert_eq!(branch_name("wt-1"), "tap/wt-1");
        // git 也要同意這是分支名稱，而且不展開成別的名稱。
        let (_directory, root) = repository();
        assert!(check_branch(&root, "tap/wt-1").is_ok());
        assert!(check_branch(&root, "main").is_ok());
        assert!(check_branch(&root, "-main").is_err());
        assert!(check_branch(&root, "a..b").is_err());
        assert!(check_branch(&root, "@{-1}").is_err());
    }

    #[test]
    fn commands_never_go_through_a_shell_or_wait_for_input() {
        let command = command(Path::new("/srv/app"), &["status"]);
        assert_eq!(command.get_program(), "git");
        let args: Vec<_> = command
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            args,
            [
                "-C",
                "/srv/app",
                "-c",
                "core.quotepath=off",
                "-c",
                "color.ui=never",
                "status"
            ]
        );
        let envs: std::collections::HashMap<_, _> = command
            .get_envs()
            .map(|(key, value)| {
                (
                    key.to_string_lossy().into_owned(),
                    value.map(|value| value.to_string_lossy().into_owned()),
                )
            })
            .collect();
        for (key, value) in [
            ("GIT_TERMINAL_PROMPT", "0"),
            ("GIT_EDITOR", "true"),
            ("GIT_MERGE_AUTOEDIT", "no"),
            ("LC_ALL", "C.UTF-8"),
        ] {
            assert_eq!(envs.get(key), Some(&Some(value.to_string())), "{key}");
        }
        // 路徑一律放在 `--` 後面。
        assert_eq!(
            add_args("tap/x", "/srv/app/.tap-code/worktrees/x", "abc"),
            [
                "worktree",
                "add",
                "-b",
                "tap/x",
                "--",
                "/srv/app/.tap-code/worktrees/x",
                "abc"
            ]
        );
        assert_eq!(remove_args("/w", false), ["worktree", "remove", "--", "/w"]);
        assert_eq!(
            remove_args("/w", true),
            ["worktree", "remove", "--force", "--", "/w"]
        );
        assert_eq!(
            delete_branch_args("tap/x", false),
            ["branch", "-d", "--", "tap/x"]
        );
        assert_eq!(
            delete_branch_args("tap/x", true),
            ["branch", "-D", "--", "tap/x"]
        );
        assert_eq!(
            merge_args(Mode::Merge, "refs/heads/tap/x", "Merge branch 'tap/x'"),
            [
                "merge",
                "--no-ff",
                "--no-edit",
                "-m",
                "Merge branch 'tap/x'",
                "--",
                "refs/heads/tap/x"
            ]
        );
        assert_eq!(
            merge_args(Mode::Squash, "refs/heads/tap/x", "合并"),
            ["merge", "--squash", "--", "refs/heads/tap/x"]
        );
        assert_eq!(sync_args("main"), ["merge", "--no-edit", "--", "main"]);
    }

    #[test]
    fn porcelain_lists_every_touched_path() {
        let raw = " M a.txt\0?? new file.md\0R  next.rs\0old.rs\0A  web/x.ts\0";
        assert_eq!(
            parse_porcelain(raw),
            ["a.txt", "new file.md", "next.rs", "old.rs", "web/x.ts"]
        );
        assert!(parse_porcelain("").is_empty());
    }

    #[test]
    fn worktree_paths_belong_to_their_project() {
        let project = |id: &str, path: &str| Project {
            id: id.into(),
            name: id.into(),
            path: path.into(),
        };
        let projects = [project("a", "/srv/app"), project("b", "/srv/app/web")];
        assert!(within("/srv/app", "/srv/app"));
        assert!(within("/srv/app", "/srv/app/.tap-code/worktrees/wt-1"));
        assert!(within("/srv/app", "/srv/app/.tap-code/worktrees/wt-1/web"));
        assert!(!within("/srv/app", "/srv/app/.tap-code/worktrees/"));
        assert!(!within("/srv/app", "/srv/app2/.tap-code/worktrees/x"));
        assert!(!within("/srv/app", "/srv/app/src"));
        assert_eq!(owner(&projects, "/srv/app/web").unwrap().id, "b");
        assert_eq!(
            owner(&projects, "/srv/app/.tap-code/worktrees/x")
                .unwrap()
                .id,
            "a"
        );
        assert!(owner(&projects, "/tmp").is_none());
    }

    #[test]
    fn bases_list_local_branches_that_can_be_merged_into() {
        let (_directory, root) = repository();
        sh(&root, &["branch", "release"]);
        let bases = bases(&root);
        assert!(bases.repo && bases.commits);
        assert_eq!(bases.branch.as_deref(), Some("main"));
        assert!(bases.branches.contains(&"main".to_string()));
        assert!(bases.branches.contains(&"release".to_string()));
        // 已經在別的 worktree 裡打開的分支不列。
        let worktree = create(&root, "wt-1", None).unwrap();
        assert!(!super::bases(&root).branches.contains(&worktree.branch));
        let plain = tempfile::tempdir().unwrap();
        assert_eq!(super::bases(plain.path()), Bases::default());
        // 還沒有提交的倉庫。
        let empty = tempfile::tempdir().unwrap();
        sh(empty.path(), &["init", "-q", "-b", "main"]);
        let fresh = super::bases(empty.path());
        assert!(fresh.repo && !fresh.commits);
        assert!(create(empty.path(), "wt-1", None).is_err());
    }

    #[test]
    fn creates_a_worktree_on_its_own_branch_inside_the_project() {
        let (_directory, root) = repository();
        let head = sh(&root, &["rev-parse", "HEAD"]).trim().to_string();
        let worktree = create(&root, "wt-1016-a3f2", None).unwrap();
        assert_eq!(
            worktree,
            Worktree {
                name: "wt-1016-a3f2".into(),
                path: root
                    .join(".tap-code/worktrees/wt-1016-a3f2")
                    .to_string_lossy()
                    .into_owned(),
                branch: "tap/wt-1016-a3f2".into(),
                base: "main".into(),
                base_commit: head,
                prefix: String::new(),
                removed_at: None,
                ..Default::default()
            }
        );
        assert!(worktree.exists());
        assert_eq!(worktree.dir(), PathBuf::from(&worktree.path));
        assert_eq!(
            sh(
                Path::new(&worktree.path),
                &["symbolic-ref", "--short", "HEAD"]
            )
            .trim(),
            "tap/wt-1016-a3f2"
        );
        // .tap-code/ 有自己的 .gitignore：主工作目錄的 git 狀態看不到 worktree。
        assert_eq!(sh(&root, &["status", "--porcelain"]), "");
        // 同名、分支已存在、base 不存在、名稱不合法：都說清楚。
        let error =
            |name: &str, base: Option<&str>| create(&root, name, base).unwrap_err().to_string();
        assert!(error("wt-1016-a3f2", None).contains("已经存在"));
        sh(&root, &["branch", "tap/taken"]);
        assert!(error("taken", None).contains("tap/taken 已经存在"));
        assert!(error("wt-2", Some("nope")).contains("nope 不存在"));
        assert!(error("../x", None).contains("名称只能用"));
        assert!(error("wt-3", Some("-x")).contains("不能当作分支名称"));
        // 指定 base：從那個分支開出來。
        sh(&root, &["branch", "release", "HEAD~1"]);
        let release = create(&root, "wt-4", Some("release")).unwrap();
        assert_eq!(release.base, "release");
        assert_eq!(
            release.base_commit,
            sh(&root, &["rev-parse", "release"]).trim()
        );
        // 主工作目錄不在分支上時要指定 base。
        sh(&root, &["checkout", "-q", "--detach"]);
        assert!(error("wt-5", None).contains("不在任何分支上"));
        assert!(create(&root, "wt-5", Some("main")).is_ok());
    }

    #[test]
    fn a_project_in_a_subdirectory_runs_the_cli_in_the_same_subdirectory() {
        let (_directory, root) = repository();
        std::fs::create_dir_all(root.join("web")).unwrap();
        commit(&root, "web/app.ts", "x\n", "web");
        let web = root.join("web");
        let worktree = create(&web, "wt-1", None).unwrap();
        assert_eq!(worktree.prefix, "web");
        assert_eq!(
            worktree.path,
            web.join(".tap-code/worktrees/wt-1").to_string_lossy()
        );
        assert_eq!(worktree.dir(), Path::new(&worktree.path).join("web"));
        assert!(worktree.dir().join("app.ts").is_file());
        assert_eq!(sh(&root, &["status", "--porcelain"]), "");
    }

    #[test]
    fn a_failed_checkout_leaves_nothing_behind() {
        let (_directory, root) = repository();
        let hook = root.join(".git/hooks/post-checkout");
        std::fs::write(&hook, "#!/bin/sh\necho 安装依赖失败 >&2\nexit 1\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let error = create(&root, "wt-1", None).unwrap_err().to_string();
        assert!(
            error.contains("建立 worktree 失败") && error.contains("安装依赖失败"),
            "{error}"
        );
        assert!(!root.join(".tap-code/worktrees/wt-1").exists());
        assert!(!ref_exists(&root, "refs/heads/tap/wt-1"));
        assert!(!sh(&root, &["worktree", "list"]).contains("wt-1"));
    }

    #[test]
    fn a_failed_launch_takes_back_the_new_worktree() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        discard(&root, &worktree);
        assert!(!Path::new(&worktree.path).exists());
        assert!(!ref_exists(&root, "refs/heads/tap/wt-1"));
        // 同一個名稱可以再用。
        assert!(create(&root, "wt-1", None).is_ok());
    }

    #[test]
    fn status_counts_commits_and_changes_against_the_base() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        let fresh = status(&root, &worktree);
        assert_eq!(
            (fresh.exists, fresh.ahead, fresh.behind, fresh.merged),
            (true, Some(0), Some(0), true)
        );
        assert_eq!(fresh.head.as_deref(), Some("tap/wt-1"));
        assert_eq!(fresh.main_branch.as_deref(), Some("main"));
        commit(&dir, "c.txt", "c\n", "c");
        commit(&dir, "d.txt", "d\n", "d");
        commit(&root, "e.txt", "e\n", "main moves on");
        std::fs::write(dir.join("a.txt"), "changed\n").unwrap();
        std::fs::write(dir.join("new.txt"), "new\n").unwrap();
        std::fs::write(root.join("scratch.txt"), "x\n").unwrap();
        let now = status(&root, &worktree);
        assert_eq!(
            (now.ahead, now.behind, now.merged),
            (Some(2), Some(1), false)
        );
        assert_eq!((now.changes, now.main_changes), (2, 1));
        assert!(!now.merging && now.conflicts.is_empty());
        // 目錄被別人刪掉了：只剩分支的數字。
        std::fs::remove_dir_all(&dir).unwrap();
        let gone = status(&root, &worktree);
        assert!(!gone.exists && gone.head.is_none());
        assert_eq!(gone.ahead, Some(2));
    }

    #[test]
    fn merging_back_keeps_the_commits_or_squashes_them() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        // 還沒有提交：沒有東西可合併；改了但還沒提交時說要先提交。
        assert!(merge(&root, &worktree, Mode::Merge, None)
            .unwrap_err()
            .to_string()
            .contains("还没有新的提交"));
        std::fs::write(dir.join("c.txt"), "c\n").unwrap();
        assert!(merge(&root, &worktree, Mode::Merge, None)
            .unwrap_err()
            .to_string()
            .contains("改动还没提交"));
        commit(&dir, "c.txt", "c\n", "c");
        commit(&dir, "d.txt", "d\n", "d");
        let merged = merge(&root, &worktree, Mode::Merge, None).unwrap();
        assert_eq!((merged.commits, merged.mode), (2, Mode::Merge));
        assert_eq!(
            sh(&root, &["log", "-1", "--format=%s"]).trim(),
            "Merge branch 'tap/wt-1'"
        );
        assert_eq!(
            sh(&root, &["rev-parse", "--short", "HEAD"]).trim(),
            merged.commit
        );
        assert!(root.join("d.txt").is_file());
        assert!(status(&root, &worktree).merged);

        // 壓縮合併：一個新提交，訊息用你寫的。
        commit(&dir, "f.txt", "f\n", "f");
        let squashed = merge(&root, &worktree, Mode::Squash, Some("修复登录")).unwrap();
        assert_eq!(squashed.commits, 1);
        assert_eq!(sh(&root, &["log", "-1", "--format=%s"]).trim(), "修复登录");
        assert_eq!(
            sh(&root, &["rev-list", "--parents", "-n", "1", "HEAD"])
                .split_whitespace()
                .count(),
            2,
            "压缩合并只有一个父提交"
        );
        // 壓縮合併過的分支也算合併過了（刪分支不必再確認）。
        let after = status(&root, &worktree);
        assert!(after.merged && after.ahead > Some(0));
        assert!(merge(&root, &worktree, Mode::Squash, None)
            .unwrap_err()
            .to_string()
            .contains("已经都在 main 里"));
    }

    #[test]
    fn uncommitted_changes_can_be_committed_before_merging() {
        // 派工做完了常常還沒提交：先提交（照你寫的提交信息）再合併。
        let (_directory, root) = repository();
        let worktree = create(&root, "task-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        assert!(!commit_all(&worktree, "没有改动").unwrap());
        std::fs::write(dir.join("fix.txt"), "fixed\n").unwrap();
        std::fs::write(dir.join("a.txt"), "changed\n").unwrap();
        assert!(commit_all(&worktree, "   ").is_err());
        assert!(commit_all(&worktree, "修好首页闪烁").unwrap());
        assert_eq!(
            sh(&dir, &["log", "-1", "--format=%s"]).trim(),
            "修好首页闪烁"
        );
        assert_eq!(status(&root, &worktree).changes, 0);
        let merged = merge(&root, &worktree, Mode::Merge, None).unwrap();
        assert_eq!(merged.commits, 1);
        assert_eq!(
            std::fs::read_to_string(root.join("fix.txt")).unwrap(),
            "fixed\n"
        );
    }

    #[test]
    fn an_automatic_commit_can_be_taken_back_exactly() {
        // 團隊合併前替你提交、合併沒成功：分支回到提交前，暫存區跟原本一樣（一個已暫存、一個沒暫存、一個新檔）。
        let (_directory, root) = repository();
        let worktree = create(&root, "team-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        assert_eq!(commit_undoable(&worktree, "没有改动").unwrap(), None);
        std::fs::write(dir.join("a.txt"), "staged\n").unwrap();
        sh(&dir, &["add", "a.txt"]);
        std::fs::write(dir.join("b.txt"), "unstaged\n").unwrap();
        std::fs::write(dir.join("new.txt"), "new\n").unwrap();
        let before_head = sh(&dir, &["rev-parse", "HEAD"]);
        let before_status = sh(&dir, &["status", "--porcelain"]);
        let auto = commit_undoable(&worktree, "team: 自动提交")
            .unwrap()
            .unwrap();
        assert_eq!(status(&root, &worktree).changes, 0);
        assert_ne!(sh(&dir, &["rev-parse", "HEAD"]), before_head);
        undo_commit(&worktree, &auto).unwrap();
        assert_eq!(sh(&dir, &["rev-parse", "HEAD"]), before_head);
        assert_eq!(sh(&dir, &["status", "--porcelain"]), before_status);
        assert_eq!(
            std::fs::read_to_string(dir.join("b.txt")).unwrap(),
            "unstaged\n"
        );

        // 提交之後分支又多了提交：不撤銷，免得丟掉別人的提交。
        let auto = commit_undoable(&worktree, "team: 自动提交")
            .unwrap()
            .unwrap();
        commit(&dir, "c.txt", "later\n", "之后的提交");
        assert!(undo_commit(&worktree, &auto).is_err());
    }

    #[test]
    fn a_taken_name_moves_on_to_the_next_free_one() {
        let (_directory, root) = repository();
        assert_eq!(free_name(&root, "team-abc-m2"), "team-abc-m2");
        create(&root, "team-abc-m2", None).unwrap();
        assert_eq!(free_name(&root, "team-abc-m2"), "team-abc-m2-2");
        // 分支還在、目錄已刪：一樣跳過。
        let second = create(&root, "team-abc-m2-2", None).unwrap();
        sh(&root, &["worktree", "remove", "--force", &second.path]);
        assert_eq!(free_name(&root, "team-abc-m2"), "team-abc-m2-3");
        // 名稱接近上限時截短前面，加上序號後不超過上限。
        let long = "a".repeat(NAME_LIMIT);
        create(&root, &long, None).unwrap();
        let next = free_name(&root, &long);
        assert!(next.len() <= NAME_LIMIT && next.ends_with("-2"), "{next}");
        assert!(validate_name(&next).is_ok());
    }

    #[test]
    fn merging_refuses_until_the_main_checkout_is_ready() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        commit(&dir, "a.txt", "from worktree\n", "edit a");
        // 主工作目錄不在 base 上。
        sh(&root, &["checkout", "-q", "-b", "other"]);
        let error = merge(&root, &worktree, Mode::Merge, None)
            .unwrap_err()
            .to_string();
        assert!(error.contains("现在在 other 分支上"), "{error}");
        sh(&root, &["checkout", "-q", "main"]);
        // 沒提交的改動碰到同一個檔案：拒絕，列出檔案，什麼都沒動。
        std::fs::write(root.join("a.txt"), "local edit\n").unwrap();
        let blocked = refusal(merge(&root, &worktree, Mode::Merge, None).unwrap_err());
        assert_eq!(
            (blocked.code, blocked.files.as_slice()),
            ("dirty", &["a.txt".to_string()][..])
        );
        assert_eq!(
            std::fs::read_to_string(root.join("a.txt")).unwrap(),
            "local edit\n"
        );
        // 不相干的改動可以留著；暫存區有東西時拒絕。
        sh(&root, &["checkout", "-q", "--", "a.txt"]);
        std::fs::write(root.join("b.txt"), "unrelated\n").unwrap();
        assert!(check_merge(&root, &worktree).is_ok());
        sh(&root, &["add", "b.txt"]);
        assert!(merge(&root, &worktree, Mode::Merge, None)
            .unwrap_err()
            .to_string()
            .contains("已暂存"));
        sh(&root, &["reset", "-q"]);
        let merged = merge(&root, &worktree, Mode::Squash, Some("合并 a")).unwrap();
        assert_eq!(merged.commits, 1);
        // 不相干的改動還在。
        assert_eq!(
            std::fs::read_to_string(root.join("b.txt")).unwrap(),
            "unrelated\n"
        );
    }

    #[test]
    fn conflicts_while_merging_back_are_rolled_back() {
        for mode in [Mode::Merge, Mode::Squash] {
            let (_directory, root) = repository();
            let worktree = create(&root, "wt-1", None).unwrap();
            let dir = PathBuf::from(&worktree.path);
            commit(&dir, "a.txt", "worktree\n", "worktree a");
            commit(&root, "a.txt", "main\n", "main a");
            let before = sh(&root, &["rev-parse", "HEAD"]);
            let conflict = refusal(merge(&root, &worktree, mode, None).unwrap_err());
            assert_eq!(conflict.code, "conflict");
            assert_eq!(conflict.files, ["a.txt"]);
            assert!(conflict.message.contains("已经还原"));
            // 主工作目錄回到合併前。
            assert_eq!(sh(&root, &["rev-parse", "HEAD"]), before);
            assert_eq!(sh(&root, &["status", "--porcelain"]), "");
            assert_eq!(pending(&root), None);
        }
    }

    #[test]
    fn syncing_from_the_base_stops_at_conflicts_for_the_cli() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        // 已經是最新。
        assert_eq!(
            sync(&worktree).unwrap(),
            Synced {
                commits: 0,
                conflicts: vec![]
            }
        );
        commit(&root, "e.txt", "e\n", "main e");
        commit(&dir, "c.txt", "c\n", "c");
        assert_eq!(sync(&worktree).unwrap().commits, 1);
        assert!(dir.join("e.txt").is_file());
        assert_eq!(status(&root, &worktree).behind, Some(0));
        // 沒提交的改動碰到 base 改過的檔案：拒絕。
        commit(&root, "b.txt", "main b\n", "main b");
        std::fs::write(dir.join("b.txt"), "local\n").unwrap();
        assert_eq!(refusal(sync(&worktree).unwrap_err()).code, "dirty");
        sh(&dir, &["checkout", "--", "b.txt"]);
        // 衝突：停在合併中，留給 CLI 解決。
        commit(&dir, "a.txt", "worktree\n", "worktree a");
        commit(&root, "a.txt", "main\n", "main a");
        let synced = sync(&worktree).unwrap();
        assert_eq!(synced.conflicts, ["a.txt"]);
        let now = status(&root, &worktree);
        assert!(now.merging);
        assert_eq!(now.conflicts, ["a.txt"]);
        // 還沒解決時再同步：說明要先解決。
        let again = refusal(sync(&worktree).unwrap_err());
        assert_eq!(
            (again.code, again.files.as_slice()),
            ("conflict", &["a.txt".to_string()][..])
        );
        // CLI 解決並提交之後就能合併回去。
        std::fs::write(dir.join("a.txt"), "both\n").unwrap();
        sh(&dir, &["add", "a.txt"]);
        sh(&dir, &["commit", "-q", "--no-edit"]);
        assert!(!status(&root, &worktree).merging);
        assert!(merge(&root, &worktree, Mode::Merge, None).is_ok());
        assert_eq!(
            std::fs::read_to_string(root.join("a.txt")).unwrap(),
            "both\n"
        );
    }

    #[test]
    fn removing_asks_again_for_changes_and_unmerged_branches() {
        let (_directory, root) = repository();
        let worktree = create(&root, "wt-1", None).unwrap();
        let dir = PathBuf::from(&worktree.path);
        commit(&dir, "c.txt", "c\n", "c");
        std::fs::write(dir.join("scratch.txt"), "x\n").unwrap();
        let options = |force, delete_branch, force_branch| Removal {
            force,
            delete_branch,
            force_branch,
        };
        let dirty = refusal(remove(&root, &worktree, options(false, false, false)).unwrap_err());
        assert_eq!(
            (dirty.code, dirty.files.as_slice()),
            ("dirty", &["scratch.txt".to_string()][..])
        );
        let unmerged = refusal(remove(&root, &worktree, options(true, true, false)).unwrap_err());
        assert_eq!(unmerged.code, "unmerged");
        assert!(unmerged.message.contains("1 个提交还没合并到 main"));
        // 被拒絕時什麼都沒動。
        assert!(worktree.exists());
        // 確認之後：目錄與分支都刪掉。
        let removed = remove(&root, &worktree, options(true, true, true)).unwrap();
        assert!(removed.branch_deleted);
        assert!(!dir.exists());
        assert!(!ref_exists(&root, "refs/heads/tap/wt-1"));

        // 合併過的分支：-d 就刪得掉；只刪目錄時分支留著。
        let second = create(&root, "wt-2", None).unwrap();
        commit(Path::new(&second.path), "g.txt", "g\n", "g");
        merge(&root, &second, Mode::Squash, Some("g")).unwrap();
        let kept = remove(&root, &second, options(false, false, false)).unwrap();
        assert!(!kept.branch_deleted);
        assert!(ref_exists(&root, "refs/heads/tap/wt-2"));
        // 目錄已經不在：再刪一次只刪分支（壓縮合併過，不必再確認）。
        let again = remove(&root, &second, options(false, true, false)).unwrap();
        assert!(again.branch_deleted);
        assert!(!ref_exists(&root, "refs/heads/tap/wt-2"));
    }

    #[test]
    fn windows_projects_and_worktrees_match_across_separators_casing_and_verbatim_prefixes() {
        assert!(within(
            r"C:\Users\demo\Tap-Code",
            r"c:\users\demo\Tap-Code\.tap-code\worktrees\feat-1"
        ));
        assert!(within(
            r"\\?\C:\Users\demo\Tap-Code\",
            "c:/Users/demo/Tap-Code"
        ));
        assert!(!within(r"C:\Users\demo\Tap-Code", r"C:\Users\demo\Other"));
        // POSIX 路徑仍嚴格區分大小寫。
        assert!(!within("/Work/App", "/work/app"));

        let projects = vec![Project {
            id: "p1".into(),
            name: "App".into(),
            path: r"C:\Users\demo\App".into(),
        }];
        assert_eq!(
            owner(&projects, r"c:\Users\demo\App").map(|p| p.id.as_str()),
            Some("p1")
        );
        assert_eq!(
            owner(&projects, r"c:\Users\demo\App\.tap-code\worktrees\w1").map(|p| p.id.as_str()),
            Some("p1")
        );
    }

    #[test]
    fn parse_config_validates_link_copy_and_setup_rules() {
        use serde_json::json;

        assert_eq!(parse_config(&json!({})).unwrap(), SetupConfig::default());
        assert_eq!(
            parse_config(&json!({"worktree": null})).unwrap(),
            SetupConfig::default()
        );

        let parsed = parse_config(&json!({
            "worktree": {
                "link": [" node_modules/ ", "packages\\ui\\dist", "node_modules"],
                "copy": [".env", "config/.env.local/"],
                "setup": ["  npm run prepare  "]
            }
        }))
        .unwrap();
        assert_eq!(parsed.link, vec!["node_modules", "packages/ui/dist"]);
        assert_eq!(parsed.copy, vec![".env", "config/.env.local"]);
        assert_eq!(parsed.setup, vec!["npm run prepare"]);

        for invalid in [
            json!({"worktree": "bad"}),
            json!({"worktree": {"unknownKey": []}}),
            json!({"worktree": {"link": [""]}}),
            json!({"worktree": {"link": ["/abs/path"]}}),
            json!({"worktree": {"link": ["C:\\Windows"]}}),
            json!({"worktree": {"link": ["\\\\server\\share"]}}),
            json!({"worktree": {"link": ["../outside"]}}),
            json!({"worktree": {"link": ["./cur"]}}),
            json!({"worktree": {"link": [".git/hooks"]}}),
            json!({"worktree": {"link": [".tap-code/worktrees"]}}),
            json!({"worktree": {"link": ["packages"], "copy": ["packages/a.env"]}}),
            json!({"worktree": {"link": ["packages/sub"], "copy": ["packages"]}}),
            json!({"worktree": {"setup": ["echo a\necho b"]}}),
            json!({"worktree": {"setup": ["   "]}}),
        ] {
            assert!(parse_config(&invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn worktree_link_copy_candidates_and_setup_trust_gate() {
        use serde_json::json;

        let (directory, root) = repository();
        let store_dir = directory.path().join("store");
        std::fs::create_dir_all(&store_dir).unwrap();
        let store = Store::open(&store_dir).unwrap();

        // 建立可共享依賴目錄、環境檔與範例檔，以及指向外部的符號連結。
        std::fs::write(
            root.join(".gitignore"),
            "node_modules/\n.venv/\n.env\n.env.local\n",
        )
        .unwrap();
        commit(
            &root,
            ".gitignore",
            "node_modules/\n.venv/\n.env\n.env.local\n",
            "ignore",
        );
        commit(&root, ".env.example", "EXAMPLE=1\n", "example env");

        std::fs::create_dir_all(root.join("node_modules/pkg")).unwrap();
        std::fs::write(
            root.join("node_modules/pkg/index.js"),
            "module.exports = 42;\n",
        )
        .unwrap();
        std::fs::create_dir_all(root.join(".venv")).unwrap();
        std::fs::write(root.join(".env"), "API_KEY=secret\n").unwrap();
        std::fs::write(root.join(".env.local"), "LOCAL=1\n").unwrap();

        #[cfg(unix)]
        {
            let outside = directory.path().join("outside-secret");
            std::fs::create_dir_all(&outside).unwrap();
            std::fs::write(outside.join("secret.txt"), "top-secret\n").unwrap();
            std::os::unix::fs::symlink(&outside, root.join("outside_link")).unwrap();
        }

        // 候選清單包含被忽略的依賴目錄與未追蹤 .env*，排除 .env.example。
        let candidates = detect_candidates(&root);
        assert_eq!(candidates.link, vec!["node_modules", ".venv"]);
        assert_eq!(candidates.copy, vec![".env", ".env.local"]);

        // 寫入尚未獲信任的 tap-code.json（含已追蹤檔案 a.txt、不存在路徑與外部連結）。
        let cfg = json!({
            "worktree": {
                "link": ["node_modules", "missing_dir", "a.txt", "outside_link"],
                "copy": [".env", "missing.env"],
                "setup": ["printf '%s' \"$CI:${TAP_CODE_SESSION:-none}\" > .setup-ran"]
            }
        });
        std::fs::write(root.join("tap-code.json"), cfg.to_string()).unwrap();

        // 1. 尚未信任時：link 與 copy 正常生效，但 setup 絕不執行且標記 untrusted。
        let mut wt1 = create_with_store(&root, "wt-untrusted", None, Some(&store)).unwrap();
        assert_eq!(wt1.linked, vec!["node_modules"]);
        assert_eq!(wt1.copied, vec![".env"]);
        assert_eq!(wt1.setup_state.as_deref(), Some("untrusted"));
        assert!(wt1.setup_error.is_none());
        let wt1_dir = wt1.dir();
        assert!(!wt1_dir.join(".setup-ran").exists());
        assert_eq!(
            std::fs::read_to_string(wt1_dir.join("node_modules/pkg/index.js")).unwrap(),
            "module.exports = 42;\n"
        );
        // 已簽出的版本控制檔案 a.txt 不得被覆蓋成連結。
        assert!(!std::fs::symlink_metadata(wt1_dir.join("a.txt"))
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(
            std::fs::read_to_string(wt1_dir.join("a.txt")).unwrap(),
            "one\n"
        );
        // 跳出主倉庫的符號連結不得被連結進 worktree。
        assert!(std::fs::symlink_metadata(wt1_dir.join("outside_link")).is_err());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let env_meta = std::fs::metadata(wt1_dir.join(".env")).unwrap();
            assert_eq!(env_meta.permissions().mode() & 0o777, 0o600);
        }

        // 2. 明確授權 commandsHash 後：既有 worktree 補跑與新建 worktree 皆自動執行 setup。
        let parsed = read_project_config(&root).unwrap();
        let key = canonical_project_key(&root);
        let hash = commands_hash(&root, &parsed.setup);
        store.approve_worktree_setup(&key, &hash).unwrap();
        std::env::set_var("TAP_CODE_TEST_STRIP", "should_not_leak");
        apply_worktree_setup(&root, &mut wt1, Some(&store));
        assert_eq!(wt1.setup_state.as_deref(), Some("ok"));
        assert_eq!(
            std::fs::read_to_string(wt1_dir.join(".setup-ran")).unwrap(),
            "1:none"
        );

        let wt2 = create_with_store(&root, "wt-trusted", None, Some(&store)).unwrap();
        assert_eq!(wt2.setup_state.as_deref(), Some("ok"));
        assert!(wt2.dir().join(".setup-ran").is_file());

        // 3. 修改 setup 命令後雜湊失效，必須重新授權。
        let changed_cfg = json!({
            "worktree": {
                "setup": ["echo pwned > .should-not-run"]
            }
        });
        std::fs::write(root.join("tap-code.json"), changed_cfg.to_string()).unwrap();
        let wt3 = create_with_store(&root, "wt-rechanged", None, Some(&store)).unwrap();
        assert_eq!(wt3.setup_state.as_deref(), Some("untrusted"));
        assert!(!wt3.dir().join(".should-not-run").exists());

        // 4. 已信任但命令失敗時：保留 worktree 並記錄 failed 與錯誤摘要。
        let fail_cfg = json!({
            "worktree": {
                "setup": ["echo '构建准备失败' >&2; exit 2"]
            }
        });
        std::fs::write(root.join("tap-code.json"), fail_cfg.to_string()).unwrap();
        let fail_parsed = read_project_config(&root).unwrap();
        let fail_hash = commands_hash(&root, &fail_parsed.setup);
        store.approve_worktree_setup(&key, &fail_hash).unwrap();
        let wt4 = create_with_store(&root, "wt-failed", None, Some(&store)).unwrap();
        assert!(wt4.exists());
        assert_eq!(wt4.setup_state.as_deref(), Some("failed"));
        assert!(wt4
            .setup_error
            .as_deref()
            .unwrap_or_default()
            .contains("构建准备失败"));
    }

    #[test]
    fn git_exclude_preserves_non_utf8_and_permissions_and_skips_on_read_errors() {
        let (directory, root) = repository();
        let exclude_path = root.join(".git/info/exclude");
        std::fs::create_dir_all(exclude_path.parent().unwrap()).unwrap();

        // 寫入含非 UTF-8 位元組且無結尾換行的既有內容，並設定特定權限。
        let initial_bytes: &[u8] = b"# \xff\xfe custom comment\n*.orig";
        std::fs::write(&exclude_path, initial_bytes).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&exclude_path, std::fs::Permissions::from_mode(0o640))
                .unwrap();
        }

        std::fs::create_dir_all(root.join("node_modules/pkg")).unwrap();
        std::fs::write(
            root.join("tap-code.json"),
            serde_json::json!({
                "worktree": {
                    "link": ["node_modules"]
                }
            })
            .to_string(),
        )
        .unwrap();

        let wt = create_with_store(&root, "wt-exclude", None, None).unwrap();
        assert_eq!(wt.linked, vec!["node_modules"]);

        let after_first = std::fs::read(&exclude_path).unwrap();
        assert!(
            after_first.starts_with(initial_bytes),
            "原有非 UTF-8 內容必須逐位元組保留"
        );
        let tail = std::str::from_utf8(&after_first[initial_bytes.len()..]).unwrap();
        assert_eq!(tail, "\n# Tap-Code worktree shared links\n/node_modules\n");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&exclude_path)
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o640, "附加寫入不得覆蓋原有檔案權限");
        }

        // 重複附加同一路徑不重複寫入。
        setup::append_git_exclude_entries(&exclude_path, &["node_modules".into()], |p| {
            std::fs::read(p)
        });
        assert_eq!(std::fs::read(&exclude_path).unwrap(), after_first);

        // 非 NotFound 的讀取錯誤（例如權限拒絕或 I/O 失敗）：不得清空或覆寫既有檔案。
        setup::append_git_exclude_entries(&exclude_path, &["vendor".into()], |_| {
            Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "permission denied",
            ))
        });
        assert_eq!(
            std::fs::read(&exclude_path).unwrap(),
            after_first,
            "讀取失敗時不得覆寫或清空 exclude"
        );

        let _ = directory;
    }

    #[test]
    fn apply_worktree_setup_reads_only_main_project_config_without_worktree_fallback() {
        let (directory, root) = repository();
        let store_dir = directory.path().join("store");
        std::fs::create_dir_all(&store_dir).unwrap();
        let store = Store::open(&store_dir).unwrap();

        std::fs::create_dir_all(root.join("node_modules/pkg")).unwrap();
        std::fs::write(root.join("node_modules/pkg/index.js"), "ok\n").unwrap();

        // 在另一個分支 feature-with-cfg 提交一份帶 setup 的 tap-code.json，但主目錄（main）沒有 tap-code.json。
        run(&root, &["checkout", "-q", "-b", "feature-with-cfg"]).unwrap();
        let branch_cfg = serde_json::json!({
            "worktree": {
                "link": ["node_modules"],
                "setup": ["echo branch-only > .branch-setup"]
            }
        })
        .to_string();
        commit(&root, "tap-code.json", &branch_cfg, "branch tap-code.json");
        run(&root, &["checkout", "-q", "main"]).unwrap();
        assert!(!root.join("tap-code.json").exists());

        // 以 feature-with-cfg 為基底建立 worktree：簽出的 worktree 內有 tap-code.json，但主目錄沒有，
        // 必須與 GET/PUT/trust 接口一致只看主目錄，不得套用 worktree 內的配置或卡在 untrusted。
        let wt = create_with_store(
            &root,
            "wt-from-branch",
            Some("feature-with-cfg"),
            Some(&store),
        )
        .unwrap();
        assert!(wt.dir().join("tap-code.json").is_file());
        assert!(wt.linked.is_empty());
        assert_eq!(wt.setup_state, None);
        assert!(!wt.dir().join(".branch-setup").exists());
    }

    #[test]
    fn windows_setup_command_wraps_raw_arg_preserving_inner_double_quotes() {
        let cmd = r#""C:\Program Files\nodejs\npm.cmd" run prepare -- --title="hello world""#;
        let (flags, raw) = setup::windows_setup_cmd_args(cmd);
        assert_eq!(flags, ["/d", "/s", "/c"]);
        assert_eq!(raw, format!("\"{cmd}\""));
        assert!(!raw.contains(r#"\""#), "不得把內部雙引號跳脫為反斜線引號");
        // cmd.exe /d /s /c 剝除首尾各一個雙引號後，還原出的命令必須與原字串逐字相同。
        assert_eq!(
            raw.strip_prefix('"').and_then(|s| s.strip_suffix('"')),
            Some(cmd)
        );
    }
}
