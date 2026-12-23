//! git 寫入與較重的讀取共用的執行器（輸入卡下方的分支選單、右側「改动」的提交、「Git」的提交圖）。
//! 參數一律直接交給 git，不經過 shell；每個指令都不問密碼（GIT_TERMINAL_PROMPT=0、stdin 接 null）、
//! 不開編輯器（GIT_EDITOR=true）、訊息用英文（LC_ALL=C.UTF-8，才能依標準錯誤判斷原因）。
//! 認證只用這台機器現有的 git 憑據（ssh key 或 gh 的凭据助手），這裡不存任何密碼或 token。

use serde::Serialize;
use std::{
    collections::HashMap,
    ffi::OsStr,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, LazyLock, Mutex},
    time::Duration,
};
use tokio::{process::Command, sync::OwnedMutexGuard};

/// 本機操作的逾時。
pub const LOCAL: Duration = Duration::from_secs(30);
/// 網路操作（fetch、pull、push）的逾時；提交、合併、變基、切換會跑倉庫的 hook，也給這麼久，
/// 免得 hook 還沒跑完就被砍掉，留下 index.lock。
pub const SLOW: Duration = Duration::from_secs(120);

/// 錯誤的類型：前端依它給對應的文案與下一步（例如未完全合併時問要不要強制刪除）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    /// 遠端要求認證而這台機器沒有可用的憑據。
    Auth,
    /// 連不上遠端。
    Network,
    /// 合併、變基、拣选或取消贮藏時有衝突，停在一半。
    Conflict,
    /// 刪除的分支還沒有完全合併。
    NotMerged,
    /// 有未提交的改動擋住了切換、合併或變基。
    Dirty,
    /// 目前的分支沒有上游。
    NoUpstream,
    /// 推送被拒絕（遠端有本地沒有的提交），或分支分叉、不能快轉。
    Rejected,
    /// index.lock 等鎖檔還在：別的程序（多半是 CLI）正在跑 git。
    Locked,
    /// 沒有設定提交者（user.name、user.email）。
    Identity,
    /// 沒有可以提交的改動。
    Nothing,
    /// 分支已經在另一個工作樹裡簽出。
    CheckedOut,
    /// 參數不對（分支名稱、hash、路徑等）。
    Invalid,
    Timeout,
    Other,
}

#[derive(Debug, Clone, PartialEq)]
pub struct GitError {
    pub kind: Kind,
    /// 給人看的一句話（簡體中文）。
    pub message: String,
    /// git 自己的錯誤訊息（網址裡的帳密已遮掉），介面上摺在「详细信息」裡。
    pub detail: String,
}

impl GitError {
    pub fn new(kind: Kind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            detail: String::new(),
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(Kind::Invalid, message)
    }

    /// 依 git 的標準錯誤分類；認不出來時用它的第一行錯誤當訊息。
    pub fn from_stderr(stderr: &str) -> Self {
        let detail = scrub(stderr.trim());
        let kind = classify(&detail);
        let message = default_message(kind)
            .map(str::to_string)
            .unwrap_or_else(|| first_error(&detail));
        Self {
            kind,
            message,
            detail: clip(&detail, 1200),
        }
    }

    /// 同一類錯誤在不同操作裡的說法不同（例如「被拒絕」在推送與更新分支時）。
    pub fn with_message(mut self, message: impl Into<String>) -> Self {
        self.message = message.into();
        self
    }
}

impl std::fmt::Display for GitError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for GitError {}

/// 回給前端的樣子：`{ error, kind, detail }`（和其他 API 的 `error` 欄位一致）。
impl Serialize for GitError {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut state = serializer.serialize_struct("GitError", 3)?;
        state.serialize_field("error", &self.message)?;
        state.serialize_field("kind", &self.kind)?;
        state.serialize_field("detail", &self.detail)?;
        state.end()
    }
}

