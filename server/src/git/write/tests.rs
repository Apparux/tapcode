//! 寫入操作在真的倉庫上的行為：只提交勾選的檔案、放弃、衝突與中止／繼續、推送與拉取（用一個
//! 本機的 bare 倉庫當遠端）、贮藏、重置。

use super::*;
use crate::git::{status, FileChange};
use std::path::Path;
use std::process::Stdio;

/// 測試用的 git：失敗時直接讓測試失敗，傳回標準輸出。
fn git(dir: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

/// 一個有固定作者的新倉庫（不依賴這台機器的全域設定）。
fn init(dir: &Path) {
    git(dir, &["init", "-q", "-b", "main"]);
    git(dir, &["config", "user.name", "t"]);
    git(dir, &["config", "user.email", "t@example.com"]);
    git(dir, &["config", "commit.gpgsign", "false"]);
}

fn write(dir: &Path, path: &str, text: &str) {
    if let Some(parent) = dir.join(path).parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    std::fs::write(dir.join(path), text).unwrap();
}

fn commit_all(dir: &Path, message: &str) {
    git(dir, &["add", "-A"]);
    git(dir, &["commit", "-q", "-m", message]);
}

fn names(lines: &str) -> Vec<&str> {
    lines.lines().filter(|line| !line.is_empty()).collect()
}

fn change(path: &str, kind: &'static str, from: Option<&str>) -> FileChange {
    FileChange {
        path: path.into(),
        kind,
        added: 0,
        removed: 0,
        binary: false,
        from: from.map(str::to_string),
    }
}

#[test]
fn commit_plan_adds_new_files_and_rename_sources() {
    let status = Status {
        repo: true,
        files: vec![
            change("a.txt", "modified", None),
            change("new.txt", "untracked", None),
            change("next.txt", "renamed", Some("old.txt")),
            change("both.txt", "conflicted", None),
        ],
        ..Status::default()
    };
    let plan = commit_plan(
        &status,
        &["a.txt".into(), "new.txt".into(), "next.txt".into()],
    )
    .unwrap();
    assert_eq!(plan.add, ["new.txt"]);
    assert_eq!(plan.paths, ["a.txt", "new.txt", "next.txt", "old.txt"]);
    // 不在改動清單裡的路徑（例如 ../ 或已經提交的）、還有衝突的檔案：不提交。
    assert!(commit_plan(&status, &["../etc/passwd".into()]).is_err());
    assert!(commit_plan(&status, &["both.txt".into()]).is_err());

    let plan = discard_plan(&status, &["new.txt".into(), "next.txt".into()]).unwrap();
    assert_eq!(plan.clean, ["new.txt"]);
    assert_eq!(plan.restore, ["next.txt", "old.txt"]);
    assert!(discard_plan(&status, &["both.txt".into()]).is_err());
}

#[test]
fn push_arguments_name_the_remote_branch() {
    let target = Target {
        remote: "origin".into(),
        reference: "refs/heads/feature".into(),
        label: "origin/feature".into(),
        new: false,
    };
    assert_eq!(
        push_args("feat", &target, true),
        [
            "push",
            "--force-with-lease",
            "origin",
            "refs/heads/feat:refs/heads/feature"
        ]
    );
    let new = Target {
        new: true,
        ..target
    };
    assert_eq!(
        push_args("feat", &new, false),
        [
            "push",
            "--set-upstream",
            "origin",
            "refs/heads/feat:refs/heads/feature"
        ]
    );
    assert_eq!(default_remote(&["upstream".into()]).unwrap(), "upstream");
    assert_eq!(
        default_remote(&["upstream".into(), "origin".into()]).unwrap(),
        "origin"
    );
    assert!(default_remote(&[]).is_err());
    assert!(default_remote(&["a".into(), "b".into()]).is_err());
}

#[test]
fn conflict_markers_and_stash_lines() {
    assert!(has_markers(
        "a\n<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> feat\n"
    ));
    assert!(!has_markers("a\n<<<<<<< only an opening line\n"));
    assert_eq!(
        parse_stashes(
            "stash@{0}\x1fOn main: wip\x1f1700000000\x1fabc\nstash@{1}\x1fWIP on x\x1f1\x1fdef"
        ),
        [
            Stash {
                index: 0,
                message: "On main: wip".into(),
                at: 1700000000,
                hash: "abc".into()
            },
            Stash {
                index: 1,
                message: "WIP on x".into(),
                at: 1,
                hash: "def".into()
            },
        ]
    );
}

#[tokio::test]
async fn commits_only_the_checked_files() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    for path in ["a.txt", "b.txt", "c.txt"] {
        write(dir, path, "one\n");
    }
    commit_all(dir, "init");
    // a 改了沒暫存；b 改了而且已經暫存；c 改名（已暫存）；d、e 是新檔。
    write(dir, "a.txt", "two\n");
    write(dir, "b.txt", "staged\n");
    git(dir, &["add", "b.txt"]);
    write(dir, "b.txt", "staged then edited\n");
    git(dir, &["mv", "c.txt", "c2.txt"]);
    write(dir, "d.txt", "new\n");
    write(dir, "e.txt", "left alone\n");
    let repo = Repo::open(dir).await.unwrap();

    let done = commit(
        &repo,
        &CommitRequest {
            message: "  pick a, d and the rename  ".into(),
            paths: vec!["a.txt".into(), "d.txt".into(), "c2.txt".into()],
            amend: false,
            push: false,
        },
    )
    .await
    .unwrap();
    assert!(done.message.starts_with("已提交 3 个文件"));
    assert_eq!(
        git(dir, &["log", "-1", "--format=%s"]),
        "pick a, d and the rename"
    );
    let committed = git(dir, &["show", "--name-status", "--format=", "HEAD"]);
    assert_eq!(
        names(&committed),
        ["M\ta.txt", "R100\tc.txt\tc2.txt", "A\td.txt"]
    );
    // 沒勾的 b：暫存的內容還在暫存區，之後的編輯還在工作目錄；沒勾的新檔 e 仍未追蹤。
    assert_eq!(
        names(&git(dir, &["diff", "--cached", "--name-only"])),
        ["b.txt"]
    );
    assert_eq!(git(dir, &["show", ":b.txt"]), "staged");
    assert_eq!(
        std::fs::read_to_string(dir.join("b.txt")).unwrap(),
        "staged then edited\n"
    );
    assert_eq!(
        names(&git(dir, &["ls-files", "--others", "--exclude-standard"])),
        ["e.txt"]
    );

    // 修改上一次提交：不勾檔案就只換說明，暫存區的 b 不會混進去。
    commit(
        &repo,
        &CommitRequest {
            message: "reworded".into(),
            paths: vec![],
            amend: true,
            push: false,
        },
    )
    .await
    .unwrap();
    assert_eq!(git(dir, &["log", "-1", "--format=%s"]), "reworded");
    assert_eq!(git(dir, &["rev-list", "--count", "HEAD"]), "2");
    assert_eq!(
        names(&git(dir, &["diff", "--cached", "--name-only"])),
        ["b.txt"]
    );

    // 沒有說明、沒有勾選、不在清單裡的路徑：不動手。
    for (message, paths) in [
        ("", vec!["e.txt".to_string()]),
        ("x", vec![]),
        ("x", vec!["zzz".into()]),
    ] {
        let request = CommitRequest {
            message: message.into(),
            paths,
            amend: false,
            push: false,
        };
        assert_eq!(
            commit(&repo, &request).await.unwrap_err().kind,
            Kind::Invalid
        );
    }
}

