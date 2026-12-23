//! 「Git」分頁的提交圖：分批讀 `git log --date-order`（線道在前端算），單一提交的詳情、改了哪些
//! 檔案，以及提交裡某個檔案的 diff。都在工作樹的根目錄執行，路徑相對倉庫根目錄。

use super::cmd::{self, GitError, Kind, Opts, Repo};
use super::FileChange;
use serde::{Deserialize, Serialize};
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, BufReader};

/// 每批最多幾個提交。
pub const PAGE_LIMIT: usize = 500;
/// 一個提交最多列幾個檔案。
const FILE_LIMIT: usize = 400;
const DIFF_LIMIT: usize = 256 * 1024;
/// 欄位以 0x1f 分隔，提交之間以 NUL 分隔（-z）。
pub const FORMAT: &str = "--format=%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%D%x1f%s";

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Commit {
    pub hash: String,
    pub parents: Vec<String>,
    pub author: String,
    pub email: String,
    /// 作者時間（Unix 秒）。
    pub at: i64,
    pub refs: Vec<RefLabel>,
    pub subject: String,
}

/// 提交上的分支、標籤小膠囊。
#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct RefLabel {
    pub name: String,
    /// head（游離的 HEAD）/ local / remote / tag
    pub kind: &'static str,
    /// HEAD 指著的分支。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub current: bool,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Page {
    pub commits: Vec<Commit>,
    /// 後面還有。
    pub more: bool,
}

/// 看哪些分支的歷史。
#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Default)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    #[default]
    All,
    Current,
    Local,
    Remote,
}

impl Scope {
    /// 交給 git log 的起點；不用 --all，免得 refs/stash 這類內部的提交混進圖裡。
    fn revisions(self) -> &'static [&'static str] {
        match self {
            Scope::All => &["--branches", "--remotes", "--tags", "HEAD"],
            Scope::Current => &["HEAD"],
            Scope::Local => &["--branches", "HEAD"],
            Scope::Remote => &["--remotes"],
        }
    }
}

/// 一批提交：跳過前 skip 個、最多 limit 個。有搜尋字時在這裡比對說明、作者與 hash 開頭
/// （不分大小寫，每個字都要出現），跳過與數量都以符合的提交計算。
pub async fn page(
    repo: &Repo,
    scope: Scope,
    query: &str,
    skip: usize,
    limit: usize,
) -> Result<Page, GitError> {
    let limit = limit.clamp(1, PAGE_LIMIT);
    let words: Vec<String> = query.split_whitespace().map(str::to_lowercase).collect();
    let mut args: Vec<String> = ["log", "--date-order", "--decorate=full", "-z", FORMAT]
        .into_iter()
        .map(str::to_string)
        .collect();
    if words.is_empty() {
        args.push(format!("--skip={skip}"));
        args.push(format!("--max-count={}", limit + 1));
    }
    args.extend(scope.revisions().iter().map(|arg| arg.to_string()));
    args.push("--".into());

    let mut command = cmd::command(&repo.top, Opts::read());
    command.args(&args).stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| GitError::new(Kind::Other, format!("执行 git 失败：{error}")))?;
    let stdout = child.stdout.take().expect("piped stdout");
    let read = async {
        let mut reader = BufReader::new(stdout);
        let mut record = Vec::new();
        let mut commits = Vec::new();
        let mut matched = 0;
        let mut more = false;
        loop {
            record.clear();
            if reader.read_until(0, &mut record).await.unwrap_or(0) == 0 {
                break;
            }
            if record.last() == Some(&0) {
                record.pop();
            }
            let Some(commit) = parse_record(&String::from_utf8_lossy(&record)) else {
                continue;
            };
            if !words.is_empty() {
                if !matches(&commit, &words) {
                    continue;
                }
                matched += 1;
                if matched <= skip {
                    continue;
                }
            }
            if commits.len() == limit {
                more = true;
                break;
            }
            commits.push(commit);
        }
        (commits, more)
    };
    let (commits, more) = tokio::time::timeout(cmd::LOCAL, read)
        .await
        .map_err(|_| GitError::new(Kind::Timeout, "git 太久没有回应"))?;
    if more {
        // 夠了：不必等 git 把剩下的歷史印完。
        let _ = child.start_kill();
        let _ = child.wait().await;
        return Ok(Page { commits, more });
    }
    let output = child
        .wait_with_output()
        .await
        .map_err(|error| GitError::new(Kind::Other, format!("执行 git 失败：{error}")))?;
    if !output.status.success() && commits.is_empty() {
        // 還沒有任何提交（HEAD 解析不了）：空的提交圖，不是錯誤。
        let head = cmd::output(
            &repo.top,
            ["rev-parse", "--verify", "--quiet", "HEAD"],
            Opts::read(),
        )
        .await?;
        if !head.success {
            return Ok(Page {
                commits: Vec::new(),
                more: false,
            });
        }
        return Err(GitError::from_stderr(&String::from_utf8_lossy(
            &output.stderr,
        )));
    }
    Ok(Page { commits, more })
}