/// 依 git 的標準錯誤（英文，LC_ALL=C.UTF-8）判斷是哪一類錯誤。順序有意義：鎖檔與認證最先，
/// 衝突放在「改動擋住」之後（擋住時 git 也會提到 merge）。
pub fn classify(stderr: &str) -> Kind {
    let text = stderr.to_lowercase();
    let any = |patterns: &[&str]| patterns.iter().any(|pattern| text.contains(pattern));
    if any(&["index.lock", ".lock': file exists", "cannot lock ref"]) {
        Kind::Locked
    } else if any(&[
        "please tell me who you are",
        "unable to auto-detect email",
        "empty ident name",
    ]) {
        Kind::Identity
    } else if any(&[
        "authentication failed",
        "could not read username",
        "could not read password",
        "terminal prompts disabled",
        "permission denied (publickey",
        "host key verification failed",
        "invalid username or password",
        "http basic: access denied",
        "returned error: 401",
        "returned error: 403",
        "bad credentials",
    ]) {
        Kind::Auth
    } else if any(&[
        "could not resolve host",
        "could not resolve hostname",
        "connection timed out",
        "connection refused",
        "connection reset",
        "network is unreachable",
        "no route to host",
        "operation timed out",
        "failed to connect",
        "unable to access",
        "early eof",
        "the remote end hung up unexpectedly",
        "could not read from remote repository",
    ]) {
        Kind::Network
    } else if any(&[
        "is already checked out at",
        "is already used by worktree",
        "refusing to fetch into",
    ]) {
        Kind::CheckedOut
    } else if text.contains("is not fully merged") {
        Kind::NotMerged
    } else if any(&[
        "has no upstream branch",
        "no tracking information",
        "no upstream configured",
    ]) {
        Kind::NoUpstream
    } else if any(&[
        "[rejected]",
        "[remote rejected]",
        "non-fast-forward",
        "updates were rejected",
        "stale info",
        "not possible to fast-forward",
    ]) {
        Kind::Rejected
    } else if any(&[
        "would be overwritten by",
        "please commit your changes or stash them",
        "you have unstaged changes",
        "your index contains uncommitted changes",
        "untracked working tree files would be",
        "please move or remove them",
    ]) {
        Kind::Dirty
    } else if any(&[
        "conflict (",
        "automatic merge failed",
        "could not apply",
        "could not revert",
        "resolve all conflicts",
        "after resolving the conflicts",
        "you have unmerged paths",
        "unmerged files",
        "needs merge",
        "fix conflicts",
    ]) {
        Kind::Conflict
    } else if any(&[
        "nothing to commit",
        "no changes added to commit",
        "nothing added to commit",
    ]) {
        Kind::Nothing
    } else {
        Kind::Other
    }
}

fn default_message(kind: Kind) -> Option<&'static str> {
    Some(match kind {
        Kind::Auth => "远程仓库认证失败：请在服务器上配置 git 凭据（ssh key 或 gh 的凭据助手）",
        Kind::Network => "连不上远程仓库：请检查执行机器的网络",
        Kind::Conflict => "有冲突需要解决",
        Kind::NotMerged => "这个分支还没有完全合并",
        Kind::Dirty => "有未提交的改动挡住了这次操作",
        Kind::NoUpstream => "当前分支没有上游分支",
        Kind::Rejected => "远程有本地没有的提交，推送被拒绝",
        Kind::Locked => "git 正被其他程序使用（可能是 CLI 正在跑 git），稍后再试",
        Kind::Identity => "还没有设置提交者：请在服务器上配置 git 的 user.name 和 user.email",
        Kind::Nothing => "没有可以提交的改动",
        Kind::CheckedOut => "这个分支已经在另一个工作树里签出",
        Kind::Timeout => "git 太久没有回应",
        Kind::Invalid | Kind::Other => return None,
    })
}

/// git 的第一行錯誤（去掉 fatal:／error: 前綴）；沒有就用第一行輸出。
fn first_error(detail: &str) -> String {
    let lines = || {
        detail
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
    };
    let line = lines()
        .find_map(|line| {
            line.strip_prefix("fatal: ")
                .or_else(|| line.strip_prefix("error: "))
        })
        .or_else(|| lines().find(|line| !line.starts_with("hint: ")))
        .unwrap_or("git 执行失败");
    clip(line, 200)
}