#[tokio::test]
async fn a_rejected_commit_leaves_new_files_untracked() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "one\n");
    commit_all(dir, "init");
    write(dir, "new.txt", "new\n");
    // pre-commit hook 擋下提交。
    write(
        dir,
        ".git/hooks/pre-commit",
        "#!/bin/sh\necho nope >&2\nexit 1\n",
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(
            dir.join(".git/hooks/pre-commit"),
            std::fs::Permissions::from_mode(0o755),
        )
        .unwrap();
    }
    let repo = Repo::open(dir).await.unwrap();
    let request = CommitRequest {
        message: "x".into(),
        paths: vec!["new.txt".into()],
        amend: false,
        push: false,
    };
    assert!(commit(&repo, &request).await.is_err());
    assert_eq!(git(dir, &["diff", "--cached", "--name-only"]), "");
    assert_eq!(git(dir, &["status", "--porcelain"]), "?? new.txt");
}

#[tokio::test]
async fn discards_tracked_and_deletes_untracked_files() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "one\n");
    write(dir, "b.txt", "one\n");
    write(dir, "c.txt", "one\n");
    commit_all(dir, "init");
    write(dir, "a.txt", "changed\n");
    git(dir, &["mv", "b.txt", "moved.txt"]);
    std::fs::remove_file(dir.join("c.txt")).unwrap();
    write(dir, "added.txt", "x\n");
    git(dir, &["add", "added.txt"]);
    write(dir, "untracked *.txt", "x\n");
    write(dir, "keep.txt", "x\n");
    let repo = Repo::open(dir).await.unwrap();
    let done = discard(
        &repo,
        &[
            "a.txt".into(),
            "moved.txt".into(),
            "c.txt".into(),
            "added.txt".into(),
            "untracked *.txt".into(),
        ],
    )
    .await
    .unwrap();
    assert_eq!(done.message, "已放弃 5 个文件的改动");
    // 檔名裡的 * 照字面比對：keep.txt 沒有被當成符合的檔案刪掉。
    assert_eq!(git(dir, &["status", "--porcelain"]), "?? keep.txt");
    assert_eq!(std::fs::read_to_string(dir.join("a.txt")).unwrap(), "one\n");
    assert!(dir.join("b.txt").exists() && dir.join("c.txt").exists());
    assert!(!dir.join("added.txt").exists());
}