fn matches(commit: &Commit, words: &[String]) -> bool {
    let subject = commit.subject.to_lowercase();
    let author = format!("{} {}", commit.author, commit.email).to_lowercase();
    words.iter().all(|word| {
        subject.contains(word.as_str())
            || author.contains(word.as_str())
            || commit.hash.starts_with(word.as_str())
    })
}

/// 一筆 `%H 0x1f %P 0x1f %an 0x1f %ae 0x1f %at 0x1f %D 0x1f %s`。
pub fn parse_record(record: &str) -> Option<Commit> {
    let record = record.trim_start_matches('\n');
    let mut fields = record.splitn(7, '\x1f');
    let hash = fields.next()?.trim().to_string();
    if hash.is_empty() {
        return None;
    }
    let parents = fields
        .next()?
        .split_whitespace()
        .map(str::to_string)
        .collect();
    let author = fields.next()?.to_string();
    let email = fields.next()?.to_string();
    let at = fields.next()?.trim().parse().unwrap_or(0);
    let refs = parse_refs(fields.next()?);
    let subject = fields.next().unwrap_or_default().to_string();
    Some(Commit {
        hash,
        parents,
        author,
        email,
        at,
        refs,
        subject,
    })
}

/// `--decorate=full` 的 %D：`HEAD -> refs/heads/main, refs/remotes/origin/main, tag: refs/tags/v1`。
/// 遠端的 HEAD 指標與 refs/stash 等內部的參照不列。
pub fn parse_refs(text: &str) -> Vec<RefLabel> {
    let mut refs = Vec::new();
    for part in text
        .split(", ")
        .map(str::trim)
        .filter(|part| !part.is_empty())
    {
        let (current, name) = match part.strip_prefix("HEAD -> ") {
            Some(name) => (true, name),
            None => (false, part),
        };
        let label = |name: &str, kind| RefLabel {
            name: name.to_string(),
            kind,
            current,
        };
        if name == "HEAD" {
            refs.push(label("HEAD", "head"));
        } else if let Some(tag) = name.strip_prefix("tag: refs/tags/") {
            refs.push(label(tag, "tag"));
        } else if let Some(branch) = name.strip_prefix("refs/heads/") {
            refs.push(label(branch, "local"));
        } else if let Some(branch) = name.strip_prefix("refs/remotes/") {
            if !branch.ends_with("/HEAD") {
                refs.push(label(branch, "remote"));
            }
        }
    }
    refs
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Detail {
    pub hash: String,
    pub parents: Vec<String>,
    pub author: String,
    pub email: String,
    pub at: i64,
    pub committer: String,
    pub committed_at: i64,
    pub refs: Vec<RefLabel>,
    pub subject: String,
    /// 說明的第一行之後的部分。
    pub body: String,
    /// 相對第一個 parent（合併提交也是）的改動；第一個提交相對空的樹。
    pub files: Vec<FileChange>,
    pub truncated: bool,
}

pub async fn detail(repo: &Repo, hash: &str) -> Result<Detail, GitError> {
    let hash = cmd::commit(&repo.top, hash).await?;
    let raw = cmd::text(
        &repo.top,
        [
            "show",
            "-s",
            "--decorate=full",
            "--format=%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%cn%x1f%ct%x1f%D%x1f%B",
            &hash,
        ],
        Opts::read(),
    )
    .await?;
    let mut fields = raw.splitn(9, '\x1f');
    let mut next = || fields.next().unwrap_or_default().to_string();
    let hash = next();
    let parents: Vec<String> = next().split_whitespace().map(str::to_string).collect();
    let author = next();
    let email = next();
    let at = next().trim().parse().unwrap_or(0);
    let committer = next();
    let committed_at = next().trim().parse().unwrap_or(0);
    let refs = parse_refs(&next());
    let message = next();
    let (subject, body) = match message.split_once('\n') {
        Some((subject, body)) => (subject.trim().to_string(), body.trim().to_string()),
        None => (message.trim().to_string(), String::new()),
    };
    let (_, files, truncated) = changed_files(repo, &hash, parents.first()).await?;
    Ok(Detail {
        hash,
        parents,
        author,
        email,
        at,
        committer,
        committed_at,
        refs,
        subject,
        body,
        files,
        truncated,
    })
}

/// 提交改了哪些檔案：比較的基準（第一個 parent，沒有時是空的樹）與檔案清單。
async fn changed_files(
    repo: &Repo,
    hash: &str,
    parent: Option<&String>,
) -> Result<(String, Vec<FileChange>, bool), GitError> {
    let base = match parent {
        Some(parent) => parent.clone(),
        None => {
            cmd::text(
                &repo.top,
                ["hash-object", "-t", "tree", "/dev/null"],
                Opts::read(),
            )
            .await?
        }
    };
    let diff = |kind: &'static str| {
        let base = base.clone();
        let hash = hash.to_string();
        async move {
            cmd::run(
                &repo.top,
                [
                    "diff",
                    "--no-color",
                    "--no-ext-diff",
                    "-z",
                    "-M",
                    kind,
                    &base,
                    &hash,
                ],
                Opts::read(),
            )
            .await
        }
    };
    let names = diff("--name-status").await?;
    let numstat = diff("--numstat").await?;
    let (mut files, truncated) = parse_name_status(&names.stdout);
    apply_numstat(&mut files, &numstat.stdout);
    Ok((base, files, truncated))
}

