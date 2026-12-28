//! 專案目錄的 git 狀態（唯讀）：目前分支、與上游的差距、哪些檔案改了多少，以及單一檔案的 diff。
//! 右側欄「改动」用它看工作目錄真正的改動（包括 CLI 用指令改的檔案），不只對話紀錄裡的編輯。
//! 只執行讀取的 git 命令，帶 GIT_OPTIONAL_LOCKS=0，不會和 CLI 自己的 git 操作搶鎖。
//! 寫入（提交、切換分支、推送…）、分支清單與提交圖在底下的子模組，路由在 `routes`。

pub mod cmd;
pub mod log;
pub mod pr;
pub mod refs;
pub mod routes;
pub mod tags;
pub mod write;

use anyhow::{bail, Context, Result};
use serde::Serialize;
use std::{path::Path, process::Stdio, time::Duration};
use tokio::process::Command;

/// 單一檔案 diff 的上限；超過時截斷並標示。
const DIFF_LIMIT: usize = 256 * 1024;
/// 狀態最多列幾個檔案（生成大量檔案的專案不會把頁面撐爆）。
const FILE_LIMIT: usize = 400;
const TIMEOUT: Duration = Duration::from_secs(4);
/// `git status` 失敗之後問「是不是倉庫」最多等多久：`rev-parse` 很輕，失敗路徑最壞的總時間（4 + 2 秒）要低於頁面
/// 的 10 秒逾時。
const NOT_REPOSITORY_LIMIT: Duration = Duration::from_secs(2);
/// 新檔（git 不算行數）自己數行數時，單檔與每次總共最多讀多少。
const UNTRACKED_FILE_LIMIT: u64 = 1024 * 1024;
const UNTRACKED_BUDGET: u64 = 8 * 1024 * 1024;

#[derive(Serialize, Default, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub repo: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// 追蹤的上游分支（例如 origin/main）；沒有上游時省略，ahead／behind 也就都是 0。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    pub files: Vec<FileChange>,
    /// 檔案太多、只列出前面一部分。
    pub truncated: bool,
    /// HEAD 指向的提交（完整 hash）；還沒有任何提交時省略。游離 HEAD 時沒有 branch、只有它。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub head: Option<String>,
    /// 正在進行的合併、變基、拣选或还原；沒有時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub operation: Option<Operation>,
}

/// 停在一半的合併、變基、拣选或还原（看 .git 裡的 MERGE_HEAD、rebase-merge 等）。
#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Operation {
    /// merge / rebase / cherry-pick / revert
    pub kind: &'static str,
    /// 合併進來的分支、正在變基的分支，或拣选／还原的提交（短 hash）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subject: Option<String>,
    /// 變基的進度：[第幾個, 共幾個]。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step: Option<(u32, u32)>,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct FileChange {
    pub path: String,
    /// added / modified / deleted / renamed / untracked / conflicted
    pub kind: &'static str,
    pub added: u32,
    pub removed: u32,
    pub binary: bool,
    /// 改名前的路徑（只有 renamed）：提交或放弃這個檔案時要連原路徑一起處理。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from: Option<String>,
}

/// 「对比分支」：工作目錄相對預設分支分岔點（merge-base）的改動，也就是這個分支整體改了什麼
/// （已提交、暫存、未暫存一起算，加上還沒加入的新檔）。
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct BranchChanges {
    /// 拿來比較的分支（例如 origin/main 或 main）。
    pub base: String,
    /// 分岔點之後這個分支上的提交數。
    pub commits: u32,
    pub files: Vec<FileChange>,
    pub truncated: bool,
}

/// 唯讀執行一個 git 命令，傳回標準輸出；結束碼不是 0 時以標準錯誤的開頭當錯誤訊息。
pub(crate) async fn git(dir: &Path, args: &[&str]) -> Result<Vec<u8>> {
    git_within(Command::new("git"), dir, args, TIMEOUT).await
}

/// 同 [`git`]，最多等 `limit`（測試用來重現逾時）。
async fn git_within(
    mut command: Command,
    dir: &Path,
    args: &[&str],
    limit: Duration,
) -> Result<Vec<u8>> {
    let child = command
        .arg("-C")
        .arg(dir)
        .args(["-c", "core.quotepath=off", "-c", "color.ui=never"])
        .args(args)
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .output();
    let output = tokio::time::timeout(limit, child)
        .await
        .context("git 太久没有回应")??;
    if !output.status.success() {
        bail!(
            "{}",
            String::from_utf8_lossy(&output.stderr)
                .trim()
                .chars()
                .take(200)
                .collect::<String>()
        );
    }
    Ok(output.stdout)
}

/// 工作目錄相對 HEAD 的改動（暫存與未暫存一起算）加上還沒加入的新檔。專案是倉庫裡的子目錄時
/// 只看這個目錄，路徑也相對它（和預覽、檔案樹一致）。
///
/// 只有確定不在任何倉庫裡時才回 `repo: false`；逾時、倉庫損壞、權限不足等其他失敗回錯誤。若將逾時也當成 `repo: false`，機器負載高時狀態列會短暫誤顯示為一般資料夾。
/// 推送遇到錯誤時略過、HTTP 回錯誤，頁面沿用上一次的。
pub async fn status(dir: &Path) -> Result<Status> {
    status_within(Command::new("git"), dir, TIMEOUT).await
}

async fn status_within(command: Command, dir: &Path, limit: Duration) -> Result<Status> {
    let raw = match git_within(
        command,
        dir,
        &[
            "status",
            "--porcelain=v2",
            "--branch",
            "-z",
            "--untracked-files=all",
            "--",
            ".",
        ],
        limit,
    )
    .await
    {
        Ok(raw) => raw,
        Err(error) => {
            return if not_a_repository(dir, limit).await {
                Ok(Status::default())
            } else {
                Err(error)
            };
        }
    };
    let (git_dir, prefix) = locate(dir).await;
    let mut status = parse_status(&raw, &prefix);
    status.operation = git_dir.as_deref().and_then(operation);
    // 還沒有任何 commit 的倉庫沒有 HEAD：只列狀態，不算行數。
    if let Ok(numstat) = git(
        dir,
        &[
            "diff",
            "--relative",
            "--numstat",
            "-z",
            "--no-renames",
            "HEAD",
        ],
    )
    .await
    {
        apply_numstat(&mut status.files, &numstat);
    }
    count_untracked(dir, &mut status.files).await;
    Ok(status)
}