/// 一個 bare 遠端加一份 clone（main 上有一個提交，已推送）。
fn remote_pair(root: &Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let bare = root.join("remote.git");
    let work = root.join("work");
    git(
        root,
        &["init", "-q", "--bare", "-b", "main", bare.to_str().unwrap()],
    );
    std::fs::create_dir_all(&work).unwrap();
    init(&work);
    write(&work, "a.txt", "one\ntwo\nthree\n");
    commit_all(&work, "init");
    git(&work, &["remote", "add", "origin", bare.to_str().unwrap()]);
    git(&work, &["push", "-q", "-u", "origin", "main"]);
    (bare, work)
}

fn clone(root: &Path, bare: &Path, name: &str) -> std::path::PathBuf {
    let other = root.join(name);
    git(
        root,
        &[
            "clone",
            "-q",
            bare.to_str().unwrap(),
            other.to_str().unwrap(),
        ],
    );
    git(&other, &["config", "user.name", "o"]);
    git(&other, &["config", "user.email", "o@example.com"]);
    other
}

#[tokio::test]
async fn pushes_and_pulls_with_a_bare_remote() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let (bare, work) = remote_pair(root);
    let other = clone(root, &bare, "other");
    let repo = Repo::open(&work).await.unwrap();

    // 新分支推送：設定上游。
    create_branch(
        &repo,
        &BranchRequest {
            name: "feat".into(),
            start: None,
            checkout: true,
        },
    )
    .await
    .unwrap();
    write(&work, "f.txt", "feat\n");
    commit_all(&work, "feat work");
    let preview = push_preview(&repo, None).await.unwrap();
    assert_eq!(
        (preview.target.as_str(), preview.new),
        ("origin/feat", true)
    );
    assert_eq!(preview.commits.len(), 1);
    let done = push(&repo, &PushRequest::default()).await.unwrap();
    assert_eq!(done.message, "已推送到 origin/feat 并设为上游");
    assert_eq!(
        git(&work, &["rev-parse", "--abbrev-ref", "feat@{u}"]),
        "origin/feat"
    );
    assert!(push_preview(&repo, None).await.unwrap().commits.is_empty());

    // 別人推了新的提交：這裡沒有新提交時直接快轉。
    checkout(
        &repo,
        &CheckoutRequest {
            branch: "main".into(),
            remote: false,
            autostash: false,
        },
    )
    .await
    .unwrap();
    write(&other, "o.txt", "other\n");
    commit_all(&other, "other work");
    git(&other, &["push", "-q", "origin", "main"]);
    let done = pull(&repo, &PullRequest::default()).await.unwrap();
    assert_eq!(done.message, "已快进 1 个提交");
    assert!(work.join("o.txt").exists());

    // 兩邊各有新的提交：auto 先不動手、問你；選變基就變基。
    write(&other, "o2.txt", "more\n");
    commit_all(&other, "more other work");
    git(&other, &["push", "-q", "origin", "main"]);
    write(&work, "w.txt", "mine\n");
    commit_all(&work, "my work");
    let done = pull(&repo, &PullRequest::default()).await.unwrap();
    assert_eq!(
        done.choice,
        Some(PullChoice {
            upstream: "origin/main".into(),
            ahead: 1,
            behind: 1
        })
    );
    assert_eq!(git(&work, &["log", "-1", "--format=%s"]), "my work");
    let done = pull(
        &repo,
        &PullRequest {
            mode: PullMode::Rebase,
            autostash: false,
        },
    )
    .await
    .unwrap();
    assert_eq!(done.message, "已把本地的 1 个提交变基到 origin/main");
    assert_eq!(git(&work, &["rev-list", "--count", "HEAD"]), "4");

    // 推送被拒絕（遠端有本地沒有的提交）。
    write(&other, "o3.txt", "again\n");
    commit_all(&other, "other again");
    git(&other, &["pull", "-q", "--rebase", "origin", "main"]);
    git(&other, &["push", "-q", "origin", "main"]);
    let error = push(&repo, &PushRequest::default()).await.unwrap_err();
    assert_eq!(error.kind, Kind::Rejected);
    assert_eq!(error.message, "远程有本地没有的提交，推送被拒绝");

    // 沒有上游：拉取時說清楚。
    git(&work, &["checkout", "-q", "-b", "lonely"]);
    assert_eq!(
        pull(&repo, &PullRequest::default()).await.unwrap_err().kind,
        Kind::NoUpstream
    );

    // 不切換就更新另一個分支（從上游快轉）。
    let done = update_branch(
        &repo,
        &UpdateRequest {
            name: "main".into(),
        },
    )
    .await;
    assert!(done.is_err(), "main 和上游分叉了，不能快轉");
    git(&work, &["branch", "-f", "behind", "origin/main~1"]);
    git(
        &work,
        &["branch", "--set-upstream-to=origin/main", "behind"],
    );
    let done = update_branch(
        &repo,
        &UpdateRequest {
            name: "behind".into(),
        },
    )
    .await
    .unwrap();
    assert_eq!(done.message, "已更新 behind");
    assert_eq!(
        git(&work, &["rev-parse", "behind"]),
        git(&work, &["rev-parse", "origin/main"])
    );

    // 刪除遠端分支。
    delete_branch(
        &repo,
        &DeleteRequest {
            name: "origin/feat".into(),
            remote: true,
            force: false,
        },
    )
    .await
    .unwrap();
    assert_eq!(git(&bare, &["branch", "--list", "feat"]), "");
}

