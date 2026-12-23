//! Git 標籤管理：本機標籤清單（單次 `for-each-ref`）、遠端標籤查詢（`ls-remote --tags`）、
//! 單一標籤推送（不強制、不帶其他標籤）與安全刪除（核對 `expectedHash`，遠端以 `--force-with-lease`
//! 比對現值，一次只刪本機或遠端其中一處）。

use super::cmd::{self, GitError, Kind, Opts, Repo};
use super::write::{self, Done};
use serde::{Deserialize, Serialize};
use std::{path::Path, time::Duration};

/// 讀取遠端標籤清單的逾時：低於前端 GET 的 30 秒等待上限，逾時時可傳回結構化 504 錯誤。
const REMOTE_LIST_TIMEOUT: Duration = Duration::from_secs(20);

fn is_true(value: &bool) -> bool {
    *value
}

#[derive(Serialize, Debug, PartialEq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Tags {
    pub tags: Vec<Tag>,
    pub remotes: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_remote: Option<String>,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Tag {
    pub name: String,
    /// 標籤最終指向的目標物件（一般為剝開後的提交完整 hash）。
    pub hash: String,
    /// 建立時間（附註標籤為 taggerdate，輕量提交標籤為 committerdate，Unix 秒）。
    pub at: i64,
    pub annotated: bool,
    /// 附註標籤為標籤說明第一行，輕量標籤為提交標題。
    pub subject: String,
    /// 附註標籤的完整說明（不含簽章區塊）；輕量標籤或無說明時省略。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// 指向提交時為 true 並省略；指向 tree／blob 等非提交物件時輸出 `"commit": false`。
    #[serde(skip_serializing_if = "is_true")]
    pub commit: bool,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct RemoteTags {
    pub remote: String,
    pub tags: Vec<RemoteTag>,
}

#[derive(Serialize, Debug, PartialEq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct RemoteTag {
    pub name: String,
    /// 剝開後的最終目標物件完整 hash。
    pub hash: String,
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct PushTagRequest {
    pub name: String,
    #[serde(default)]
    pub remote: Option<String>,
}

#[derive(Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum TagScope {
    Local,
    Remote,
}

#[derive(Deserialize, Debug)]
#[serde(rename_all = "camelCase")]
pub struct DeleteTagRequest {
    pub name: String,
    pub scope: TagScope,
    #[serde(default)]
    pub remote: Option<String>,
    pub expected_hash: String,
}

/// 單次 `for-each-ref` 格式：欄位以 0x1f 分隔，每筆結尾帶 NUL，只有 tag 與 commit 才展開文字內容，
/// 避免指向大型 blob 的標籤輸出整份二進位內容。
const LOCAL_FORMAT: &str = "%(refname)%1f%(objecttype)%1f%(objectname)%1f\
%(*objecttype)%1f%(*objectname)%1f%(creatordate:unix)%1f\
%(if:equals=tag)%(objecttype)%(then)%(contents:signature)%1f%(contents)\
%(else)%(if:equals=commit)%(objecttype)%(then)%1f%(subject)%(else)%1f%(end)%(end)%00";

/// 只讀列出本機所有標籤與遠端設定，不連網路。依建立時間由新到舊排序。
pub async fn list(repo: &Repo) -> Result<Tags, GitError> {
    let remotes = cmd::remotes(&repo.dir).await?;
    let output = cmd::run(
        &repo.dir,
        [
            "for-each-ref",
            "--sort=-version:refname",
            "--sort=-creatordate",
            &format!("--format={LOCAL_FORMAT}"),
            "refs/tags",
        ],
        Opts::read(),
    )
    .await?;
    let raw = String::from_utf8_lossy(&output.stdout);
    let tags = parse_local_tags(&raw);
    let default_remote = write::default_remote(&remotes).ok();
    Ok(Tags {
        tags,
        remotes,
        default_remote,
    })
}