fn clip(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        return text.to_string();
    }
    let mut clipped: String = text.chars().take(limit).collect();
    clipped.push('…');
    clipped
}

/// 遮掉網址裡的帳號密碼（https://user:token@host → https://***@host），錯誤訊息才能放心顯示。
pub fn scrub(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(index) = rest.find("://") {
        let (head, tail) = rest.split_at(index + 3);
        out.push_str(head);
        let end = tail
            .find(|c: char| c.is_whitespace() || c == '/' || c == '\'' || c == '"')
            .unwrap_or(tail.len());
        match tail[..end].rfind('@') {
            Some(at) => {
                out.push_str("***");
                out.push_str(&tail[at..end]);
            }
            None => out.push_str(&tail[..end]),
        }
        rest = &tail[end..];
    }
    out.push_str(rest);
    out
}

/// 一次執行的設定：逾時、路徑照字面比對、是否連網、是否唯讀。
#[derive(Clone, Copy, Debug)]
pub struct Opts {
    pub timeout: Duration,
    /// 指令裡的路徑照字面比對（GIT_LITERAL_PATHSPECS），檔名裡的 `*` 不會被當成萬用字元。
    pub literal: bool,
    /// 連遠端：ssh 沒有另外設定時加上 BatchMode，不會卡在詢問主機指紋或金鑰密碼。
    pub network: bool,
    /// 唯讀：帶 GIT_OPTIONAL_LOCKS=0，不和 CLI 自己的 git 操作搶鎖。
    pub read: bool,
}

impl Opts {
    pub const fn read() -> Self {
        Self {
            timeout: LOCAL,
            literal: false,
            network: false,
            read: true,
        }
    }
    pub const fn local() -> Self {
        Self {
            read: false,
            ..Self::read()
        }
    }
    pub const fn slow() -> Self {
        Self {
            timeout: SLOW,
            ..Self::local()
        }
    }
    pub const fn network() -> Self {
        Self {
            network: true,
            ..Self::slow()
        }
    }
    pub const fn paths(self) -> Self {
        Self {
            literal: true,
            ..self
        }
    }
}

pub struct Output {
    pub success: bool,
    pub stdout: Vec<u8>,
    pub stderr: String,
}

impl Output {
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.stdout).trim().to_string()
    }
}

/// 組好環境的 git 命令（還沒加上子命令）。單元測試看得到它設了哪些環境變數。
pub fn command(dir: &Path, opts: Opts) -> Command {
    let mut command = Command::new("git");
    command
        .arg("-C")
        .arg(dir)
        .args(["-c", "core.quotepath=off", "-c", "color.ui=never"])
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C.UTF-8")
        .env_remove("LANGUAGE")
        .env("GIT_EDITOR", "true")
        .env("GIT_SEQUENCE_EDITOR", "true")
        .env("GIT_MERGE_AUTOEDIT", "no")
        .env("GIT_PAGER", "cat")
        .env("GCM_INTERACTIVE", "never")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if opts.literal {
        command.env("GIT_LITERAL_PATHSPECS", "1");
    }
    if opts.read {
        command.env("GIT_OPTIONAL_LOCKS", "0");
    }
    // 共享文件夹的副本以 `tap-pool://` 為遠端：helper 在資料目錄的 bin 裡，後端自己的 PATH 沒有它。
    if let Some(path) = crate::pool::git_path() {
        command.env("PATH", path);
    }
    command
}

/// ssh 沒有另外設定（GIT_SSH_COMMAND、GIT_SSH、core.sshCommand）時改用 BatchMode：需要輸入
/// 金鑰密碼或確認主機指紋時直接失敗，而不是等到逾時。
async fn batch_ssh(dir: &Path, command: &mut Command) {
    if std::env::var_os("GIT_SSH_COMMAND").is_some() || std::env::var_os("GIT_SSH").is_some() {
        return;
    }
    let configured = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["config", "--get", "core.sshCommand"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .status()
        .await
        .is_ok_and(|status| status.success());
    if !configured {
        command.env("GIT_SSH_COMMAND", "ssh -o BatchMode=yes");
    }
}

/// 執行 git，不論結束碼都傳回輸出（合併有衝突時結束碼是 1，仍要讀它說了什麼）。
pub async fn output<I, S>(dir: &Path, args: I, opts: Opts) -> Result<Output, GitError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let mut command = command(dir, opts);
    command.args(args);
    if opts.network {
        batch_ssh(dir, &mut command).await;
    }
    let child = command.output();
    let output = tokio::time::timeout(opts.timeout, child)
        .await
        .map_err(|_| GitError::new(Kind::Timeout, default_message(Kind::Timeout).unwrap()))?
        .map_err(|error| GitError::new(Kind::Other, format!("执行 git 失败：{error}")))?;
    Ok(Output {
        success: output.status.success(),
        stdout: output.stdout,
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
    })
}