#[tokio::test]
async fn merge_conflicts_stop_and_can_be_aborted_or_resolved() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "base\n");
    commit_all(dir, "init");
    git(dir, &["checkout", "-q", "-b", "feat"]);
    write(dir, "a.txt", "feat\n");
    commit_all(dir, "feat");
    git(dir, &["checkout", "-q", "main"]);
    write(dir, "a.txt", "main\n");
    commit_all(dir, "main");
    let repo = Repo::open(dir).await.unwrap();
    let request = MergeRequest {
        branch: "feat".into(),
        remote: false,
        autostash: false,
    };

    let error = merge(&repo, &request).await.unwrap_err();
    assert_eq!(error.kind, Kind::Conflict);
    let current = status(dir).await.unwrap();
    assert_eq!(
        current
            .operation
            .as_ref()
            .map(|op| (op.kind, op.subject.as_deref())),
        Some(("merge", Some("feat")))
    );
    assert_eq!(current.files[0].kind, "conflicted");
    // 還有衝突：「继续」不動手；中止回到原狀。
    assert_eq!(proceed(&repo).await.unwrap_err().kind, Kind::Conflict);
    abort(&repo).await.unwrap();
    assert_eq!(status(dir).await.unwrap().operation, None);
    assert_eq!(
        std::fs::read_to_string(dir.join("a.txt")).unwrap(),
        "main\n"
    );

    // 再來一次：標記為已解決時檔案裡還有衝突標記，要確認；用對方的版本解決後繼續。
    merge(&repo, &request).await.unwrap_err();
    let mark = ResolveRequest {
        path: "a.txt".into(),
        side: Side::Mark,
        force: false,
    };
    assert_eq!(
        resolve(&repo, &mark).await.unwrap_err().kind,
        Kind::Conflict
    );
    resolve(
        &repo,
        &ResolveRequest {
            side: Side::Theirs,
            ..mark
        },
    )
    .await
    .unwrap();
    let done = proceed(&repo).await.unwrap();
    assert_eq!(done.message, "已完成合并");
    assert_eq!(
        std::fs::read_to_string(dir.join("a.txt")).unwrap(),
        "feat\n"
    );
    assert_eq!(
        git(dir, &["log", "-1", "--format=%s"]),
        "Merge branch 'feat'"
    );

    // 未完全合併的分支：先問，強制才刪。
    git(dir, &["checkout", "-q", "-b", "side"]);
    write(dir, "s.txt", "side\n");
    commit_all(dir, "side");
    git(dir, &["checkout", "-q", "main"]);
    let delete = DeleteRequest {
        name: "side".into(),
        remote: false,
        force: false,
    };
    assert_eq!(
        delete_branch(&repo, &delete).await.unwrap_err().kind,
        Kind::NotMerged
    );
    delete_branch(
        &repo,
        &DeleteRequest {
            force: true,
            ..delete
        },
    )
    .await
    .unwrap();
    assert_eq!(git(dir, &["branch", "--list", "side"]), "");
    // 目前的分支不能刪。
    let current = DeleteRequest {
        name: "main".into(),
        remote: false,
        force: true,
    };
    assert_eq!(
        delete_branch(&repo, &current).await.unwrap_err().kind,
        Kind::Invalid
    );
}