pub fn parse_local_tags(raw: &str) -> Vec<Tag> {
    let mut tags = Vec::new();
    for chunk in raw.split('\0') {
        let record = chunk
            .strip_prefix("\r\n")
            .or_else(|| chunk.strip_prefix('\n'))
            .unwrap_or(chunk);
        if record.is_empty() {
            continue;
        }
        let fields: Vec<&str> = record.splitn(8, '\x1f').collect();
        let [refname, obj_type, obj_hash, peeled_type, peeled_hash, at_raw, signature, body] =
            fields[..]
        else {
            continue;
        };
        let Some(name) = refname.strip_prefix("refs/tags/") else {
            continue;
        };
        if name.is_empty() {
            continue;
        }
        let annotated = obj_type == "tag";
        let (hash, target_type) = if annotated && !peeled_hash.is_empty() {
            (peeled_hash, peeled_type)
        } else {
            (obj_hash, obj_type)
        };
        let commit = target_type == "commit";
        let at = at_raw.trim().parse::<i64>().unwrap_or(0);
        let (subject, message) = if annotated {
            let without_sig = if !signature.is_empty() {
                body.strip_suffix(signature).unwrap_or(body)
            } else {
                body
            };
            let trimmed = without_sig.trim();
            let first_line = trimmed.lines().next().unwrap_or("").trim().to_string();
            let full = (!trimmed.is_empty()).then(|| trimmed.to_string());
            (first_line, full)
        } else if obj_type == "commit" {
            (body.trim().to_string(), None)
        } else {
            (String::new(), None)
        };
        tags.push(Tag {
            name: name.to_string(),
            hash: hash.to_string(),
            at,
            annotated,
            subject,
            message,
            commit,
        });
    }
    tags.sort_by(|a, b| b.at.cmp(&a.at));
    tags
}