/// `git status` 失敗之後問 git 自己：這裡確定不在任何倉庫裡嗎？照 git 的找法（空的或不像 git 目錄的 `.git` 資料夾
/// 會略過繼續往上、換裝置時停止、`GIT_CEILING_DIRECTORIES`），不自行檢查 `.git` 目錄（例如上層若存在空的 `.git` 資料夾，只看目錄存在會誤判為倉庫）。這一次固定英文（`LC_ALL=C`、`LANGUAGE=C`），
/// 結束碼不是 0 而且標準錯誤寫 `not a git repository` 才算；逾時、dubious ownership、權限不足、倉庫損壞都不算，
/// 由呼叫端回錯誤。目錄已經不在時問最近一個還在的上層（在倉庫底下時照樣是錯誤）。
async fn not_a_repository(dir: &Path, limit: Duration) -> bool {
    let Some(at) = dir.ancestors().find(|folder| folder.is_dir()) else {
        return false;
    };
    let child = Command::new("git")
        .arg("-C")
        .arg(at)
        .args(["rev-parse", "--git-dir"])
        .env("LC_ALL", "C")
        .env("LANGUAGE", "C")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .output();
    let Ok(Ok(output)) = tokio::time::timeout(limit.min(NOT_REPOSITORY_LIMIT), child).await else {
        return false;
    };
    !output.status.success() && says_not_a_repository(&String::from_utf8_lossy(&output.stderr))
}

/// git 找不到倉庫時的那一句：`not a git repository (or any of the parent directories)`，跨檔案系統時是
/// `(or any parent up to mount point …)`；舊版 git 首字大寫（`Not a git repository`），所以不分大小寫。
/// `.git` 指向不存在的目錄（worktree 的主倉庫被移走、掛載暫時不在）時是 `not a git repository: /nonexistent/x`，
/// 那是倉庫壞了、不是「不是倉庫」，不算。
fn says_not_a_repository(stderr: &str) -> bool {
    stderr
        .to_lowercase()
        .contains("not a git repository (or any")
}

/// 這個目錄所屬倉庫的 .git 目錄（worktree 的在主倉庫底下）；不是倉庫時是 `None`。
pub async fn git_dir(dir: &Path) -> Option<std::path::PathBuf> {
    locate(dir).await.0
}

/// 倉庫的 .git 目錄，與專案目錄在倉庫裡的位置（例如 `web/`；就在倉庫根目錄時是空字串）。
/// porcelain 的路徑一律相對倉庫根目錄，要去掉這一段才是相對專案目錄的路徑。
async fn locate(dir: &Path) -> (Option<std::path::PathBuf>, String) {
    let Ok(raw) = git(dir, &["rev-parse", "--absolute-git-dir", "--show-prefix"]).await else {
        return (None, String::new());
    };
    let text = String::from_utf8_lossy(&raw);
    let mut lines = text.lines();
    let git_dir = lines
        .next()
        .filter(|line| !line.is_empty())
        .map(std::path::PathBuf::from);
    (git_dir, lines.next().unwrap_or_default().trim().to_string())
}

/// 停在一半的合併、變基、拣选或还原。`git am` 也用 rebase-apply，但它有 applying 檔，不算變基。
pub(crate) fn operation(git_dir: &Path) -> Option<Operation> {
    let read = |name: &str| std::fs::read_to_string(git_dir.join(name)).ok();
    let number = |name: &str| read(name).and_then(|text| text.trim().parse::<u32>().ok());
    for (folder, next, last) in [
        ("rebase-merge", "msgnum", "end"),
        ("rebase-apply", "next", "last"),
    ] {
        let base = git_dir.join(folder);
        if !base.is_dir() || base.join("applying").exists() {
            continue;
        }
        let subject = read(&format!("{folder}/head-name")).map(|name| {
            let name = name.trim();
            name.strip_prefix("refs/heads/").unwrap_or(name).to_string()
        });
        let step = number(&format!("{folder}/{next}")).zip(number(&format!("{folder}/{last}")));
        return Some(Operation {
            kind: "rebase",
            subject: subject.filter(|name| !name.is_empty() && name != "detached HEAD"),
            step,
        });
    }
    if git_dir.join("MERGE_HEAD").is_file() {
        return Some(Operation {
            kind: "merge",
            subject: read("MERGE_MSG").and_then(|message| merged_name(&message)),
            step: None,
        });
    }
    for (file, kind) in [
        ("CHERRY_PICK_HEAD", "cherry-pick"),
        ("REVERT_HEAD", "revert"),
    ] {
        if let Some(hash) = read(file) {
            return Some(Operation {
                kind,
                subject: Some(hash.trim().chars().take(7).collect()),
                step: None,
            });
        }
    }
    None
}

/// MERGE_MSG 第一行裡合併進來的名稱：Merge branch 'x'、Merge remote-tracking branch 'origin/x'。
fn merged_name(message: &str) -> Option<String> {
    let line = message.lines().next()?;
    let start = line.find('\'')? + 1;
    let end = start + line[start..].find('\'')?;
    (end > start).then(|| line[start..end].to_string())
}

/// 新檔沒有 git 給的行數：自己數（只數文字檔，單檔與總量都有上限），清單才有 +N，
/// 「已看」也才能在檔案又改了時自動取消。
async fn count_untracked(dir: &Path, files: &mut [FileChange]) {
    let targets: Vec<(usize, std::path::PathBuf)> = files
        .iter()
        .enumerate()
        .filter(|(_, file)| file.kind == "untracked")
        .map(|(index, file)| (index, dir.join(&file.path)))
        .collect();
    if targets.is_empty() {
        return;
    }
    let counted = tokio::task::spawn_blocking(move || {
        let mut budget = UNTRACKED_BUDGET;
        targets
            .into_iter()
            .map(|(index, path)| (index, count_lines(&path, &mut budget)))
            .collect::<Vec<_>>()
    })
    .await
    .unwrap_or_default();
    for (index, lines) in counted {
        match lines {
            Some(Some(lines)) => files[index].added = lines,
            Some(None) => files[index].binary = true,
            None => {}
        }
    }
}