/// `--name-status -z -M`：狀態（R、C 帶相似度）後面是路徑；改名與複製有原路徑與新路徑兩欄。
pub fn parse_name_status(raw: &[u8]) -> (Vec<FileChange>, bool) {
    let mut files = Vec::new();
    let mut truncated = false;
    let mut fields = raw
        .split(|byte| *byte == 0)
        .map(|field| String::from_utf8_lossy(field).into_owned());
    while let Some(tag) = fields.next() {
        let Some(letter) = tag.chars().next() else {
            continue;
        };
        let (from, path) = if matches!(letter, 'R' | 'C') {
            let from = fields.next();
            (from, fields.next())
        } else {
            (None, fields.next())
        };
        let Some(path) = path else { break };
        if files.len() >= FILE_LIMIT {
            truncated = true;
            continue;
        }
        let kind = match letter {
            'A' | 'C' => "added",
            'D' => "deleted",
            'R' => "renamed",
            'U' => "conflicted",
            _ => "modified",
        };
        files.push(FileChange {
            path,
            kind,
            added: 0,
            removed: 0,
            binary: false,
            from: if letter == 'R' { from } else { None },
        });
    }
    (files, truncated)
}

/// `--numstat -z -M`：一般是 `增\t減\t路徑`；改名時路徑欄是空的，原路徑與新路徑接在後面兩欄。
pub fn apply_numstat(files: &mut [FileChange], raw: &[u8]) {
    let mut fields = raw
        .split(|byte| *byte == 0)
        .map(|field| String::from_utf8_lossy(field).into_owned());
    while let Some(entry) = fields.next() {
        let mut parts = entry.splitn(3, '\t');
        let (Some(added), Some(removed), Some(path)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        let path = if path.is_empty() {
            let _from = fields.next();
            fields.next().unwrap_or_default()
        } else {
            path.to_string()
        };
        if let Some(file) = files.iter_mut().find(|file| file.path == path) {
            file.binary = added == "-";
            file.added = added.parse().unwrap_or(0);
            file.removed = removed.parse().unwrap_or(0);
        }
    }
}

/// 提交裡一個檔案的 diff（相對第一個 parent）；路徑必須在這個提交的檔案清單裡。
pub async fn file_diff(repo: &Repo, hash: &str, path: &str) -> Result<(String, bool), GitError> {
    let hash = cmd::commit(&repo.top, hash).await?;
    let parents = cmd::text(
        &repo.top,
        ["show", "-s", "--format=%P", &hash],
        Opts::read(),
    )
    .await?;
    let parent = parents.split_whitespace().next().map(str::to_string);
    let (base, files, _) = changed_files(repo, &hash, parent.as_ref()).await?;
    let Some(file) = files.iter().find(|file| file.path == path) else {
        return Err(GitError::invalid("这个提交没有改这个文件"));
    };
    let mut args = vec![
        "diff".to_string(),
        "--no-color".into(),
        "--no-ext-diff".into(),
        "-M".into(),
        base,
        hash,
        "--".into(),
    ];
    if let Some(from) = &file.from {
        args.push(from.clone());
    }
    args.push(file.path.clone());
    let raw = cmd::run(&repo.top, &args, Opts::read().paths())
        .await?
        .stdout;
    let truncated = raw.len() > DIFF_LIMIT;
    Ok((
        String::from_utf8_lossy(&raw[..raw.len().min(DIFF_LIMIT)]).into_owned(),
        truncated,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_log_record_with_decorations() {
        let commit = parse_record(
            "\nabc123\x1fp1 p2\x1fAda Lovelace\x1fada@example.com\x1f1700000000\x1f\
HEAD -> refs/heads/main, refs/remotes/origin/main, refs/remotes/origin/HEAD, tag: refs/tags/v1.0, refs/stash\x1f\
Merge branch 'feat' \x1f with a separator",
        )
        .unwrap();
        assert_eq!(commit.hash, "abc123");
        assert_eq!(commit.parents, ["p1", "p2"]);
        assert_eq!(
            (commit.author.as_str(), commit.at),
            ("Ada Lovelace", 1700000000)
        );
        assert_eq!(commit.subject, "Merge branch 'feat' \x1f with a separator");
        let refs: Vec<_> = commit
            .refs
            .iter()
            .map(|label| (label.name.as_str(), label.kind, label.current))
            .collect();
        assert_eq!(
            refs,
            [
                ("main", "local", true),
                ("origin/main", "remote", false),
                ("v1.0", "tag", false),
            ]
        );
        assert_eq!(parse_refs("HEAD")[0].kind, "head");
        assert!(parse_record("").is_none());
    }

    #[test]
    fn parses_name_status_and_numstat_with_renames() {
        let names = b"M\0src/a.rs\0R087\0old/b.rs\0new/b.rs\0A\0c.txt\0D\0d.txt\0";
        let (mut files, truncated) = parse_name_status(names);
        apply_numstat(
            &mut files,
            b"3\t1\tsrc/a.rs\x002\t2\t\x00old/b.rs\x00new/b.rs\x00-\t-\tc.txt\x000\t4\td.txt\x00",
        );
        assert!(!truncated);
        let shown: Vec<_> = files
            .iter()
            .map(|file| {
                (
                    file.path.as_str(),
                    file.kind,
                    file.from.as_deref(),
                    file.added,
                    file.removed,
                    file.binary,
                )
            })
            .collect();
        assert_eq!(
            shown,
            [
                ("src/a.rs", "modified", None, 3, 1, false),
                ("new/b.rs", "renamed", Some("old/b.rs"), 2, 2, false),
                ("c.txt", "added", None, 0, 0, true),
                ("d.txt", "deleted", None, 0, 4, false),
            ]
        );
    }

    fn git(dir: &std::path::Path, args: &[&str]) {
        assert!(std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_AUTHOR_NAME", "t")
            .env("GIT_AUTHOR_EMAIL", "t@example.com")
            .env("GIT_COMMITTER_NAME", "t")
            .env("GIT_COMMITTER_EMAIL", "t@example.com")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success());
    }

    #[tokio::test]
    async fn pages_search_and_details_on_a_real_repository() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        git(dir, &["init", "-q", "-b", "main"]);
        let repo = Repo::open(dir).await.unwrap();
        // 還沒有提交：空的提交圖。
        assert_eq!(
            page(&repo, Scope::All, "", 0, 10).await.unwrap().commits,
            []
        );
        for index in 0..5 {
            std::fs::write(dir.join("a.txt"), format!("{index}\n")).unwrap();
            git(dir, &["add", "a.txt"]);
            git(dir, &["commit", "-q", "-m", &format!("step {index}")]);
        }
        git(dir, &["checkout", "-q", "-b", "feat"]);
        std::fs::write(dir.join("b.txt"), "feat\n").unwrap();
        git(dir, &["add", "b.txt"]);
        git(dir, &["commit", "-q", "-m", "Feature work"]);
        git(dir, &["checkout", "-q", "main"]);
        git(dir, &["mv", "a.txt", "renamed.txt"]);
        git(dir, &["commit", "-q", "-m", "rename"]);

        let first = page(&repo, Scope::All, "", 0, 3).await.unwrap();
        assert_eq!(first.commits.len(), 3);
        assert!(first.more);
        let rest = page(&repo, Scope::All, "", 3, 10).await.unwrap();
        assert_eq!(rest.commits.len(), 4);
        assert!(!rest.more);
        // 只看目前的分支：feat 的提交不在裡面。
        let current = page(&repo, Scope::Current, "", 0, 50).await.unwrap();
        assert!(current
            .commits
            .iter()
            .all(|commit| commit.subject != "Feature work"));
        // 搜尋不分大小寫，跳過與數量以符合的提交計算。
        let found = page(&repo, Scope::All, "STEP", 1, 2).await.unwrap();
        let subjects: Vec<_> = found.commits.iter().map(|c| c.subject.as_str()).collect();
        assert_eq!(subjects, ["step 3", "step 2"]);
        assert!(found.more);
        // 兩個分支的最後一個提交時間相同，先後不固定：用說明找。
        let all = page(&repo, Scope::All, "", 0, 50).await.unwrap();
        let rename = all.commits.iter().find(|c| c.subject == "rename").unwrap();
        let by_hash = page(&repo, Scope::All, &rename.hash[..7], 0, 5)
            .await
            .unwrap();
        assert_eq!(by_hash.commits.len(), 1);

        let detail = detail(&repo, &rename.hash[..8]).await.unwrap();
        assert_eq!(detail.subject, "rename");
        let shown: Vec<_> = detail
            .files
            .iter()
            .map(|file| (file.path.as_str(), file.kind, file.from.as_deref()))
            .collect();
        assert_eq!(shown, [("renamed.txt", "renamed", Some("a.txt"))]);
        // 第一個提交：相對空的樹。
        let root = rest.commits.last().unwrap();
        let (patch, _) = file_diff(&repo, &root.hash, "a.txt").await.unwrap();
        assert!(patch.contains("+0"));
        assert!(file_diff(&repo, &root.hash, "b.txt").await.is_err());
        assert!(detail_err(&repo, "zzzz").await);
    }

    async fn detail_err(repo: &Repo, hash: &str) -> bool {
        detail(repo, hash).await.is_err()
    }
}