#[tokio::test]
async fn checkout_blocked_by_changes_can_stash_them_along() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "base\n");
    write(dir, "b.txt", "base\n");
    commit_all(dir, "init");
    git(dir, &["checkout", "-q", "-b", "feat"]);
    write(dir, "a.txt", "feat\n");
    commit_all(dir, "feat");
    git(dir, &["checkout", "-q", "main"]);
    // 改了 a（feat 也改了 a）：切換會被擋住。
    write(dir, "a.txt", "local\n");
    write(dir, "b.txt", "local b\n");
    let repo = Repo::open(dir).await.unwrap();
    let request = CheckoutRequest {
        branch: "feat".into(),
        remote: false,
        autostash: false,
    };
    assert_eq!(
        checkout(&repo, &request).await.unwrap_err().kind,
        Kind::Dirty
    );
    // 贮藏後切換：b 的改動跟過去；a 恢復時有衝突，改動留在贮藏裡。
    let done = checkout(
        &repo,
        &CheckoutRequest {
            autostash: true,
            ..request
        },
    )
    .await
    .unwrap();
    assert_eq!(done.message, "已切换到 feat");
    assert_eq!(
        done.warning.map(|warning| warning.kind),
        Some(Kind::Conflict)
    );
    assert_eq!(git(dir, &["branch", "--show-current"]), "feat");
    assert_eq!(stashes(&repo).await.unwrap().len(), 1);
}