/// 文字檔的行數（最後一行沒有換行也算）；二進位檔（開頭 8000 位元組裡有 NUL，和 git 的判斷
/// 一樣）是 Some(None)；太大、超出預算或讀不到時是 None。
fn count_lines(path: &Path, budget: &mut u64) -> Option<Option<u32>> {
    let metadata = std::fs::metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > UNTRACKED_FILE_LIMIT || metadata.len() > *budget {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    *budget = budget.saturating_sub(bytes.len() as u64);
    if bytes[..bytes.len().min(8000)].contains(&0) {
        return Some(None);
    }
    let newlines = bytes.iter().filter(|byte| **byte == b'\n').count();
    let lines = newlines + usize::from(!bytes.is_empty() && !bytes.ends_with(b"\n"));
    Some(Some(lines.try_into().unwrap_or(u32::MAX)))
}

/// 預設分支：origin/HEAD 指向的分支，否則依序找 origin/main、origin/master、main、master。
pub(crate) async fn base_branch(dir: &Path) -> Option<String> {
    if let Ok(raw) = git(
        dir,
        &["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"],
    )
    .await
    {
        let name = String::from_utf8_lossy(&raw).trim().to_string();
        if !name.is_empty() {
            return Some(name);
        }
    }
    for (reference, name) in [
        ("refs/remotes/origin/main", "origin/main"),
        ("refs/remotes/origin/master", "origin/master"),
        ("refs/heads/main", "main"),
        ("refs/heads/master", "master"),
    ] {
        if git(dir, &["rev-parse", "--verify", "-q", reference])
            .await
            .is_ok()
        {
            return Some(name.into());
        }
    }
    None
}

/// 分岔點：預設分支與 HEAD 的 merge-base。現在就在本地的預設分支上、找不到預設分支，
/// 或兩邊沒有共同的歷史時，沒有可以比較的對象。
async fn fork_point(dir: &Path) -> Option<(String, String)> {
    let base = base_branch(dir).await?;
    let head = git(dir, &["rev-parse", "--abbrev-ref", "HEAD"])
        .await
        .ok()?;
    if String::from_utf8_lossy(&head).trim() == base {
        return None;
    }
    let raw = git(dir, &["merge-base", &base, "HEAD"]).await.ok()?;
    let fork = String::from_utf8_lossy(&raw).trim().to_string();
    (!fork.is_empty()).then_some((base, fork))
}

/// 這個分支相對預設分支的分岔點（自身至少已有一個提交時）；沒有可比較的分支或尚無提交時是 `None`。
async fn active_branch_fork(dir: &Path) -> Option<(String, String, u32)> {
    let (base, fork) = fork_point(dir).await?;
    let commits = commits_since(dir, &fork).await;
    // 這個分支自己還沒有提交（例如在 main 上、和 origin/main 一致）：結果和「未提交的改动」一樣。
    (commits > 0).then_some((base, fork, commits))
}

/// 這個分支相對預設分支改了什麼；沒有可以比較的分支時是 None。
pub async fn branch(dir: &Path) -> Result<Option<BranchChanges>> {
    let Some((base, fork, commits)) = active_branch_fork(dir).await else {
        return Ok(None);
    };
    Ok(Some(changes_from(dir, base, &fork, commits).await?))
}

/// 方案比較：worktree 從 base 開出來之後整體改了什麼（已提交、沒提交的與新檔一起算，還沒提交也
/// 照算）。分岔點是 base 與 HEAD 的 merge-base（從 base 同步過也只算自己的改動）；base 不在了就用
/// 開出來時的提交。
pub async fn since(dir: &Path, base: &str, start: &str) -> Result<BranchChanges> {
    let fork = match git(dir, &["merge-base", base, "HEAD"]).await {
        Ok(raw) if !raw.trim_ascii().is_empty() => String::from_utf8_lossy(&raw).trim().to_string(),
        _ => start.to_string(),
    };
    let commits = commits_since(dir, &fork).await;
    changes_from(dir, base.to_string(), &fork, commits).await
}

/// 某個提交之後 HEAD 上有幾個提交。
async fn commits_since(dir: &Path, fork: &str) -> u32 {
    git(dir, &["rev-list", "--count", &format!("{fork}..HEAD")])
        .await
        .map(|raw| String::from_utf8_lossy(&raw).trim().parse().unwrap_or(0))
        .unwrap_or(0)
}

/// 工作目錄相對某個提交的改動（已提交、暫存、未暫存一起算，加上還沒加入的新檔）。
async fn changes_from(dir: &Path, base: String, fork: &str, commits: u32) -> Result<BranchChanges> {
    // --relative：專案是倉庫裡的子目錄時只看這個目錄，路徑也相對它。
    let names = git(
        dir,
        &[
            "diff",
            "--relative",
            "--name-status",
            "-z",
            "--no-renames",
            fork,
        ],
    )
    .await?;
    let numstat = git(
        dir,
        &[
            "diff",
            "--relative",
            "--numstat",
            "-z",
            "--no-renames",
            fork,
        ],
    )
    .await?;
    let untracked = git(dir, &["ls-files", "--others", "--exclude-standard", "-z"])
        .await
        .unwrap_or_default();
    let mut changes = BranchChanges {
        base,
        commits,
        files: Vec::new(),
        truncated: false,
    };
    let mut push = |path: String, kind: &'static str| {
        // 結尾是 / 的是內嵌的另一個倉庫，不是檔案。
        if path.is_empty() || path.ends_with('/') {
            return;
        }
        if changes.files.len() >= FILE_LIMIT {
            changes.truncated = true;
            return;
        }
        changes.files.push(FileChange {
            path,
            kind,
            added: 0,
            removed: 0,
            binary: false,
            from: None,
        });
    };
    // --name-status -z：狀態字母與路徑各佔一個 NUL 欄位（--no-renames 之後沒有原路徑欄）。
    let mut fields = names
        .split(|byte| *byte == 0)
        .map(|field| String::from_utf8_lossy(field).into_owned());
    while let Some(tag) = fields.next() {
        let Some(path) = fields.next() else { break };
        let kind = match tag.chars().next() {
            Some('A') => "added",
            Some('D') => "deleted",
            Some('U') => "conflicted",
            _ => "modified",
        };
        push(path, kind);
    }
    for path in untracked.split(|byte| *byte == 0) {
        push(String::from_utf8_lossy(path).into_owned(), "untracked");
    }
    apply_numstat(&mut changes.files, &numstat);
    count_untracked(dir, &mut changes.files).await;
    Ok(changes)
}

