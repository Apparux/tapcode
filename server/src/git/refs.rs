//! 分支清單（輸入卡下方的分支選單、「Git」頂部的分支按鈕）：本地與遠端分支、各自的上游、
//! 領先／落後幾個提交與最後一次提交的時間。

use super::cmd::{self, GitError, Opts, Repo};
use serde::Serialize;

#[derive(Serialize, Debug, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Branches {
    /// 目前的分支；游離 HEAD 或還沒有提交時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current: Option<String>,
    /// HEAD 指向的提交（完整 hash）；還沒有提交時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub head: Option<String>,
    pub local: Vec<LocalBranch>,
    pub remote: Vec<RemoteBranch>,
    /// `git remote` 列出的遠端。
    pub remotes: Vec<String>,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct LocalBranch {
    pub name: String,
    pub current: bool,
    pub hash: String,
    /// 上游（例如 origin/main）；沒有上游時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub upstream: Option<String>,
    pub ahead: u32,
    pub behind: u32,
    /// 上游分支已經被刪掉。
    pub gone: bool,
    /// 最後一次提交的時間（Unix 秒）。
    pub at: i64,
    pub subject: String,
    /// 在另一個工作樹裡簽出（那個工作樹的路徑）：不能在這裡切換過去。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct RemoteBranch {
    /// 例如 origin/main。
    pub name: String,
    pub remote: String,
    /// 遠端上的分支名稱，例如 main。
    pub branch: String,
    pub hash: String,
    pub at: i64,
    pub subject: String,
}

const FORMAT: &str = "%(refname)%00%(HEAD)%00%(objectname)%00%(upstream:short)%00\
%(upstream:track,nobracket)%00%(committerdate:unix)%00%(worktreepath)%00%(subject)";

pub async fn list(repo: &Repo) -> Result<Branches, GitError> {
    let remotes = cmd::remotes(&repo.dir).await?;
    let raw = cmd::text(
        &repo.dir,
        [
            "for-each-ref",
            &format!("--format={FORMAT}"),
            "refs/heads",
            "refs/remotes",
        ],
        Opts::read(),
    )
    .await?;
    let head = cmd::output(
        &repo.dir,
        ["rev-parse", "--verify", "--quiet", "HEAD"],
        Opts::read(),
    )
    .await?;
    let top = std::fs::canonicalize(&repo.top).unwrap_or_else(|_| repo.top.clone());
    let mut branches = parse(&raw, &remotes, &top.to_string_lossy());
    branches.head = head.success.then(|| head.text());
    // 預設分支（origin/HEAD 指向的）排在遠端分支最前面。
    let default = cmd::output(
        &repo.dir,
        ["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"],
        Opts::read(),
    )
    .await?;
    if default.success {
        let name = default.text();
        if let Some(index) = branches
            .remote
            .iter()
            .position(|branch| branch.name == name)
        {
            let branch = branches.remote.remove(index);
            branches.remote.insert(0, branch);
        }
    }
    branches.remotes = remotes;
    Ok(branches)
}