#[tokio::test]
async fn stash_reset_tag_cherry_pick_and_revert() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "one\n");
    commit_all(dir, "one");
    let first = git(dir, &["rev-parse", "HEAD"]);
    write(dir, "a.txt", "two\n");
    commit_all(dir, "two");
    let repo = Repo::open(dir).await.unwrap();

    // 贮藏：沒有改動時說清楚；有改動時贮藏、取消贮藏。
    assert_eq!(
        stash(&repo, &StashRequest::default())
            .await
            .unwrap_err()
            .kind,
        Kind::Nothing
    );
    write(dir, "a.txt", "wip\n");
    git(dir, &["add", "a.txt"]);
    write(dir, "n.txt", "new\n");
    stash(
        &repo,
        &StashRequest {
            message: Some("wip".into()),
            untracked: true,
        },
    )
    .await
    .unwrap();
    assert!(!dir.join("n.txt").exists());
    let list = stashes(&repo).await.unwrap();
    assert_eq!(list[0].message, "On main: wip");
    unstash(
        &repo,
        &StashTarget {
            index: 0,
            action: StashAction::Pop,
        },
    )
    .await
    .unwrap();
    assert!(dir.join("n.txt").exists());
    assert!(stashes(&repo).await.unwrap().is_empty());
    // 放回來時暫存區也恢復（--index）。
    assert_eq!(
        names(&git(dir, &["diff", "--cached", "--name-only"])),
        ["a.txt"]
    );
    git(dir, &["stash", "-q", "-u"]);

    // 標籤與重置。
    tag(
        &repo,
        &TagRequest {
            name: "v1".into(),
            hash: first[..8].into(),
            ..Default::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(git(dir, &["rev-parse", "v1"]), first);
    let bad = TagRequest {
        name: "-v".into(),
        hash: first.clone(),
        ..Default::default()
    };
    assert_eq!(tag(&repo, &bad).await.unwrap_err().kind, Kind::Invalid);
    let second = git(dir, &["rev-parse", "HEAD"]);
    reset(
        &repo,
        &ResetRequest {
            hash: first.clone(),
            mode: ResetMode::Soft,
        },
    )
    .await
    .unwrap();
    assert_eq!(git(dir, &["rev-parse", "HEAD"]), first);
    assert_eq!(
        names(&git(dir, &["diff", "--cached", "--name-only"])),
        ["a.txt"]
    );
    reset(
        &repo,
        &ResetRequest {
            hash: second.clone(),
            mode: ResetMode::Hard,
        },
    )
    .await
    .unwrap();
    assert_eq!(git(dir, &["status", "--porcelain"]), "");

    // 拣选另一個分支的提交、还原它。
    git(dir, &["checkout", "-q", "-b", "side", &first]);
    write(dir, "s.txt", "side\n");
    commit_all(dir, "side work");
    let side = git(dir, &["rev-parse", "HEAD"]);
    git(dir, &["checkout", "-q", "main"]);
    let done = cherry_pick(
        &repo,
        &HashRequest {
            hash: side.clone(),
            autostash: false,
        },
    )
    .await
    .unwrap();
    assert!(done.message.starts_with("已拣选"));
    assert!(dir.join("s.txt").exists());
    // 同一個改動再拣选一次：已經在了，不會停在一半。
    let again = cherry_pick(
        &repo,
        &HashRequest {
            hash: side.clone(),
            autostash: false,
        },
    )
    .await
    .unwrap_err();
    assert_eq!(again.kind, Kind::Nothing);
    assert_eq!(status(dir).await.unwrap().operation, None);
    let head = git(dir, &["rev-parse", "HEAD"]);
    revert(
        &repo,
        &HashRequest {
            hash: head,
            autostash: false,
        },
    )
    .await
    .unwrap();
    assert!(!dir.join("s.txt").exists());
    // 簽出提交（游離 HEAD）。
    detach(
        &repo,
        &HashRequest {
            hash: first.clone(),
            autostash: false,
        },
    )
    .await
    .unwrap();
    let current = status(dir).await.unwrap();
    assert_eq!((current.branch, current.head), (None, Some(first)));
    // hash 只收十六進位。
    let bad = HashRequest {
        hash: "HEAD~1".into(),
        autostash: false,
    };
    assert_eq!(revert(&repo, &bad).await.unwrap_err().kind, Kind::Invalid);
}

#[tokio::test]
async fn rebase_conflicts_report_progress() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    write(dir, "a.txt", "base\n");
    commit_all(dir, "init");
    git(dir, &["checkout", "-q", "-b", "feat"]);
    write(dir, "a.txt", "feat\n");
    commit_all(dir, "feat one");
    write(dir, "b.txt", "two\n");
    commit_all(dir, "feat two");
    git(dir, &["checkout", "-q", "main"]);
    write(dir, "a.txt", "main\n");
    commit_all(dir, "main");
    git(dir, &["checkout", "-q", "feat"]);
    let repo = Repo::open(dir).await.unwrap();
    let error = rebase(
        &repo,
        &RebaseRequest {
            onto: "main".into(),
            remote: false,
            autostash: false,
        },
    )
    .await
    .unwrap_err();
    assert_eq!(error.kind, Kind::Conflict);
    let operation = status(dir).await.unwrap().operation.unwrap();
    assert_eq!(
        (operation.kind, operation.subject.as_deref(), operation.step),
        ("rebase", Some("feat"), Some((1, 2)))
    );
    resolve(
        &repo,
        &ResolveRequest {
            path: "a.txt".into(),
            side: Side::Ours,
            force: false,
        },
    )
    .await
    .unwrap();
    // 用 ours（變基的目標 main）之後第一個提交變成空的：跳過它，第二個提交照常重放。
    skip(&repo).await.unwrap();
    assert_eq!(status(dir).await.unwrap().operation, None);
    assert_eq!(git(dir, &["log", "--format=%s", "-2"]), "feat two\nmain");
}