fn parse_status(raw: &[u8], prefix: &str) -> Status {
    let mut status = Status {
        repo: true,
        ..Status::default()
    };
    // 上游分支被刪掉時 git 只印 branch.upstream、不印 branch.ab：那就當作沒有上游。
    let mut compared = false;
    let mut fields = raw
        .split(|byte| *byte == 0)
        .map(|field| String::from_utf8_lossy(field).into_owned());
    while let Some(entry) = fields.next() {
        if let Some(oid) = entry.strip_prefix("# branch.oid ") {
            status.head = (oid != "(initial)").then(|| oid.to_string());
        } else if let Some(head) = entry.strip_prefix("# branch.head ") {
            status.branch = (head != "(detached)").then(|| head.to_string());
        } else if let Some(upstream) = entry.strip_prefix("# branch.upstream ") {
            status.upstream = Some(upstream.to_string());
        } else if let Some(ab) = entry.strip_prefix("# branch.ab ") {
            let mut parsed = 0;
            for part in ab.split_whitespace() {
                if let Some(ahead) = part.strip_prefix('+').and_then(|n| n.parse().ok()) {
                    status.ahead = ahead;
                    parsed += 1;
                } else if let Some(behind) = part.strip_prefix('-').and_then(|n| n.parse().ok()) {
                    status.behind = behind;
                    parsed += 1;
                }
            }
            compared = parsed == 2;
        } else if entry.starts_with("# ") || entry.is_empty() {
            continue;
        } else {
            let mut parts = entry.splitn(2, ' ');
            let tag = parts.next().unwrap_or_default();
            let rest = parts.next().unwrap_or_default();
            let mut from = None;
            let (kind, path) = match tag {
                // 1 XY sub mH mI mW hH hI path
                "1" => (
                    ordinary(rest),
                    rest.splitn(8, ' ').nth(7).unwrap_or_default().to_string(),
                ),
                // 2 XY sub mH mI mW hH hI Xscore path（原路徑在下一個 NUL 欄位）
                "2" => {
                    let path = rest.splitn(9, ' ').nth(8).unwrap_or_default().to_string();
                    from = fields
                        .next()
                        .and_then(|original| original.strip_prefix(prefix).map(str::to_string));
                    ("renamed", path)
                }
                "u" => (
                    "conflicted",
                    rest.splitn(10, ' ').nth(9).unwrap_or_default().to_string(),
                ),
                "?" => ("untracked", rest.to_string()),
                _ => continue,
            };
            // 去掉專案目錄在倉庫裡的前綴；結尾是 / 的是內嵌的另一個倉庫，不是檔案。
            let Some(path) = path.strip_prefix(prefix).map(str::to_string) else {
                continue;
            };
            if path.is_empty() || path.ends_with('/') {
                continue;
            }
            if status.files.len() >= FILE_LIMIT {
                status.truncated = true;
                continue;
            }
            status.files.push(FileChange {
                path,
                kind,
                added: 0,
                removed: 0,
                binary: false,
                from,
            });
        }
    }
    if !compared {
        status.upstream = None;
    }
    status
}

/// XY 兩欄（暫存區、工作目錄）合起來看是新增、刪除還是修改。
fn ordinary(rest: &str) -> &'static str {
    let xy = rest.split(' ').next().unwrap_or_default();
    if xy.contains('A') {
        "added"
    } else if xy.contains('D') {
        "deleted"
    } else {
        "modified"
    }
}

fn apply_numstat(files: &mut [FileChange], raw: &[u8]) {
    for entry in raw.split(|byte| *byte == 0) {
        let line = String::from_utf8_lossy(entry);
        let mut parts = line.splitn(3, '\t');
        let (Some(added), Some(removed), Some(path)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        let path = path.trim_start_matches('\n');
        if let Some(file) = files.iter_mut().find(|file| file.path == path) {
            file.binary = added == "-";
            file.added = added.parse().unwrap_or(0);
            file.removed = removed.parse().unwrap_or(0);
        }
    }
}

/// 單一檔案的正規化相對路徑（以 `/` 分隔，拒絕空字串、絕對路徑、目錄結尾、`.` 與 `..`）。
fn valid_relative_path(path: &str) -> bool {
    !path.is_empty()
        && !path.contains('\0')
        && !path.starts_with('/')
        && !path.ends_with('/')
        && !(cfg!(windows) && path.contains('\\'))
        && path
            .split('/')
            .all(|part| !part.is_empty() && part != "." && part != "..")
        && Path::new(path)
            .components()
            .all(|part| matches!(part, std::path::Component::Normal(_)))
}

/// 只查詢單一檔案在工作目錄相對 HEAD 的狀態種類，避免掃描整個倉庫與所有未追蹤資料夾。
async fn path_status_kind(dir: &Path, path: &str) -> Result<Option<&'static str>> {
    if !valid_relative_path(path) {
        return Ok(None);
    }
    let raw = match git(
        dir,
        &[
            "--literal-pathspecs",
            "status",
            "--porcelain=v2",
            "-z",
            "--untracked-files=all",
            "--",
            path,
        ],
    )
    .await
    {
        Ok(raw) => raw,
        Err(error) => {
            return if not_a_repository(dir, TIMEOUT).await {
                Ok(None)
            } else {
                Err(error)
            };
        }
    };
    if raw.is_empty() {
        return Ok(None);
    }
    let (_, prefix) = locate(dir).await;
    let parsed = parse_status(&raw, &prefix);
    Ok(parsed
        .files
        .into_iter()
        .find(|file| file.path == path)
        .map(|file| file.kind))
}

/// 只查詢單一檔案相對分岔點 `fork` 的改動種類，避免全倉 `--numstat` 與全倉未追蹤列舉。
async fn branch_path_kind(dir: &Path, fork: &str, path: &str) -> Result<Option<&'static str>> {
    if !valid_relative_path(path) {
        return Ok(None);
    }
    let names = git(
        dir,
        &[
            "--literal-pathspecs",
            "diff",
            "--relative",
            "--name-status",
            "-z",
            "--no-renames",
            fork,
            "--",
            path,
        ],
    )
    .await?;
    let mut fields = names
        .split(|byte| *byte == 0)
        .map(|field| String::from_utf8_lossy(field));
    while let Some(tag) = fields.next() {
        let Some(item_path) = fields.next() else {
            break;
        };
        if item_path == path {
            let kind = match tag.chars().next() {
                Some('A') => "added",
                Some('D') => "deleted",
                Some('U') => "conflicted",
                _ => "modified",
            };
            return Ok(Some(kind));
        }
    }
    let untracked = git(
        dir,
        &[
            "--literal-pathspecs",
            "ls-files",
            "--others",
            "--exclude-standard",
            "-z",
            "--",
            path,
        ],
    )
    .await
    .unwrap_or_default();
    let is_untracked = untracked
        .split(|byte| *byte == 0)
        .any(|entry| entry == path.as_bytes());
    Ok(is_untracked.then_some("untracked"))
}