/// 執行 git；結束碼不是 0 時傳回依標準錯誤分類好的錯誤。
pub async fn run<I, S>(dir: &Path, args: I, opts: Opts) -> Result<Output, GitError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let output = output(dir, args, opts).await?;
    if output.success {
        Ok(output)
    } else {
        // 有些錯誤（例如合併衝突）寫在標準輸出。
        let mut text = output.stderr.clone();
        if !output.stdout.is_empty() {
            text.push('\n');
            text.push_str(&String::from_utf8_lossy(&output.stdout));
        }
        Err(GitError::from_stderr(&text))
    }
}

/// 執行 git，傳回去掉頭尾空白的標準輸出。
pub async fn text<I, S>(dir: &Path, args: I, opts: Opts) -> Result<String, GitError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    Ok(run(dir, args, opts).await?.text())
}

/// 一個會話的倉庫：工作目錄（可能是倉庫裡的子目錄）、倉庫根目錄與 .git 目錄。
#[derive(Clone, Debug)]
pub struct Repo {
    /// 會話的工作目錄：改動清單、提交與放弃的路徑都相對它。
    pub dir: PathBuf,
    /// 這個工作樹的根目錄：提交圖、提交裡的檔案路徑相對它。
    pub top: PathBuf,
    pub git_dir: PathBuf,
    /// 所有工作樹共用的 .git 目錄：同一個倉庫的寫入以它為單位排隊。
    pub common: PathBuf,
}

impl Repo {
    pub async fn open(dir: &Path) -> Result<Self, GitError> {
        let output = output(
            dir,
            [
                "rev-parse",
                "--show-toplevel",
                "--absolute-git-dir",
                "--git-common-dir",
            ],
            Opts::read(),
        )
        .await?;
        let text = String::from_utf8_lossy(&output.stdout).into_owned();
        let mut lines = text.lines();
        let (true, Some(top), Some(git_dir), Some(common)) =
            (output.success, lines.next(), lines.next(), lines.next())
        else {
            return Err(GitError::invalid("这个目录不是 git 仓库"));
        };
        let common = PathBuf::from(common);
        let common = if common.is_relative() {
            dir.join(common)
        } else {
            common
        };
        Ok(Self {
            dir: dir.to_path_buf(),
            top: PathBuf::from(top),
            git_dir: PathBuf::from(git_dir),
            common: std::fs::canonicalize(&common).unwrap_or(common),
        })
    }

    /// 同一個倉庫的寫入排隊：拿到這把鎖才動手，做完（guard 釋放）才輪到下一個。
    pub async fn exclusive(&self) -> OwnedMutexGuard<()> {
        static LOCKS: LazyLock<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>> =
            LazyLock::new(Default::default);
        let lock = Arc::clone(
            LOCKS
                .lock()
                .unwrap()
                .entry(self.common.clone())
                .or_default(),
        );
        lock.lock_owned().await
    }
}

/// hash 只接受 4 到 64 個小寫十六進位字元（縮寫或完整的 SHA-1／SHA-256）。
pub fn hash(value: &str) -> Result<&str, GitError> {
    let valid = (4..=64).contains(&value.len())
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte));
    if valid {
        Ok(value)
    } else {
        Err(GitError::invalid("提交的 hash 不正确"))
    }
}