/// 前端解析出來的一段（跟 parseUnifiedDiff 一樣：開頭的行號、每一行含記號）。
fn hunk(path: &str, numbers: (u32, u32, u32, u32), lines: &[&str]) -> HunkRequest {
    HunkRequest {
        path: path.into(),
        old_start: numbers.0,
        old_lines: numbers.1,
        new_start: numbers.2,
        new_lines: numbers.3,
        lines: lines.iter().map(|line| line.to_string()).collect(),
    }
}

#[test]
fn a_single_hunk_is_cut_out_with_its_header() {
    let diff = "diff --git a/sub/a.txt b/sub/a.txt\nindex 1..2 100644\n--- a/sub/a.txt\n+++ b/sub/a.txt\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n@@ -9,2 +9,2 @@ fn x\n-y\n\\ No newline at end of file\n+Y\n\\ No newline at end of file\n";
    // 第二段：檔頭照原樣，「檔尾沒有換行」的註記留著；比對時不算註記。
    let patch = hunk_patch(diff, &hunk("sub/a.txt", (9, 2, 9, 2), &["-y", "+Y"])).unwrap();
    assert_eq!(
        patch,
        "diff --git a/sub/a.txt b/sub/a.txt\nindex 1..2 100644\n--- a/sub/a.txt\n+++ b/sub/a.txt\n@@ -9,2 +9,2 @@ fn x\n-y\n\\ No newline at end of file\n+Y\n\\ No newline at end of file\n"
    );
    // 行號一樣、內容不一樣（檔案又改了）：不給。
    let stale = hunk_patch(
        diff,
        &hunk("sub/a.txt", (1, 3, 1, 3), &[" a", "-b", "+X", " c"]),
    );
    assert!(stale.unwrap_err().message.contains("已经变了"));
    assert!(hunk_patch(
        "Binary files a/x and b/x differ\n",
        &hunk("x", (1, 1, 1, 1), &[])
    )
    .is_err());
}

#[tokio::test]
async fn reverts_only_the_chosen_hunk() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path();
    init(dir);
    let original: String = ('a'..='l').map(|letter| format!("{letter}\n")).collect();
    write(dir, "sub/file.txt", &original);
    commit_all(dir, "init");
    write(
        dir,
        "sub/file.txt",
        &original.replace("b\n", "B\n").replace("k\n", "K\n"),
    );
    write(dir, "sub/new.txt", "x\n");
    // 會話在子目錄裡：路徑相對子目錄。
    let repo = Repo::open(&dir.join("sub")).await.unwrap();
    let second = hunk(
        "file.txt",
        (8, 5, 8, 5),
        &[" h", " i", " j", "-k", "+K", " l"],
    );
    let done = revert_hunk(&repo, &second).await.unwrap();
    assert_eq!(done.message, "已撤销 file.txt 的一段改动");
    assert_eq!(
        std::fs::read_to_string(dir.join("sub/file.txt")).unwrap(),
        original.replace("b\n", "B\n")
    );
    // 同一段再撤銷一次：已經沒有這一段了，什麼都不動。
    assert!(revert_hunk(&repo, &second)
        .await
        .unwrap_err()
        .message
        .contains("已经变了"));
    // 新檔不能撤銷其中一段（整個檔案用放弃更改）。
    let new = hunk("new.txt", (0, 0, 1, 1), &["+x"]);
    assert!(revert_hunk(&repo, &new)
        .await
        .unwrap_err()
        .message
        .contains("放弃更改"));
    assert!(!repo.git_dir.join("tap-code-revert-hunk.patch").exists());
}