/// 一個檔案相對 HEAD 的 unified diff；還沒加入的新檔整個當成新增。路徑必須在改動清單裡。
pub async fn diff(dir: &Path, path: &str) -> Result<(String, bool)> {
    let Some(kind) = path_status_kind(dir, path).await? else {
        bail!("这个文件没有改动");
    };
    let raw = if kind == "untracked" {
        untracked_diff(dir, path).await?
    } else {
        git(
            dir,
            &[
                "--literal-pathspecs",
                "diff",
                "--no-color",
                "--no-ext-diff",
                "--relative",
                "HEAD",
                "--",
                path,
            ],
        )
        .await?
    };
    Ok(clip(raw))
}

/// 一個檔案相對預設分支分岔點的 diff（「对比分支」）。路徑必須在這個分支的改動清單裡。
pub async fn branch_diff(dir: &Path, path: &str) -> Result<(String, bool)> {
    let Some((_, fork, _)) = active_branch_fork(dir).await else {
        bail!("没有可以对比的分支");
    };
    let Some(kind) = branch_path_kind(dir, &fork, path).await? else {
        bail!("这个文件没有改动");
    };
    let raw = if kind == "untracked" {
        untracked_diff(dir, path).await?
    } else {
        git(
            dir,
            &[
                "--literal-pathspecs",
                "diff",
                "--no-color",
                "--no-ext-diff",
                "--relative",
                &fork,
                "--",
                path,
            ],
        )
        .await?
    };
    Ok(clip(raw))
}

/// 還沒加入的新檔整個當成新增。--no-index 有差異時結束碼是 1，不能當錯誤。
async fn untracked_diff(dir: &Path, path: &str) -> Result<Vec<u8>> {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "core.quotepath=off",
            "--literal-pathspecs",
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-index",
            "--",
            "/dev/null",
            path,
        ])
        .env("GIT_OPTIONAL_LOCKS", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output();
    Ok(tokio::time::timeout(TIMEOUT, output)
        .await
        .context("git 太久没有回应")??
        .stdout)
}