/// 交給 check-ref-format 之前先擋掉的名稱：開頭是 `-`（會被當成選項）、`@{`（`@{-1}` 會被
/// `--branch` 展開成上一個分支）、`HEAD`、空白或控制字元。
pub fn plausible_ref(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 200
        && !name.starts_with('-')
        && !name.contains("@{")
        && name != "@"
        && name != "HEAD"
        && !name.chars().any(|c| c.is_whitespace() || c.is_control())
}

/// 分支名稱：先擋掉明顯不行的，再交給 `git check-ref-format --branch` 判斷，而且它印回來的要和
/// 輸入一模一樣（沒有被展開成別的分支）。
pub async fn branch_name(dir: &Path, name: &str) -> Result<String, GitError> {
    let invalid = || GitError::invalid(format!("「{name}」不是有效的分支名称"));
    if name.trim().is_empty() {
        return Err(GitError::invalid("分支名称不能为空"));
    }
    if !plausible_ref(name) {
        return Err(invalid());
    }
    let output = output(dir, ["check-ref-format", "--branch", name], Opts::read()).await?;
    if !output.success || output.text() != name {
        return Err(invalid());
    }
    Ok(name.to_string())
}

/// 標籤名稱：`git check-ref-format refs/tags/<name>`。
pub async fn tag_name(dir: &Path, name: &str) -> Result<String, GitError> {
    let invalid = || GitError::invalid(format!("「{name}」不是有效的标签名称"));
    if name.trim().is_empty() {
        return Err(GitError::invalid("标签名称不能为空"));
    }
    if !plausible_ref(name) {
        return Err(invalid());
    }
    let output = output(
        dir,
        ["check-ref-format", &format!("refs/tags/{name}")],
        Opts::read(),
    )
    .await?;
    if !output.success {
        return Err(invalid());
    }
    Ok(name.to_string())
}

/// `git remote` 列出的遠端名稱。
pub async fn remotes(dir: &Path) -> Result<Vec<String>, GitError> {
    Ok(text(dir, ["remote"], Opts::read())
        .await?
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(str::to_string)
        .collect())
}

/// 遠端名稱只接受 `git remote` 列出來的。
pub async fn remote(dir: &Path, name: &str) -> Result<String, GitError> {
    if remotes(dir).await?.iter().any(|remote| remote == name) {
        Ok(name.to_string())
    } else {
        Err(GitError::invalid(format!("没有叫「{name}」的远程仓库")))
    }
}