/// 解析遠端名稱：有傳時核對 `git remote`，省略時取預設遠端（`origin` 或唯一遠端）。
pub(super) async fn resolve_remote(dir: &Path, remote: Option<&str>) -> Result<String, GitError> {
    match remote.map(str::trim).filter(|name| !name.is_empty()) {
        Some(name) => {
            if name.starts_with('-') {
                return Err(GitError::invalid(format!("没有叫「{name}」的远程仓库")));
            }
            cmd::remote(dir, name).await
        }
        None => write::default_remote(&cmd::remotes(dir).await?),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RemoteRefEntry {
    name: String,
    /// `refs/tags/<name>` 在遠端直接儲存的 OID（附註標籤為 tag 物件 hash，輕量標籤為目標 hash）。
    direct_hash: String,
    /// 剝開 `^{}` 後的最終目標 hash。
    peeled_hash: String,
}

fn parse_ls_remote_tags(raw: &str) -> Vec<RemoteRefEntry> {
    let mut entries: Vec<(String, Option<String>, Option<String>)> = Vec::new();
    let mut indices = std::collections::HashMap::<String, usize>::new();
    for line in raw.lines() {
        let Some((oid, refname)) = line.trim().split_once('\t') else {
            continue;
        };
        let oid = oid.trim();
        let Some(rest) = refname.trim().strip_prefix("refs/tags/") else {
            continue;
        };
        if oid.is_empty() || rest.is_empty() {
            continue;
        }
        let (name, is_peeled) = match rest.strip_suffix("^{}") {
            Some(base) => (base, true),
            None => (rest, false),
        };
        if name.is_empty() {
            continue;
        }
        let idx = match indices.get(name).copied() {
            Some(idx) => idx,
            None => {
                let idx = entries.len();
                entries.push((name.to_string(), None, None));
                indices.insert(name.to_string(), idx);
                idx
            }
        };
        if is_peeled {
            entries[idx].2 = Some(oid.to_string());
        } else {
            entries[idx].1 = Some(oid.to_string());
        }
    }
    entries
        .into_iter()
        .filter_map(|(name, direct, peeled)| {
            let direct_hash = direct?;
            let peeled_hash = peeled.unwrap_or_else(|| direct_hash.clone());
            Some(RemoteRefEntry {
                name,
                direct_hash,
                peeled_hash,
            })
        })
        .collect()
}

/// 查詢遠端標籤清單（`git ls-remote --tags`），`hash` 為剝開後的目標提交。
pub async fn list_remote(repo: &Repo, remote: Option<&str>) -> Result<RemoteTags, GitError> {
    list_remote_within(repo, remote, REMOTE_LIST_TIMEOUT).await
}

async fn list_remote_within(
    repo: &Repo,
    remote: Option<&str>,
    timeout: Duration,
) -> Result<RemoteTags, GitError> {
    let remote = resolve_remote(&repo.dir, remote).await?;
    let opts = Opts {
        timeout,
        read: true,
        ..Opts::network()
    };
    let output = cmd::run(&repo.dir, ["ls-remote", "--tags", &remote], opts).await?;
    let raw = String::from_utf8_lossy(&output.stdout);
    let tags = parse_ls_remote_tags(&raw)
        .into_iter()
        .map(|entry| RemoteTag {
            name: entry.name,
            hash: entry.peeled_hash,
        })
        .collect();
    Ok(RemoteTags { remote, tags })
}

/// 呼叫端已持有 [`Repo::exclusive`]：只推送單一 `refs/tags/<name>`，不強制、不帶其他標籤。
pub(super) async fn push_locked(
    repo: &Repo,
    name: &str,
    remote: Option<&str>,
) -> Result<String, GitError> {
    let full_ref = format!("refs/tags/{name}");
    let exists = cmd::output(
        &repo.dir,
        ["rev-parse", "-q", "--verify", "--end-of-options", &full_ref],
        Opts::read(),
    )
    .await?
    .success;
    if !exists {
        return Err(GitError::invalid(format!("本地不存在标签「{name}」")));
    }
    let remote = resolve_remote(&repo.dir, remote).await?;
    let refspec = format!("{full_ref}:{full_ref}");
    cmd::run(
        &repo.dir,
        ["push", "--no-follow-tags", &remote, &refspec],
        Opts::network(),
    )
    .await
    .map_err(|error| match error.kind {
        Kind::Rejected => {
            let lower = error.detail.to_lowercase();
            if lower.contains("already exists") || lower.contains("clobber") {
                error.with_message(format!(
                    "远程「{remote}」已存在同名标签「{name}」且指向不同提交，推送被拒绝"
                ))
            } else {
                error.with_message(format!("远程「{remote}」拒绝接收标签「{name}」"))
            }
        }
        _ => error,
    })?;
    Ok(remote)
}

/// 推送既有本機標籤到遠端。
pub async fn push(repo: &Repo, request: &PushTagRequest) -> Result<Done, GitError> {
    let name = cmd::tag_name(&repo.dir, request.name.trim()).await?;
    let _guard = repo.exclusive().await;
    let remote = push_locked(repo, &name, request.remote.as_deref()).await?;
    Ok(Done {
        message: format!("已推送标签 {name} 到 {remote}"),
        ..Done::default()
    })
}

/// 刪除本機或遠端單一標籤：核對剝開後的目標必須等於 `expectedHash`；遠端刪除先查現值再以
/// `--force-with-lease` 綁定遠端參照的實際 OID，避免覆蓋他人剛更新的同名標籤。
pub async fn delete(repo: &Repo, request: &DeleteTagRequest) -> Result<Done, GitError> {
    let name = cmd::tag_name(&repo.dir, request.name.trim()).await?;
    let expected = cmd::hash(request.expected_hash.trim())?;
    let _guard = repo.exclusive().await;
    let full_ref = format!("refs/tags/{name}");
    match request.scope {
        TagScope::Local => {
            let direct = cmd::output(
                &repo.dir,
                [
                    "rev-parse",
                    "--verify",
                    "--quiet",
                    "--end-of-options",
                    &full_ref,
                ],
                Opts::read(),
            )
            .await?;
            if !direct.success {
                return Err(GitError::invalid(format!("本地不存在标签「{name}」")));
            }
            let peeled = cmd::output(
                &repo.dir,
                [
                    "rev-parse",
                    "--verify",
                    "--quiet",
                    "--end-of-options",
                    &format!("{full_ref}^{{}}"),
                ],
                Opts::read(),
            )
            .await?;
            let direct_oid = direct.text();
            let peeled_oid = if peeled.success {
                peeled.text()
            } else {
                direct_oid.clone()
            };
            if peeled_oid != expected {
                return Err(GitError::new(
                    Kind::Rejected,
                    format!("本地标签「{name}」指向的提交已变化，未删除"),
                ));
            }
            cmd::run(
                &repo.dir,
                ["update-ref", "-d", &full_ref, &direct_oid],
                Opts::local(),
            )
            .await
            .map_err(|error| match error.kind {
                Kind::Locked => GitError::new(
                    Kind::Rejected,
                    format!("本地标签「{name}」刚被修改，未删除"),
                ),
                _ => error,
            })?;
            Ok(Done {
                message: format!("已删除本地标签 {name}"),
                ..Done::default()
            })
        }
        TagScope::Remote => {
            let remote = resolve_remote(&repo.dir, request.remote.as_deref()).await?;
            let peeled_pattern = format!("{full_ref}^{{}}");
            let ls = cmd::run(
                &repo.dir,
                ["ls-remote", "--tags", &remote, &full_ref, &peeled_pattern],
                Opts::network(),
            )
            .await?;
            let raw = String::from_utf8_lossy(&ls.stdout);
            let entry = parse_ls_remote_tags(&raw)
                .into_iter()
                .find(|item| item.name == name)
                .ok_or_else(|| {
                    GitError::invalid(format!("远程「{remote}」不存在标签「{name}」"))
                })?;
            if entry.peeled_hash != expected {
                return Err(GitError::new(
                    Kind::Rejected,
                    format!("远程「{remote}」上的标签「{name}」指向的提交已变化，未删除"),
                ));
            }
            let lease = format!("--force-with-lease={full_ref}:{}", entry.direct_hash);
            let delete_spec = format!(":{full_ref}");
            cmd::run(
                &repo.dir,
                ["push", "--no-follow-tags", &lease, &remote, &delete_spec],
                Opts::network(),
            )
            .await
            .map_err(|error| match error.kind {
                Kind::Rejected => error.with_message(format!(
                    "远程「{remote}」上的标签「{name}」刚被更新，未删除"
                )),
                _ => error,
            })?;
            Ok(Done {
                message: format!("已删除 {remote} 上的标签 {name}"),
                ..Done::default()
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::git::write::{tag, TagRequest};
    use std::process::Stdio;

    fn git_env(dir: &Path, args: &[&str], envs: &[(&str, &str)]) -> String {
        let mut command = std::process::Command::new("git");
        command.arg("-C").arg(dir).args(args).stdin(Stdio::null());
        for (k, v) in envs {
            command.env(k, v);
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).trim().to_string()
    }

    fn git(dir: &Path, args: &[&str]) -> String {
        git_env(dir, args, &[])
    }

    fn init_work_and_bare() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
        let root = tempfile::tempdir().unwrap();
        let work = root.path().join("work");
        let bare = root.path().join("remote.git");
        std::fs::create_dir_all(&work).unwrap();
        std::fs::create_dir_all(&bare).unwrap();
        git(&bare, &["init", "-q", "--bare"]);
        git(&work, &["init", "-q", "-b", "main"]);
        git(&work, &["config", "user.name", "t"]);
        git(&work, &["config", "user.email", "t@example.com"]);
        git(&work, &["config", "commit.gpgsign", "false"]);
        git(&work, &["config", "tag.gpgsign", "false"]);
        git(&work, &["remote", "add", "origin", bare.to_str().unwrap()]);
        (root, work, bare)
    }

    fn add_commit(dir: &Path, file: &str, content: &str, message: &str, at: i64) -> String {
        std::fs::write(dir.join(file), content).unwrap();
        git(dir, &["add", "-A"]);
        let date = format!("{at} +0000");
        git_env(
            dir,
            &["commit", "-q", "-m", message],
            &[("GIT_AUTHOR_DATE", &date), ("GIT_COMMITTER_DATE", &date)],
        );
        git(dir, &["rev-parse", "HEAD"])
    }

    #[tokio::test]
    async fn list_orders_newest_first_and_handles_annotated_lightweight_non_commit_and_scale() {
        let (_tmp, work, _bare) = init_work_and_bare();
        let c1 = add_commit(
            &work,
            "a.txt",
            "one\n",
            "first commit title\n\nbody",
            1_700_000_100,
        );
        let c2 = add_commit(
            &work,
            "a.txt",
            "two\n",
            "second commit title",
            1_700_000_200,
        );
        let blob = git(&work, &["rev-parse", "HEAD:a.txt"]);

        // 輕量標籤：at 為提交時間，subject 為提交標題，無 message。
        git(&work, &["tag", "v0.1.0", &c1]);
        // 多行附註標籤：at 為 taggerdate，subject 為標籤說明第一行，message 為完整說明，hash 為剝開後的提交。
        git_env(
            &work,
            &[
                "tag",
                "-a",
                "-m",
                "Release 0.2.0\nSecond line in header\n\nDetailed notes",
                "v0.2.0",
                &c1,
            ],
            &[("GIT_COMMITTER_DATE", "1700000400 +0000")],
        );
        // 指向非提交物件（blob）的標籤仍列出，並標記 commit: false。
        git(&work, &["tag", "raw-blob", &blob]);
        // 輕量標籤指向較新的提交 c2（時間介於 v0.1.0 與附註 v0.2.0 之間）。
        git(&work, &["tag", "v0.1.5", &c2]);

        let repo = Repo::open(&work).await.unwrap();
        let listed = list(&repo).await.unwrap();
        assert_eq!(listed.remotes, vec!["origin"]);
        assert_eq!(listed.default_remote.as_deref(), Some("origin"));
        let names: Vec<&str> = listed.tags.iter().map(|t| t.name.as_str()).collect();
        assert_eq!(names, ["v0.2.0", "v0.1.5", "v0.1.0", "raw-blob"]);

        let ann = &listed.tags[0];
        assert!(ann.annotated);
        assert!(ann.commit);
        assert_eq!(ann.hash, c1);
        assert_eq!(ann.at, 1_700_000_400);
        assert_eq!(ann.subject, "Release 0.2.0");
        assert_eq!(
            ann.message.as_deref(),
            Some("Release 0.2.0\nSecond line in header\n\nDetailed notes")
        );
        let ann_json = serde_json::to_value(ann).unwrap();
        assert!(
            ann_json.get("commit").is_none(),
            "指向提交時省略 commit 欄位"
        );

        let light = &listed.tags[1];
        assert!(!light.annotated);
        assert!(light.commit);
        assert_eq!(light.hash, c2);
        assert_eq!(light.subject, "second commit title");
        assert_eq!(light.message, None);

        let non_commit = &listed.tags[3];
        assert!(!non_commit.commit);
        assert_eq!(non_commit.hash, blob);
        let non_commit_json = serde_json::to_value(non_commit).unwrap();
        assert_eq!(non_commit_json["commit"], serde_json::json!(false));

        // 數千個標籤時仍由單次 for-each-ref 快速讀回（用 packed-refs 一次寫入 2500 個標籤）。
        let mut packed = String::from("# pack-refs with: peeled fully-peeled sorted\n");
        for i in 0..2500 {
            packed.push_str(&format!("{c2} refs/tags/bulk-{i:04}\n"));
        }
        std::fs::write(work.join(".git/packed-refs"), packed).unwrap();
        let started = std::time::Instant::now();
        let bulk = list(&repo).await.unwrap();
        assert_eq!(bulk.tags.len(), 2504);
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "2504 個標籤耗時過久：{:?}",
            started.elapsed()
        );
    }

    #[tokio::test]
    async fn push_and_remote_list_peel_annotated_tags_and_reject_diverged_remote_tag() {
        let (_tmp, work, bare) = init_work_and_bare();
        // 即使使用者設定了 push.followTags=true，推送單一標籤也不得連帶送出其他附註標籤。
        git(&work, &["config", "push.followTags", "true"]);
        let c1 = add_commit(&work, "a.txt", "1\n", "c1", 1_700_000_100);
        let c2 = add_commit(&work, "a.txt", "2\n", "c2", 1_700_000_200);
        git(&work, &["push", "-q", "origin", "main"]);

        git(
            &work,
            &["tag", "-a", "-m", "other note", "unpushed-ann", &c1],
        );
        let created = tag(
            &Repo::open(&work).await.unwrap(),
            &TagRequest {
                name: "v1.0.0".into(),
                hash: c1.clone(),
                message: Some("Annotated v1.0.0".into()),
                push: true,
                remote: None,
            },
        )
        .await
        .unwrap();
        assert!(created.warning.is_none());
        assert!(
            created.message.contains("已推送到 origin"),
            "{}",
            created.message
        );

        git(&work, &["tag", "v1.1.0", &c2]);
        let repo = Repo::open(&work).await.unwrap();
        push(
            &repo,
            &PushTagRequest {
                name: "v1.1.0".into(),
                remote: Some("origin".into()),
            },
        )
        .await
        .unwrap();

        let remote_list = list_remote(&repo, Some("origin")).await.unwrap();
        assert_eq!(remote_list.remote, "origin");
        assert_eq!(
            remote_list.tags,
            vec![
                RemoteTag {
                    name: "v1.0.0".into(),
                    hash: c1.clone(),
                },
                RemoteTag {
                    name: "v1.1.0".into(),
                    hash: c2.clone(),
                },
            ]
        );

        // 遠端已有同名標籤但指向不同提交（即使本機指向後代提交 c2）：不強制覆蓋，拒絕並說明。
        git(&work, &["tag", "-f", "v1.0.0", &c2]);
        let err = push(
            &repo,
            &PushTagRequest {
                name: "v1.0.0".into(),
                remote: None,
            },
        )
        .await
        .unwrap_err();
        assert_eq!(err.kind, Kind::Rejected);
        assert!(err.message.contains("不同提交"), "{}", err.message);
        assert_eq!(git(&bare, &["rev-parse", "refs/tags/v1.0.0^{}"]), c1);
    }

    #[tokio::test]
    async fn create_with_push_keeps_local_tag_and_reports_warning_when_push_fails() {
        let (_tmp, work, bare) = init_work_and_bare();
        let c1 = add_commit(&work, "a.txt", "1\n", "c1", 1_700_000_100);
        let c2 = add_commit(&work, "a.txt", "2\n", "c2", 1_700_000_200);
        git(&work, &["push", "-q", "origin", "main"]);
        // 遠端先有指向 c1 的同名標籤。
        git(&bare, &["update-ref", "refs/tags/v2.0.0", &c1]);

        let repo = Repo::open(&work).await.unwrap();
        let done = tag(
            &repo,
            &TagRequest {
                name: "v2.0.0".into(),
                hash: c2.clone(),
                message: Some("local v2".into()),
                push: true,
                remote: Some("origin".into()),
            },
        )
        .await
        .unwrap();
        assert!(
            done.message.starts_with("已新建标签 v2.0.0，推送失败："),
            "{}",
            done.message
        );
        let warning = done.warning.expect("推送失敗應附結構化 warning");
        assert_eq!(warning.kind, Kind::Rejected);
        assert_eq!(git(&work, &["rev-parse", "refs/tags/v2.0.0^{}"]), c2);
        assert_eq!(git(&bare, &["rev-parse", "refs/tags/v2.0.0^{}"]), c1);

        // 遠端無法連線時，同樣保留本機標籤，且不影響本機標籤清單讀取。
        git(
            &work,
            &[
                "remote",
                "set-url",
                "origin",
                "/nonexistent/tap-code-missing.git",
            ],
        );
        let net_done = tag(
            &repo,
            &TagRequest {
                name: "v2.1.0".into(),
                hash: c2.clone(),
                message: None,
                push: true,
                remote: None,
            },
        )
        .await
        .unwrap();
        assert!(
            net_done
                .message
                .starts_with("已新建标签 v2.1.0，推送失败："),
            "{}",
            net_done.message
        );
        assert_eq!(net_done.warning.unwrap().kind, Kind::Network);
        assert_eq!(
            list_remote(&repo, None).await.unwrap_err().kind,
            Kind::Network
        );
        let local_after = list(&repo).await.unwrap();
        assert!(local_after.tags.iter().any(|t| t.name == "v2.1.0"));
    }

    #[tokio::test]
    async fn delete_checks_expected_hash_deletes_one_side_and_aborts_on_concurrent_remote_change() {
        let (_tmp, work, bare) = init_work_and_bare();
        let c1 = add_commit(&work, "a.txt", "1\n", "c1", 1_700_000_100);
        let c2 = add_commit(&work, "a.txt", "2\n", "c2", 1_700_000_200);
        git(&work, &["push", "-q", "origin", "main"]);

        // 建立附註標籤並推送到遠端，驗證附註標籤的剝開 expectedHash 與遠端 tag OID 租約都能正確配合。
        let repo = Repo::open(&work).await.unwrap();
        tag(
            &repo,
            &TagRequest {
                name: "v3.0.0".into(),
                hash: c1.clone(),
                message: Some("annotated v3".into()),
                push: true,
                remote: None,
            },
        )
        .await
        .unwrap();

        // 1) expectedHash 不符：本機與遠端皆拒絕，兩邊都不刪。
        let bad_local = delete(
            &repo,
            &DeleteTagRequest {
                name: "v3.0.0".into(),
                scope: TagScope::Local,
                remote: None,
                expected_hash: c2.clone(),
            },
        )
        .await
        .unwrap_err();
        assert_eq!(bad_local.kind, Kind::Rejected);

        let bad_remote = delete(
            &repo,
            &DeleteTagRequest {
                name: "v3.0.0".into(),
                scope: TagScope::Remote,
                remote: Some("origin".into()),
                expected_hash: c2.clone(),
            },
        )
        .await
        .unwrap_err();
        assert_eq!(bad_remote.kind, Kind::Rejected);
        assert_eq!(git(&work, &["rev-parse", "refs/tags/v3.0.0^{}"]), c1);
        assert_eq!(git(&bare, &["rev-parse", "refs/tags/v3.0.0^{}"]), c1);

        // 2) 刪本機：只刪本機，遠端仍在。
        delete(
            &repo,
            &DeleteTagRequest {
                name: "v3.0.0".into(),
                scope: TagScope::Local,
                remote: None,
                expected_hash: c1.clone(),
            },
        )
        .await
        .unwrap();
        assert!(list(&repo).await.unwrap().tags.is_empty());
        assert_eq!(git(&bare, &["rev-parse", "refs/tags/v3.0.0^{}"]), c1);

        // 3) 遠端值在 ls-remote 核對後、push --force-with-lease 送達前剛被改動：刪除必須失敗，保留遠端新值。
        let race_rp = format!(
            "sh -c 'git -C \"$1\" update-ref refs/tags/v3.0.0 {c2} && exec git-receive-pack \"$1\"' --"
        );
        git(&work, &["config", "remote.origin.receivepack", &race_rp]);
        let raced = delete(
            &repo,
            &DeleteTagRequest {
                name: "v3.0.0".into(),
                scope: TagScope::Remote,
                remote: Some("origin".into()),
                expected_hash: c1.clone(),
            },
        )
        .await
        .unwrap_err();
        assert_eq!(raced.kind, Kind::Rejected);
        assert!(raced.message.contains("刚被更新"), "{}", raced.message);
        assert_eq!(git(&bare, &["rev-parse", "refs/tags/v3.0.0"]), c2);
        git(&work, &["config", "--unset", "remote.origin.receivepack"]);

        // 4) 以新的 expectedHash 刪遠端（本機重建同名標籤以確認刪遠端不動本機）。
        git(&work, &["tag", "-a", "-m", "recreated", "v3.0.0", &c2]);
        delete(
            &repo,
            &DeleteTagRequest {
                name: "v3.0.0".into(),
                scope: TagScope::Remote,
                remote: None,
                expected_hash: c2.clone(),
            },
        )
        .await
        .unwrap();
        assert!(list_remote(&repo, None).await.unwrap().tags.is_empty());
        assert_eq!(git(&work, &["rev-parse", "refs/tags/v3.0.0^{}"]), c2);
    }

    #[tokio::test]
    async fn rejects_leading_dash_names_and_handles_repos_without_remotes() {
        let root = tempfile::tempdir().unwrap();
        let work = root.path();
        git(work, &["init", "-q", "-b", "main"]);
        git(work, &["config", "user.name", "t"]);
        git(work, &["config", "user.email", "t@example.com"]);
        let c1 = add_commit(work, "a.txt", "1\n", "c1", 1_700_000_100);
        let repo = Repo::open(work).await.unwrap();

        // 以 `-` 開頭的名稱在新建、推送、刪除時全部以 Invalid 拒絕，絕不被當成 git 選項。
        for bad in ["-v1", "--force", "--delete", "-d"] {
            assert_eq!(
                tag(
                    &repo,
                    &TagRequest {
                        name: bad.into(),
                        hash: c1.clone(),
                        ..Default::default()
                    },
                )
                .await
                .unwrap_err()
                .kind,
                Kind::Invalid,
                "{bad}"
            );
            assert_eq!(
                push(
                    &repo,
                    &PushTagRequest {
                        name: bad.into(),
                        remote: None,
                    },
                )
                .await
                .unwrap_err()
                .kind,
                Kind::Invalid,
                "{bad}"
            );
            assert_eq!(
                delete(
                    &repo,
                    &DeleteTagRequest {
                        name: bad.into(),
                        scope: TagScope::Local,
                        remote: None,
                        expected_hash: c1.clone(),
                    },
                )
                .await
                .unwrap_err()
                .kind,
                Kind::Invalid,
                "{bad}"
            );
        }

        // 沒有任何遠端的倉庫：本機清單與本機新建／刪除正常，defaultRemote 省略；遠端操作回清楚錯誤。
        tag(
            &repo,
            &TagRequest {
                name: "local-only".into(),
                hash: c1.clone(),
                ..Default::default()
            },
        )
        .await
        .unwrap();
        let listed = list(&repo).await.unwrap();
        assert!(listed.remotes.is_empty());
        assert_eq!(listed.default_remote, None);
        let listed_json = serde_json::to_value(&listed).unwrap();
        assert!(listed_json.get("defaultRemote").is_none());
        assert_eq!(listed.tags.len(), 1);

        let no_remote_list = list_remote(&repo, None).await.unwrap_err();
        assert_eq!(no_remote_list.kind, Kind::Invalid);
        assert!(no_remote_list.message.contains("没有配置远程仓库"));

        let no_remote_push = push(
            &repo,
            &PushTagRequest {
                name: "local-only".into(),
                remote: None,
            },
        )
        .await
        .unwrap_err();
        assert_eq!(no_remote_push.kind, Kind::Invalid);

        let no_remote_del = delete(
            &repo,
            &DeleteTagRequest {
                name: "local-only".into(),
                scope: TagScope::Remote,
                remote: None,
                expected_hash: c1.clone(),
            },
        )
        .await
        .unwrap_err();
        assert_eq!(no_remote_del.kind, Kind::Invalid);

        // 沒有遠端但勾選 push: true 新建標籤時，標籤照常建立在本機，並以 warning 回報推送失敗原因。
        let partial = tag(
            &repo,
            &TagRequest {
                name: "created-no-remote".into(),
                hash: c1.clone(),
                push: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
        assert!(partial
            .message
            .starts_with("已新建标签 created-no-remote，推送失败："));
        assert_eq!(partial.warning.unwrap().kind, Kind::Invalid);
        assert_eq!(list(&repo).await.unwrap().tags.len(), 2);
    }

    #[tokio::test]
    async fn strips_tag_signatures_and_enforces_remote_list_timeout() {
        let (_tmp, work, _bare) = init_work_and_bare();
        let c1 = add_commit(&work, "a.txt", "1\n", "c1", 1_700_000_100);
        let sig = "-----BEGIN SSH SIGNATURE-----\nU1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTk=\n-----END SSH SIGNATURE-----\n";
        let raw = format!(
            "refs/tags/signed-v1\x1ftag\x1faaaa\x1fcommit\x1f{c1}\x1f1700000500\x1f{sig}\x1fSigned title\nBody line\n{sig}\0"
        );
        let parsed = parse_local_tags(&raw);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].subject, "Signed title");
        assert_eq!(
            parsed[0].message.as_deref(),
            Some("Signed title\nBody line")
        );

        git(
            &work,
            &["config", "remote.origin.uploadpack", "sh -c 'sleep 2' --"],
        );
        let repo = Repo::open(&work).await.unwrap();
        let err = list_remote_within(&repo, Some("origin"), Duration::from_millis(80))
            .await
            .unwrap_err();
        assert_eq!(err.kind, Kind::Timeout);
        // 遠端逾時不影響本機標籤清單。
        assert!(list(&repo).await.is_ok());
    }
}