/// diff 文字超過上限時截斷並標示。
fn clip(raw: Vec<u8>) -> (String, bool) {
    let truncated = raw.len() > DIFF_LIMIT;
    let text = String::from_utf8_lossy(&raw[..raw.len().min(DIFF_LIMIT)]).into_owned();
    (text, truncated)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn porcelain_v2_and_numstat_become_file_changes() {
        let raw = b"# branch.oid abc\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0\
1 .M N... 100644 100644 100644 aaa bbb web/src/App.tsx\0\
1 A. N... 000000 100644 100644 000 ccc docs/new file.md\0\
2 R. N... 100644 100644 100644 ddd eee R100 src/next.rs\0src/old.rs\0\
? notes/todo.txt\0";
        let mut status = parse_status(raw, "");
        apply_numstat(
            &mut status.files,
            b"12\t3\tweb/src/App.tsx\x005\t0\tdocs/new file.md\x00-\t-\tsrc/next.rs\x00",
        );
        assert_eq!(status.branch.as_deref(), Some("main"));
        assert_eq!(status.upstream.as_deref(), Some("origin/main"));
        assert_eq!((status.ahead, status.behind), (2, 1));
        let shown: Vec<_> = status
            .files
            .iter()
            .map(|file| {
                (
                    file.path.as_str(),
                    file.kind,
                    file.added,
                    file.removed,
                    file.binary,
                )
            })
            .collect();
        assert_eq!(
            shown,
            [
                ("web/src/App.tsx", "modified", 12, 3, false),
                ("docs/new file.md", "added", 5, 0, false),
                ("src/next.rs", "renamed", 0, 0, true),
                ("notes/todo.txt", "untracked", 0, 0, false),
            ]
        );
    }

    #[test]
    fn strips_the_project_prefix_and_drops_a_gone_upstream() {
        let raw = b"# branch.head main\0# branch.upstream origin/gone\0\
1 .M N... 100644 100644 100644 aaa bbb web/src/App.tsx\0\
? web/vendor/lib/\0\
? web/notes.md\0";
        let status = parse_status(raw, "web/");
        // 上游已經刪掉（沒有 branch.ab）：當作沒有上游，不顯示「同步」。
        assert_eq!(status.upstream, None);
        let paths: Vec<_> = status.files.iter().map(|file| file.path.as_str()).collect();
        assert_eq!(paths, ["src/App.tsx", "notes.md"]);
    }

    #[tokio::test]
    async fn a_project_inside_a_repository_sees_only_its_own_files() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        run(root, &["init", "-q", "-b", "main"]);
        for path in ["app/a.txt", "other/b.txt"] {
            std::fs::create_dir_all(root.join(path).parent().unwrap()).unwrap();
            std::fs::write(root.join(path), "one\n").unwrap();
        }
        run(root, &["add", "."]);
        run(root, &["commit", "-q", "-m", "init"]);
        run(root, &["checkout", "-q", "-b", "feature"]);
        std::fs::write(root.join("app/a.txt"), "two\n").unwrap();
        std::fs::write(root.join("other/b.txt"), "two\n").unwrap();
        run(root, &["commit", "-q", "-am", "both"]);
        std::fs::write(root.join("app/a.txt"), "three\n").unwrap();
        std::fs::write(root.join("other/b.txt"), "three\n").unwrap();
        std::fs::write(root.join("app/new.txt"), "x\ny").unwrap();
        let app = root.join("app");
        let status = status(&app).await.unwrap();
        let shown: Vec<_> = status
            .files
            .iter()
            .map(|file| (file.path.as_str(), file.kind, file.added, file.removed))
            .collect();
        assert_eq!(
            shown,
            [("a.txt", "modified", 1, 1), ("new.txt", "untracked", 2, 0)]
        );
        let (patch, _) = diff(&app, "a.txt").await.unwrap();
        assert!(patch.contains("-two") && patch.contains("+three"));
        let changes = branch(&app).await.unwrap().unwrap();
        let shown: Vec<_> = changes
            .files
            .iter()
            .map(|file| (file.path.as_str(), file.kind))
            .collect();
        assert_eq!(shown, [("a.txt", "modified"), ("new.txt", "untracked")]);
        let (patch, _) = branch_diff(&app, "a.txt").await.unwrap();
        assert!(patch.contains("-one") && patch.contains("+three"));
    }

    #[tokio::test]
    async fn reads_a_real_repository() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        let run = |args: &[&str]| {
            assert!(std::process::Command::new("git")
                .arg("-C")
                .arg(dir)
                .args(args)
                .env("GIT_AUTHOR_NAME", "t")
                .env("GIT_AUTHOR_EMAIL", "t@example.com")
                .env("GIT_COMMITTER_NAME", "t")
                .env("GIT_COMMITTER_EMAIL", "t@example.com")
                .status()
                .unwrap()
                .success());
        };
        run(&["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        run(&["add", "a.txt"]);
        run(&["commit", "-q", "-m", "init"]);
        std::fs::write(dir.join("a.txt"), "one\nthree\n").unwrap();
        std::fs::write(dir.join("b.txt"), "new\n").unwrap();
        let status = status(dir).await.unwrap();
        assert!(status.repo);
        assert_eq!(status.branch.as_deref(), Some("main"));
        let a = status
            .files
            .iter()
            .find(|file| file.path == "a.txt")
            .unwrap();
        assert_eq!((a.kind, a.added, a.removed), ("modified", 1, 1));
        // 新檔沒有 git 的行數：自己數。
        let b = status
            .files
            .iter()
            .find(|file| file.path == "b.txt")
            .unwrap();
        assert_eq!((b.kind, b.added, b.binary), ("untracked", 1, false));
        let (patch, truncated) = diff(dir, "a.txt").await.unwrap();
        assert!(patch.contains("-two") && patch.contains("+three") && !truncated);
        let (patch, _) = diff(dir, "b.txt").await.unwrap();
        assert!(patch.contains("+new"));
        assert!(diff(dir, "../etc/passwd").await.is_err());
        // 沒有上游：不寫 upstream。
        assert_eq!(status.upstream, None);
        let plain = tempfile::tempdir().unwrap();
        assert!(!super::status(plain.path()).await.unwrap().repo);
        assert_eq!(branch(plain.path()).await.unwrap(), None);
    }

    /// 讀取失敗不等於不是倉庫：照 git 自己的判斷，不在任何倉庫裡才回 `repo: false`；倉庫損壞、
    /// dubious ownership、逾時回錯誤，推送與頁面才不會把分支換成資料夾。
    #[tokio::test]
    async fn only_a_folder_outside_any_repository_is_not_a_repository() {
        let plain = tempfile::tempdir().unwrap();
        let nested = plain.path().join("a/b");
        std::fs::create_dir_all(&nested).unwrap();
        assert!(!super::status(&nested).await.unwrap().repo);
        // 不存在的目錄：問還在的上層，一樣不在倉庫裡。
        assert!(
            !super::status(&plain.path().join("gone"))
                .await
                .unwrap()
                .repo
        );

        // 上層只有一個空的 .git 資料夾：git 不當它是倉庫，照樣回傳 repo: false。
        let empty = tempfile::tempdir().unwrap();
        std::fs::create_dir(empty.path().join(".git")).unwrap();
        let below = empty.path().join("project");
        std::fs::create_dir_all(&below).unwrap();
        assert!(!super::status(&below).await.unwrap().repo);
        assert!(!super::status(empty.path()).await.unwrap().repo);

        // 倉庫損壞（.git 是一個空檔，git 認得是 gitfile 但讀不了）：回錯誤；底下的子目錄也一樣。
        let broken = tempfile::tempdir().unwrap();
        std::fs::write(broken.path().join(".git"), "").unwrap();
        assert!(super::status(broken.path()).await.is_err());
        let inside = broken.path().join("src");
        std::fs::create_dir_all(&inside).unwrap();
        assert!(super::status(&inside).await.is_err());

        // 好的倉庫：照常；逾時回錯誤，不回 repo: false。
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        run(dir, &["init", "-q", "-b", "main"]);
        assert!(super::status(dir).await.unwrap().repo);
        // timeout 會先輪詢子程序；即使暫停 Tokio 時鐘，真正的 git 仍可能先結束。
        // 只替換 status 的程序，錯誤後的 rev-parse 仍查真實倉庫。exec 讓 kill_on_drop 直接終止 sleep。
        let mut slow = Command::new("sh");
        slow.args(["-c", "exec sleep 30", "git"]);
        let late = super::status_within(slow, dir, Duration::from_millis(20)).await;
        assert_eq!(late.unwrap_err().to_string(), "git 太久没有回应");
    }

    /// 只認找不到倉庫的那一句。
    #[test]
    fn only_the_no_repository_sentence_means_not_a_repository() {
        assert!(super::says_not_a_repository(
            "fatal: not a git repository (or any of the parent directories): .git"
        ));
        assert!(super::says_not_a_repository(
            "fatal: Not a git repository (or any of the parent directories): .git"
        ));
        assert!(super::says_not_a_repository(
            "fatal: not a git repository (or any parent up to mount point /mnt)\nStopping at filesystem boundary"
        ));
        assert!(!super::says_not_a_repository(
            "fatal: not a git repository: /nonexistent/x"
        ));
        assert!(!super::says_not_a_repository(
            "fatal: detected dubious ownership in repository at '/srv/x'"
        ));
        assert!(!super::says_not_a_repository(
            "fatal: invalid gitfile format: .git"
        ));
    }

    /// `.git` 是指向不存在目錄的 gitfile（worktree 的主倉庫被移走）：倉庫壞了，回錯誤，不畫成資料夾。
    #[tokio::test]
    async fn a_worktree_whose_main_repository_is_gone_is_an_error() {
        let directory = tempfile::tempdir().unwrap();
        std::fs::write(
            directory.path().join(".git"),
            format!("gitdir: {}\n", directory.path().join("gone/x").display()),
        )
        .unwrap();
        assert!(super::status(directory.path()).await.is_err());
    }

    /// dubious ownership（倉庫屬於別的使用者、沒有列進 safe.directory）：git 拒絕讀，但這裡是倉庫，回錯誤。
    /// 要改檔案的擁有者，不是 root 時略過。
    // 改檔案的擁有者（lchown，只有 Unix）。
    #[cfg(unix)]
    #[tokio::test]
    async fn a_repository_owned_by_someone_else_is_an_error_not_a_folder() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path().join("theirs");
        std::fs::create_dir_all(&dir).unwrap();
        run(&dir, &["init", "-q", "-b", "main"]);
        let mut owned = vec![dir.clone()];
        for entry in walk(&dir) {
            owned.push(entry);
        }
        if owned
            .iter()
            .any(|path| std::os::unix::fs::lchown(path, Some(65534), Some(65534)).is_err())
        {
            return;
        }
        // 確認這台的 git 真的拒絕（有些環境把 safe.directory 設成 *）；不拒絕就沒有可測的。
        let refused = !std::process::Command::new("git")
            .arg("-C")
            .arg(&dir)
            .args(["rev-parse", "--git-dir"])
            .stderr(Stdio::null())
            .stdout(Stdio::null())
            .status()
            .unwrap()
            .success();
        if refused {
            assert!(super::status(&dir).await.is_err());
        }
    }

    /// 目錄底下所有的檔案與資料夾（測試改擁有者用）。
    // 只給改擁有者的測試用（lchown，只有 Unix）。
    #[cfg(unix)]
    fn walk(dir: &Path) -> Vec<std::path::PathBuf> {
        let mut found = Vec::new();
        for entry in std::fs::read_dir(dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() && !path.is_symlink() {
                found.extend(walk(&path));
            }
            found.push(path);
        }
        found
    }

    /// 測試用的 git：固定作者，失敗時直接讓測試失敗。
    fn run(dir: &Path, args: &[&str]) {
        assert!(std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .stdout(Stdio::null())
            .status()
            .unwrap()
            .success());
    }

    #[tokio::test]
    async fn compares_a_branch_with_its_fork_point() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        run(dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        std::fs::write(dir.join("gone.txt"), "bye\n").unwrap();
        run(dir, &["add", "."]);
        run(dir, &["commit", "-q", "-m", "init"]);
        // 就在預設分支本身：沒有可比的對象（未提交的改動已由 status 呈現）。
        assert_eq!(branch(dir).await.unwrap(), None);

        run(dir, &["checkout", "-q", "-b", "feature"]);
        // 分支自己還沒有提交：和「未提交的改动」一樣，不另外列。
        assert_eq!(branch(dir).await.unwrap(), None);
        std::fs::write(dir.join("a.txt"), "one\nthree\n").unwrap();
        run(dir, &["rm", "-q", "gone.txt"]);
        run(dir, &["commit", "-q", "-am", "change"]);
        // 分岔之後 main 又往前走：不影響這個分支的改動。
        run(dir, &["checkout", "-q", "main"]);
        std::fs::write(dir.join("later.txt"), "main only\n").unwrap();
        run(dir, &["add", "later.txt"]);
        run(dir, &["commit", "-q", "-m", "later"]);
        run(dir, &["checkout", "-q", "feature"]);
        // 未提交的改動與新檔也算在內。
        std::fs::write(dir.join("b.txt"), "new\n").unwrap();
        std::fs::write(dir.join("a.txt"), "one\nthree\nfour\n").unwrap();

        let changes = branch(dir).await.unwrap().unwrap();
        assert_eq!((changes.base.as_str(), changes.commits), ("main", 1));
        let shown: Vec<_> = changes
            .files
            .iter()
            .map(|file| (file.path.as_str(), file.kind, file.added, file.removed))
            .collect();
        assert_eq!(
            shown,
            [
                ("a.txt", "modified", 2, 1),
                ("gone.txt", "deleted", 0, 1),
                ("b.txt", "untracked", 1, 0),
            ]
        );
        let (patch, _) = branch_diff(dir, "a.txt").await.unwrap();
        assert!(patch.contains("-two") && patch.contains("+three") && patch.contains("+four"));
        let (patch, _) = branch_diff(dir, "b.txt").await.unwrap();
        assert!(patch.contains("+new"));
        assert!(branch_diff(dir, "later.txt").await.is_err());
    }

    #[tokio::test]
    async fn a_plan_counts_everything_since_it_branched_off() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        run(dir, &["init", "-q", "-b", "main"]);
        std::fs::write(dir.join("a.txt"), "one\n").unwrap();
        run(dir, &["add", "."]);
        run(dir, &["commit", "-q", "-m", "init"]);
        run(dir, &["checkout", "-q", "-b", "tap/plan-a"]);
        let start = String::from_utf8(git(dir, &["rev-parse", "HEAD"]).await.unwrap()).unwrap();
        let start = start.trim();
        let shown = |changes: &BranchChanges| -> Vec<(String, &'static str, u32, u32)> {
            changes
                .files
                .iter()
                .map(|file| (file.path.clone(), file.kind, file.added, file.removed))
                .collect()
        };

        // 還沒提交也算（「对比分支」這時沒有東西可比）。
        std::fs::write(dir.join("a.txt"), "two\n").unwrap();
        std::fs::write(dir.join("b.txt"), "new\nfile\n").unwrap();
        assert_eq!(branch(dir).await.unwrap(), None);
        let changes = since(dir, "main", start).await.unwrap();
        assert_eq!((changes.base.as_str(), changes.commits), ("main", 0));
        assert_eq!(
            shown(&changes),
            [
                ("a.txt".to_string(), "modified", 1, 1),
                ("b.txt".to_string(), "untracked", 2, 0)
            ]
        );

        // 提交之後，base 又往前走、同步過來：只算這個方案自己的改動。
        run(dir, &["add", "."]);
        run(dir, &["commit", "-q", "-m", "plan"]);
        run(dir, &["checkout", "-q", "main"]);
        std::fs::write(dir.join("later.txt"), "main only\n").unwrap();
        run(dir, &["add", "later.txt"]);
        run(dir, &["commit", "-q", "-m", "later"]);
        run(dir, &["checkout", "-q", "tap/plan-a"]);
        run(dir, &["merge", "-q", "--no-edit", "main"]);
        let changes = since(dir, "main", start).await.unwrap();
        // 自己的提交加上同步時的合併提交。
        assert_eq!(changes.commits, 2);
        assert_eq!(
            shown(&changes),
            [
                ("a.txt".to_string(), "modified", 1, 1),
                ("b.txt".to_string(), "added", 2, 0)
            ]
        );

        // base 不在了：從開出來時的提交算。
        run(dir, &["branch", "-q", "-D", "main"]);
        let changes = since(dir, "main", start).await.unwrap();
        let paths: Vec<_> = changes
            .files
            .iter()
            .map(|file| file.path.as_str())
            .collect();
        assert_eq!(paths, ["a.txt", "b.txt", "later.txt"]);
    }

    #[tokio::test]
    async fn single_path_diff_and_branch_diff_cover_modified_staged_untracked_deleted_clean_and_subdir(
    ) {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        run(root, &["init", "-q", "-b", "main"]);
        for (rel, body) in [
            ("app/mod.txt", "v1\n"),
            ("app/staged.txt", "s1\n"),
            ("app/del_work.txt", "bye1\n"),
            ("app/del_staged.txt", "bye2\n"),
            ("app/clean.txt", "same\n"),
            ("app/routes/[id]/page.tsx", "old_route\n"),
            ("other/outside.txt", "out1\n"),
        ] {
            let full = root.join(rel);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(full, body).unwrap();
        }
        run(root, &["add", "."]);
        run(root, &["commit", "-q", "-m", "init"]);

        // 在預設分支上尚無分岔：branch_diff 回「没有可以对比的分支」。
        assert_eq!(
            branch_diff(root, "app/mod.txt")
                .await
                .unwrap_err()
                .to_string(),
            "没有可以对比的分支"
        );

        run(root, &["checkout", "-q", "-b", "feature"]);
        std::fs::write(root.join("app/mod.txt"), "v2_committed\n").unwrap();
        run(root, &["commit", "-q", "-am", "branch commit"]);

        // 工作區與暫存區的各種狀態：未暫存修改、已暫存修改、已暫存新增、工作區刪除、暫存區刪除、未追蹤（含萬用字元檔名）。
        std::fs::write(root.join("app/mod.txt"), "v3_worktree\n").unwrap();
        std::fs::write(root.join("app/staged.txt"), "s2_staged\n").unwrap();
        run(root, &["add", "app/staged.txt"]);
        std::fs::write(root.join("app/added.txt"), "brand_new_staged\n").unwrap();
        run(root, &["add", "app/added.txt"]);
        std::fs::remove_file(root.join("app/del_work.txt")).unwrap();
        run(root, &["rm", "-q", "app/del_staged.txt"]);
        std::fs::write(root.join("app/untracked.txt"), "fresh_untracked\n").unwrap();
        std::fs::write(root.join("app/routes/[id]/page.tsx"), "new_route\n").unwrap();
        std::fs::write(root.join("app/routes/[id]/extra.tsx"), "untracked_route\n").unwrap();
        std::fs::write(root.join("other/outside.txt"), "out2\n").unwrap();

        let app = root.join("app");

        // 1. 子目錄工作區相對 HEAD 的 diff：
        let (p_mod, _) = diff(&app, "mod.txt").await.unwrap();
        assert!(p_mod.contains("-v2_committed") && p_mod.contains("+v3_worktree"));
        let (p_staged, _) = diff(&app, "staged.txt").await.unwrap();
        assert!(p_staged.contains("-s1") && p_staged.contains("+s2_staged"));
        let (p_added, _) = diff(&app, "added.txt").await.unwrap();
        assert!(p_added.contains("+brand_new_staged"));
        let (p_del_w, _) = diff(&app, "del_work.txt").await.unwrap();
        assert!(p_del_w.contains("-bye1"));
        let (p_del_s, _) = diff(&app, "del_staged.txt").await.unwrap();
        assert!(p_del_s.contains("-bye2"));
        let (p_unt, _) = diff(&app, "untracked.txt").await.unwrap();
        assert!(p_unt.contains("+fresh_untracked"));
        let (p_br_mod, _) = diff(&app, "routes/[id]/page.tsx").await.unwrap();
        assert!(p_br_mod.contains("-old_route") && p_br_mod.contains("+new_route"));
        let (p_br_unt, _) = diff(&app, "routes/[id]/extra.tsx").await.unwrap();
        assert!(p_br_unt.contains("+untracked_route"));

        // 未改動檔案、目錄本身、子目錄外檔案與非法路徑皆回「这个文件没有改动」。
        for bad in [
            "clean.txt",
            "missing.txt",
            "routes",
            "routes/[id]",
            "./mod.txt",
            "../other/outside.txt",
            "/etc/passwd",
            "",
        ] {
            assert_eq!(
                diff(&app, bad).await.unwrap_err().to_string(),
                "这个文件没有改动",
                "diff should reject {bad:?}"
            );
        }

        // 2. 子目錄相對分岔點的 branch_diff（涵蓋已提交＋未提交合併差異、刪除、新檔與乾淨檔案拒絕）：
        let (b_mod, _) = branch_diff(&app, "mod.txt").await.unwrap();
        assert!(b_mod.contains("-v1") && b_mod.contains("+v3_worktree"));
        let (b_staged, _) = branch_diff(&app, "staged.txt").await.unwrap();
        assert!(b_staged.contains("-s1") && b_staged.contains("+s2_staged"));
        let (b_added, _) = branch_diff(&app, "added.txt").await.unwrap();
        assert!(b_added.contains("+brand_new_staged"));
        let (b_del_w, _) = branch_diff(&app, "del_work.txt").await.unwrap();
        assert!(b_del_w.contains("-bye1"));
        let (b_del_s, _) = branch_diff(&app, "del_staged.txt").await.unwrap();
        assert!(b_del_s.contains("-bye2"));
        let (b_unt, _) = branch_diff(&app, "untracked.txt").await.unwrap();
        assert!(b_unt.contains("+fresh_untracked"));
        let (b_br_mod, _) = branch_diff(&app, "routes/[id]/page.tsx").await.unwrap();
        assert!(b_br_mod.contains("-old_route") && b_br_mod.contains("+new_route"));
        let (b_br_unt, _) = branch_diff(&app, "routes/[id]/extra.tsx").await.unwrap();
        assert!(b_br_unt.contains("+untracked_route"));

        for bad in [
            "clean.txt",
            "missing.txt",
            "routes",
            "./mod.txt",
            "../other/outside.txt",
            "",
        ] {
            assert_eq!(
                branch_diff(&app, bad).await.unwrap_err().to_string(),
                "这个文件没有改动",
                "branch_diff should reject {bad:?}"
            );
        }

        // 倉庫根目錄同樣可查其他子目錄的檔案。
        let (root_out, _) = diff(root, "other/outside.txt").await.unwrap();
        assert!(root_out.contains("-out1") && root_out.contains("+out2"));
    }
}