/// 驗證過的 hash 對應的提交（完整 hash）；不是提交或不存在時是錯誤。
pub async fn commit(dir: &Path, value: &str) -> Result<String, GitError> {
    let value = hash(value)?;
    let output = output(
        dir,
        [
            "rev-parse",
            "--verify",
            "--quiet",
            "--end-of-options",
            &format!("{value}^{{commit}}"),
        ],
        Opts::read(),
    )
    .await?;
    if !output.success {
        return Err(GitError::invalid(format!("找不到提交 {value}")));
    }
    Ok(output.text())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_common_git_failures() {
        let cases = [
            ("fatal: Unable to create '/r/.git/index.lock': File exists.", Kind::Locked),
            (
                "fatal: could not read Username for 'https://github.com': terminal prompts disabled",
                Kind::Auth,
            ),
            (
                "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.",
                Kind::Auth,
            ),
            (
                "ssh: Could not resolve hostname gitlab.example: Name or service not known\nfatal: Could not read from remote repository.",
                Kind::Network,
            ),
            (
                "fatal: unable to access 'https://example.com/r.git/': Failed to connect to example.com port 443",
                Kind::Network,
            ),
            (
                "CONFLICT (content): Merge conflict in a.txt\nAutomatic merge failed; fix conflicts and then commit the result.",
                Kind::Conflict,
            ),
            ("error: could not apply 1a2b3c... feat", Kind::Conflict),
            (
                "error: the branch 'feat' is not fully merged.\nIf you are sure you want to delete it, run 'git branch -D feat'.",
                Kind::NotMerged,
            ),
            (
                "error: Your local changes to the following files would be overwritten by checkout:\n\ta.txt\nPlease commit your changes or stash them before you switch branches.\nAborting",
                Kind::Dirty,
            ),
            (
                "fatal: The current branch feat has no upstream branch.",
                Kind::NoUpstream,
            ),
            (
                " ! [rejected]        main -> main (fetch first)\nerror: failed to push some refs\nhint: Updates were rejected because the remote contains work that you do not",
                Kind::Rejected,
            ),
            ("*** Please tell me who you are.", Kind::Identity),
            ("nothing to commit, working tree clean", Kind::Nothing),
            (
                "fatal: 'feat' is already used by worktree at '/tmp/wt'",
                Kind::CheckedOut,
            ),
            ("fatal: bad revision 'x'", Kind::Other),
        ];
        for (stderr, kind) in cases {
            assert_eq!(classify(stderr), kind, "{stderr}");
        }
    }

    #[test]
    fn errors_carry_a_message_and_scrubbed_detail() {
        let error = GitError::from_stderr(
            "fatal: unable to access 'https://bot:ghp_secret@github.com/o/r.git/': Could not resolve host: github.com",
        );
        assert_eq!(error.kind, Kind::Network);
        assert!(error.message.contains("连不上远程仓库"));
        assert!(!error.detail.contains("ghp_secret"));
        assert!(error.detail.contains("https://***@github.com/o/r.git/"));
        // 認不出來的錯誤：用 git 的第一行錯誤，去掉 fatal: 前綴。
        let error = GitError::from_stderr("hint: x\nfatal: bad revision 'nope'\n");
        assert_eq!(
            (error.kind, error.message.as_str()),
            (Kind::Other, "bad revision 'nope'")
        );
    }

    #[test]
    fn scrub_leaves_plain_urls_alone() {
        assert_eq!(
            scrub("git@github.com:o/r.git and ssh://git@host/r and https://example.com/a@b"),
            "git@github.com:o/r.git and ssh://***@host/r and https://example.com/a@b"
        );
    }

    #[test]
    fn validates_hashes_and_ref_names_before_running_git() {
        assert!(hash("1a2b").is_ok());
        assert!(hash(&"f".repeat(64)).is_ok());
        for bad in [
            "abc",
            "1A2B",
            "1a2b-",
            "--all",
            "HEAD",
            &"f".repeat(65),
            "1a2b c",
        ] {
            assert!(hash(bad).is_err(), "{bad}");
        }
        assert!(plausible_ref("feature/x"));
        for bad in [
            "", "-D", "--force", "@{-1}", "x@{u}", "HEAD", "a b", "a\tb", "@",
        ] {
            assert!(!plausible_ref(bad), "{bad}");
        }
    }

    #[test]
    fn commands_never_prompt_or_open_an_editor() {
        let command = command(Path::new("/tmp"), Opts::local().paths());
        let envs: HashMap<_, _> = command
            .as_std()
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
            ("LC_ALL", "C.UTF-8"),
            ("GIT_EDITOR", "true"),
            ("GIT_LITERAL_PATHSPECS", "1"),
        ] {
            assert_eq!(envs.get(key), Some(&Some(value.to_string())), "{key}");
        }
        assert_eq!(envs.get("LANGUAGE"), Some(&None));
        assert!(!envs.contains_key("GIT_OPTIONAL_LOCKS"));
        let args: Vec<_> = command
            .as_std()
            .get_args()
            .map(|arg| arg.to_string_lossy().into_owned())
            .collect();
        assert_eq!(args[..2], ["-C", "/tmp"]);
    }

    #[tokio::test]
    async fn branch_names_go_through_check_ref_format() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        assert!(std::process::Command::new("git")
            .args(["init", "-q"])
            .arg(dir)
            .status()
            .unwrap()
            .success());
        assert_eq!(branch_name(dir, "feature/x").await.unwrap(), "feature/x");
        for bad in ["bad..name", "x.lock", "-x", "@{-1}", "a b", " ", "x/"] {
            assert!(branch_name(dir, bad).await.is_err(), "{bad}");
        }
        assert!(tag_name(dir, "v1.0").await.is_ok());
        assert!(tag_name(dir, "v1..0").await.is_err());
        assert!(remote(dir, "origin").await.is_err());
    }
}