/// for-each-ref 的輸出（每行一個分支，欄位以 NUL 分隔）。本地分支：目前的在最前面，其他依最後
/// 一次提交由新到舊；遠端分支也由新到舊，`origin/HEAD` 這種指標不列。
pub fn parse(raw: &str, remotes: &[String], top: &str) -> Branches {
    let mut branches = Branches::default();
    for line in raw.lines() {
        let fields: Vec<&str> = line.splitn(8, '\0').collect();
        let [refname, head, hash, upstream, track, at, worktree, subject] = fields[..] else {
            continue;
        };
        let at = at.parse().unwrap_or(0);
        if let Some(name) = refname.strip_prefix("refs/heads/") {
            let (ahead, behind, gone) = track_counts(track);
            let current = head == "*";
            if current {
                branches.current = Some(name.to_string());
            }
            let elsewhere = !worktree.is_empty()
                && !current
                && std::fs::canonicalize(worktree)
                    .map(|path| path.to_string_lossy() != top)
                    .unwrap_or(worktree != top);
            branches.local.push(LocalBranch {
                name: name.to_string(),
                current,
                hash: hash.to_string(),
                upstream: (!upstream.is_empty()).then(|| upstream.to_string()),
                ahead,
                behind,
                gone,
                at,
                subject: subject.to_string(),
                worktree: elsewhere.then(|| worktree.to_string()),
            });
        } else if let Some(name) = refname.strip_prefix("refs/remotes/") {
            // 遠端名稱可能含有 /：用 `git remote` 的清單找最長的前綴。
            let Some(remote) = remotes
                .iter()
                .filter(|remote| {
                    name.strip_prefix(remote.as_str())
                        .is_some_and(|rest| rest.starts_with('/'))
                })
                .max_by_key(|remote| remote.len())
            else {
                continue;
            };
            let branch = &name[remote.len() + 1..];
            if branch == "HEAD" || branch.is_empty() {
                continue;
            }
            branches.remote.push(RemoteBranch {
                name: name.to_string(),
                remote: remote.clone(),
                branch: branch.to_string(),
                hash: hash.to_string(),
                at,
                subject: subject.to_string(),
            });
        }
    }
    branches
        .local
        .sort_by(|a, b| b.current.cmp(&a.current).then(b.at.cmp(&a.at)));
    branches.remote.sort_by(|a, b| b.at.cmp(&a.at));
    branches
}

/// `ahead 1, behind 2`、`ahead 3`、`gone` 或空字串。
fn track_counts(track: &str) -> (u32, u32, bool) {
    let mut ahead = 0;
    let mut behind = 0;
    for part in track.split(',') {
        let mut words = part.split_whitespace();
        match (words.next(), words.next().and_then(|n| n.parse().ok())) {
            (Some("ahead"), Some(count)) => ahead = count,
            (Some("behind"), Some(count)) => behind = count,
            _ => {}
        }
    }
    (ahead, behind, track.trim() == "gone")
}

/// 一個本地分支的上游：遠端名稱與遠端上的完整分支名稱（refs/heads/x）。沒有上游時是 None。
pub async fn upstream(repo: &Repo, branch: &str) -> Result<Option<(String, String)>, GitError> {
    let raw = cmd::text(
        &repo.dir,
        [
            "for-each-ref",
            "--format=%(upstream:remotename)%00%(upstream:remoteref)",
            &format!("refs/heads/{branch}"),
        ],
        Opts::read(),
    )
    .await?;
    let mut parts = raw.splitn(2, '\0');
    match (parts.next(), parts.next()) {
        (Some(remote), Some(reference)) if !remote.is_empty() && !reference.is_empty() => {
            Ok(Some((remote.to_string(), reference.to_string())))
        }
        _ => Ok(None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_local_and_remote_branches() {
        let raw = [
            "refs/heads/main\0*\0aaa\0origin/main\0ahead 1, behind 2\01700000300\0/repo\0init",
            "refs/heads/old\0 \0bbb\0origin/old\0gone\01700000100\0\0old work",
            "refs/heads/feat\0 \0ccc\0\0\01700000200\0/elsewhere\0feat",
            "refs/remotes/origin/HEAD\0 \0aaa\0\0\01700000300\0\0init",
            "refs/remotes/origin/main\0 \0ddd\0\0\01700000300\0\0init",
            "refs/remotes/team/a/x\0 \0eee\0\0\01700000400\0\0team",
        ]
        .join("\n");
        let remotes = ["origin".to_string(), "team/a".to_string()];
        let branches = parse(&raw, &remotes, "/repo");
        assert_eq!(branches.current.as_deref(), Some("main"));
        let local: Vec<_> = branches
            .local
            .iter()
            .map(|branch| {
                (
                    branch.name.as_str(),
                    branch.ahead,
                    branch.behind,
                    branch.gone,
                    branch.worktree.as_deref(),
                )
            })
            .collect();
        assert_eq!(
            local,
            [
                ("main", 1, 2, false, None),
                ("feat", 0, 0, false, Some("/elsewhere")),
                ("old", 0, 0, true, None),
            ]
        );
        let remote: Vec<_> = branches
            .remote
            .iter()
            .map(|branch| (branch.remote.as_str(), branch.branch.as_str()))
            .collect();
        assert_eq!(remote, [("team/a", "x"), ("origin", "main")]);
    }
}
