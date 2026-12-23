//! 以真的 Git 和成對的測試 Core 驗證接收；檔案、憑據和程序都屬於臨時測試目錄。
use crate::pool_read::{group_alive, quote, Lab};
use futures_util::{SinkExt, StreamExt};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    os::unix::fs::{symlink, PermissionsExt},
    path::{Path, PathBuf},
    process::{Output, Stdio},
    time::Duration,
};
use tap_code_server::pool::{
    frame::{self, Frame},
    shadow::SharePaths,
};
use tokio::{
    io::AsyncWriteExt,
    time::{timeout, Instant},
};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

const WAIT: Duration = Duration::from_secs(30);

pub(super) fn source(lab: &Lab) -> PathBuf {
    lab.root.path().join("source")
}
pub(super) fn paths(lab: &Lab) -> SharePaths {
    SharePaths::for_share(lab.a.data_dir(), &lab.share)
}
fn url(lab: &Lab) -> String {
    format!("tap-pool://{}/{}", lab.server, lab.share)
}

pub(super) async fn clone(lab: &Lab, name: &str) -> PathBuf {
    let work = lab.root.path().join(name);
    lab.git(
        lab.root.path(),
        &["clone", "-q", &url(lab), work.to_str().unwrap()],
    )
    .await;
    work
}

pub(super) async fn push(lab: &Lab, work: &Path, refs: &[&str]) -> Output {
    timeout(
        WAIT,
        lab.git_command(work)
            .args(["push", "origin"])
            .args(refs)
            .output(),
    )
    .await
    .unwrap()
    .unwrap()
}

pub(super) async fn stage(lab: &Lab, work: &Path) {
    lab.git(work, &["add", "-A"]).await;
    lab.git(work, &["commit", "-qm", "Test change"]).await;
}

pub(super) async fn details(lab: &Lab) -> Value {
    let (status, value) = lab
        .a_call(Method::GET, &format!("/pool/shares/{}", lab.share), None)
        .await;
    assert_eq!(status, 200, "{value}");
    value
}

fn assert_ok(out: &Output) {
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

pub(super) async fn wait_for(label: &str, mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + WAIT;
    while !condition() {
        assert!(Instant::now() < deadline, "等待超时：{label}");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

fn no_temps(path: &Path) -> bool {
    fs::read_dir(path).unwrap().all(|e| {
        let e = e.unwrap();
        !e.file_name().to_string_lossy().starts_with(".tap-pool-")
            && (!e.file_type().unwrap().is_dir() || no_temps(&e.path()))
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_applies_all_file_changes_without_touching_a_git_or_exclusions() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    lab.git(&src, &["add", "hello.txt"]).await;
    let own_index = fs::read(src.join(".git/index")).unwrap();
    let own_head = fs::read(src.join(".git/HEAD")).unwrap();
    fs::create_dir_all(src.join("nested/.git")).unwrap();
    fs::write(src.join("nested/.git/config"), "untouched").unwrap();
    symlink("hello.txt", src.join("skip-link")).unwrap();
    fs::write(src.join("excluded.log"), "local only").unwrap();
    fs::write(src.join("bye.txt"), "delete me").unwrap();
    fs::write(src.join("rename-from"), "move").unwrap();
    fs::write(src.join("exec"), "executable later").unwrap();
    fs::write(src.join("file-to-dir"), "file before").unwrap();
    fs::create_dir(src.join("dir-to-file")).unwrap();
    fs::write(src.join("dir-to-file/old"), "file in dir before").unwrap();
    #[cfg(unix)]
    fs::hard_link(src.join("exec"), lab.root.path().join("exec-outside")).unwrap();
    assert_eq!(
        lab.a_call(
            Method::PATCH,
            &format!("/pool/shares/{}", lab.share),
            Some(json!({"excludes":["*.log"]}))
        )
        .await
        .0,
        200
    );
    let work = clone(&lab, "replica").await;
    fs::write(work.join("hello.txt"), "changed by B").unwrap();
    fs::remove_file(work.join("bye.txt")).unwrap();
    fs::rename(work.join("rename-from"), work.join("重新 命名")).unwrap();
    fs::set_permissions(work.join("exec"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::remove_file(work.join("file-to-dir")).unwrap();
    fs::create_dir(work.join("file-to-dir")).unwrap();
    fs::write(work.join("file-to-dir/new"), "new nested").unwrap();
    fs::remove_dir_all(work.join("dir-to-file")).unwrap();
    fs::write(work.join("dir-to-file"), "now a file").unwrap();
    stage(&lab, &work).await;
    let want = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let pushed = push(&lab, &work, &["HEAD:main"]).await;
    assert_ok(&pushed);
    assert!(String::from_utf8_lossy(&pushed.stderr).contains("已写回"));
    let result = details(&lab).await;
    assert_eq!(result["transactions"][0]["state"], "synced", "{result}");
    assert_eq!(result["head"], want.trim());
    assert_eq!(result["appliedCommit"], want.trim());
    lab.git(&work, &["fetch", "origin"]).await;
    assert_eq!(details(&lab).await["head"], want.trim());
    assert_eq!(fs::read(src.join(".git/index")).unwrap(), own_index);
    assert_eq!(fs::read(src.join(".git/HEAD")).unwrap(), own_head);
    assert_eq!(
        fs::read(src.join("nested/.git/config")).unwrap(),
        b"untouched"
    );
    assert_eq!(fs::read(src.join("excluded.log")).unwrap(), b"local only");
    assert!(fs::symlink_metadata(src.join("skip-link"))
        .unwrap()
        .is_symlink());
    for (file, content) in [
        ("hello.txt", "changed by B"),
        ("重新 命名", "move"),
        ("file-to-dir/new", "new nested"),
        ("dir-to-file", "now a file"),
    ] {
        assert_eq!(fs::read_to_string(src.join(file)).unwrap(), content);
    }
    assert!(!src.join("bye.txt").exists());
    assert!(fs::metadata(src.join("exec")).unwrap().permissions().mode() & 0o100 != 0);
    assert!(
        fs::metadata(lab.root.path().join("exec-outside"))
            .unwrap()
            .permissions()
            .mode()
            & 0o100
            == 0
    );
    assert!(no_temps(&src));
    lab.git(&paths(&lab).shadow_git, &["fsck", "--full"]).await;
    lab.clean_groups().await;
}

async fn unchanged(lab: &Lab, head: &Value, out: Output, hint: &str) {
    assert!(!out.status.success(), "应拒绝：{hint}");
    let error = String::from_utf8_lossy(&out.stderr);
    assert!(error.contains(hint), "期望 {hint}，实际：{error}");
    assert_eq!(&details(lab).await["head"], head);
    assert_eq!(fs::read(source(lab).join("hello.txt")).unwrap(), b"v1\n");
    assert_eq!(fs::read_dir(source(lab)).unwrap().count(), 1);
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rejects_bad_paths_types_and_intermediate_commit_without_touching_a() {
    let lab = Lab::new(true).await;
    assert_eq!(
        lab.a_call(
            Method::PATCH,
            &format!("/pool/shares/{}", lab.share),
            Some(json!({"excludes":["skip/","*.log"]}))
        )
        .await
        .0,
        200
    );
    let base = details(&lab).await["head"].clone();
    for (bad, hint) in [
        (".gitmodules", "不允许的路径"),
        (".tap-pool-test", "不允许的路径"),
        ("skip/item", "路径在排除规则内"),
        ("debug.log", "路径在排除规则内"),
        ("bad\nname", "不允许的文件名"),
    ] {
        let work = clone(&lab, &uuid::Uuid::new_v4().to_string()).await;
        let file = work.join(bad);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "rejected").unwrap();
        stage(&lab, &work).await;
        unchanged(&lab, &base, push(&lab, &work, &["HEAD:main"]).await, hint).await;
    }
    let work = clone(&lab, "symlink-and-intermediate").await;
    symlink("hello.txt", work.join("invalid-link")).unwrap();
    stage(&lab, &work).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "不允许符号链接",
    )
    .await;
    fs::remove_file(work.join("invalid-link")).unwrap();
    fs::write(work.join("ok.txt"), "valid final tree").unwrap();
    stage(&lab, &work).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "不允许符号链接",
    )
    .await;
    let work = clone(&lab, "submodule").await;
    let head = lab.git(&work, &["rev-parse", "HEAD"]).await;
    lab.git(
        &work,
        &[
            "update-index",
            "--add",
            "--cacheinfo",
            &format!("160000,{},module", head.trim()),
        ],
    )
    .await;
    lab.git(&work, &["commit", "-qm", "gitlink"]).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "不允许子模块",
    )
    .await;
    let work = clone(&lab, "case").await;
    // 直接造兩個不同名稱的索引項，在大小寫不敏感的測試卷上也能送出碰撞樹。
    let oid = lab.git(&work, &["rev-parse", "HEAD:hello.txt"]).await;
    for file in ["README.md", "readme.md"] {
        lab.git(
            &work,
            &[
                "update-index",
                "--add",
                "--cacheinfo",
                &format!("100644,{},{}", oid.trim(), file),
            ],
        )
        .await;
    }
    lab.git(&work, &["commit", "-qm", "case collision"]).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "大小写冲突",
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rejects_bad_refs_blob_total_size_and_commit_count() {
    let lab = Lab::with_limits(true, Some((1, 2))).await;
    let base = details(&lab).await["head"].clone();
    let work = clone(&lab, "refs").await;
    fs::write(work.join("draft"), "not published").unwrap();
    stage(&lab, &work).await;
    for (refs, hint) in [
        (vec!["HEAD:refs/heads/other"], "只接受 refs/heads/main"),
        (vec!["HEAD:refs/tags/test"], "只接受 refs/heads/main"),
        (vec!["HEAD:main", "HEAD:other"], "一次只能更新一个引用"),
        (vec![":main"], "不允许删除分支"),
    ] {
        unchanged(&lab, &base, push(&lab, &work, &refs).await, hint).await;
    }
    let work = clone(&lab, "size").await;
    fs::write(work.join("big"), vec![1; 1024 * 1024 + 1]).unwrap();
    stage(&lab, &work).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "文件超过大小上限",
    )
    .await;
    let work = clone(&lab, "total").await;
    for i in 0..3 {
        fs::write(work.join(i.to_string()), vec![i; 768 * 1024]).unwrap();
    }
    stage(&lab, &work).await;
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["HEAD:main"]).await,
        "共享文件夹超过大小上限",
    )
    .await;
    let work = clone(&lab, "commit-count").await;
    let mut input = String::new();
    for i in 0..1001_u64 {
        input.push_str(&format!(
            "commit refs/heads/long\ncommitter Test <test@example.invalid> {} +0000\ndata 3\nnew\n",
            1_700_000_000 + i
        ));
        if i == 0 {
            input.push_str(&format!("from {}\n", base.as_str().unwrap()));
        }
        input.push('\n');
    }
    let mut git = lab
        .git_command(&work)
        .args(["fast-import", "--quiet"])
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    git.stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .await
        .unwrap();
    assert!(timeout(WAIT, git.wait()).await.unwrap().unwrap().success());
    unchanged(
        &lab,
        &base,
        push(&lab, &work, &["long:main"]).await,
        "上限 1000 个",
    )
    .await;
}

pub(super) fn background_push(lab: &Lab, work: &Path) -> tokio::task::JoinHandle<Output> {
    let mut cmd = lab.git_command(work);
    cmd.args(["push", "origin", "HEAD:main"]);
    tokio::spawn(async move { timeout(WAIT, cmd.output()).await.unwrap().unwrap() })
}

pub(super) fn hold(lab: &Lab, when: &str) -> PathBuf {
    let path = lab.root.path().join(format!("receive-{when}"));
    fs::write(&path, b"").unwrap();
    path
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_changed_after_snapshot_is_rejected_before_ref_update() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "preflight").await;
    let old = details(&lab).await["head"].clone();
    fs::write(work.join("hello.txt"), "incoming").unwrap();
    fs::write(work.join("z.txt"), "not published").unwrap();
    stage(&lab, &work).await;
    let gate = hold(&lab, "before");
    let job = background_push(&lab, &work);
    wait_for("接收前闸门", || gate.with_extension("seen").exists()).await;
    fs::write(source(&lab).join("hello.txt"), "local edit").unwrap();
    fs::remove_file(gate).unwrap();
    let out = job.await.unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("请拉取后再推送"));
    assert_eq!(details(&lab).await["head"], old);
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"local edit"
    );
    assert!(!source(&lab).join("z.txt").exists());
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn non_fast_forward_then_rebase_preserves_both_sides() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "diverged").await;
    fs::write(work.join("b-edit"), "B edit").unwrap();
    stage(&lab, &work).await;
    fs::write(source(&lab).join("a-edit"), "A edit").unwrap();
    let denied = push(&lab, &work, &["HEAD:main"]).await;
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("fetch first"));
    let denied = push(&lab, &work, &["+HEAD:main"]).await;
    assert!(!denied.status.success());
    assert!(String::from_utf8_lossy(&denied.stderr).contains("只接受快进更新"));
    assert!(!source(&lab).join("b-edit").exists());
    lab.git(&work, &["pull", "--rebase", "origin", "main"])
        .await;
    assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
    assert_eq!(fs::read(source(&lab).join("a-edit")).unwrap(), b"A edit");
    assert_eq!(fs::read(source(&lab).join("b-edit")).unwrap(), b"B edit");
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_changed_after_receive_blocks_reads_and_keeps_both_versions() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "conflict").await;
    let base = details(&lab).await["head"].clone();
    fs::write(work.join("hello.txt"), "B version").unwrap();
    fs::write(work.join("a-sooner"), "must not apply").unwrap();
    stage(&lab, &work).await;
    let want = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let (mut events, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", lab.a.address))
            .await
            .unwrap();
    events
        .send(Message::Text(
            json!({"type":"auth","token":lab.a.token})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    crate::common::until_match(&mut events, "sessions", |_| true).await;
    let gate = hold(&lab, "after");
    let job = background_push(&lab, &work);
    wait_for("引用推进后的闸门", || {
        gate.with_extension("seen").exists()
    })
    .await;
    fs::write(source(&lab).join("hello.txt"), "A version").unwrap();
    fs::remove_file(gate).unwrap();
    let result = job.await.unwrap();
    assert!(!result.status.success());
    assert!(String::from_utf8_lossy(&result.stderr).contains("推送已收下，但写回已停止"));
    let snapshot = details(&lab).await;
    let event = crate::common::until_match(&mut events, "pool", |value| {
        value["state"] == "recovery_required"
    })
    .await;
    assert_eq!(
        event,
        json!({"type":"pool","shareId":lab.share,"tx":snapshot["blockedTx"],"state":"recovery_required"})
    );
    assert_eq!(snapshot["state"], "blocked");
    assert_eq!(snapshot["head"], want.trim());
    assert_eq!(snapshot["appliedCommit"], base);
    assert_eq!(snapshot["transactions"][0]["state"], "recovery_required");
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"A version"
    );
    assert!(!source(&lab).join("a-sooner").exists());
    let artifacts = paths(&lab)
        .recovery_dir
        .join(snapshot["blockedTx"].as_str().unwrap());
    assert_eq!(
        fs::read(artifacts.join("backup/hello.txt")).unwrap(),
        b"v1\n"
    );
    assert_eq!(
        fs::read(artifacts.join("incoming/hello.txt")).unwrap(),
        b"B version"
    );
    let fetch = timeout(
        WAIT,
        lab.git_command(&work).args(["fetch", "origin"]).output(),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(!fetch.status.success());
    assert!(String::from_utf8_lossy(&fetch.stderr).contains("待处理的写回冲突"));
    lab.clean_groups().await;
}

async fn next_frame(socket: &mut tokio::net::UnixStream) -> Option<Frame> {
    timeout(WAIT, frame::read_frame(socket))
        .await
        .unwrap()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disconnect_halfway_through_pack_kills_only_the_receive_group_and_allows_retry() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "partial").await;
    let old = details(&lab).await["head"].as_str().unwrap().to_owned();
    fs::write(work.join("hello.txt"), "B afterwards").unwrap();
    stage(&lab, &work).await;
    let new = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let objects = paths(&lab).shadow_git.join("objects");
    let unrelated = objects.join("tmp_objdir-incoming-owned-before-this-stream");
    fs::create_dir(&unrelated).unwrap();
    let mut socket = lab.local().await;
    let mut open = lab.open(true);
    open.service = "git-receive-pack".into();
    open.git_protocol = None;
    frame::write_frame(&mut socket, &Frame::Open(open))
        .await
        .unwrap();
    assert!(matches!(
        next_frame(&mut socket).await,
        Some(Frame::Ready(_))
    ));
    assert!(matches!(
        next_frame(&mut socket).await,
        Some(Frame::Data(_))
    ));
    let update = format!("{old} {} refs/heads/main\n", new.trim());
    let mut bytes = format!("{:04x}{update}0000", update.len() + 4).into_bytes();
    bytes.extend_from_slice(b"PACK\x00\x00\x00\x02\x00\x00\x00\x02\x31\x78\x01");
    frame::write_frame(&mut socket, &Frame::Data(bytes))
        .await
        .unwrap();
    wait_for("Git 接收隔离区", || {
        had_quarantine(&objects, &unrelated)
    })
    .await;
    drop(socket); // 沒有送 EOF，A 不得繼續提交。
    lab.clean_groups().await;
    wait_for("Git 移除接收隔离区", || {
        !had_quarantine(&objects, &unrelated)
    })
    .await;
    assert!(unrelated.is_dir(), "不能清理本流开始前就已有的隔离区");
    assert_eq!(details(&lab).await["head"], old);
    assert_eq!(fs::read(source(&lab).join("hello.txt")).unwrap(), b"v1\n");
    assert!(!paths(&lab).shadow_git.join("refs/heads/main.lock").exists());
    assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"B afterwards"
    );
    lab.clean_groups().await;
}

fn had_quarantine(objects: &Path, except: &Path) -> bool {
    fs::read_dir(objects)
        .unwrap()
        .filter_map(Result::ok)
        .any(|e| {
            e.path() != except
                && e.file_name()
                    .to_string_lossy()
                    .starts_with("tmp_objdir-incoming-")
        })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disconnect_after_hook_entry_finishes_writeback_and_fetch_confirms_result() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "protected").await;
    fs::write(work.join("hello.txt"), "received after disconnect").unwrap();
    stage(&lab, &work).await;
    let expected = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let hook = paths(&lab).shadow_git.join("hooks/pre-receive");
    let real = lab.root.path().join("real-pre-receive");
    fs::rename(&hook, &real).unwrap();
    let gate = hold(&lab, "hook");
    let reached = gate.with_extension("seen");
    fs::write(&hook, format!("#!/bin/sh\n{} \"$@\" || exit $?\n: > {}\nn=0\nwhile [ -f {} ] && [ \"$n\" -lt 1200 ]; do sleep .025; n=$((n+1)); done\n", quote(&real), quote(&reached), quote(&gate))).unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
    let job = background_push(&lab, &work);
    wait_for("pre-receive 标记", || reached.exists()).await;
    assert_eq!(
        lab.b_call(
            Method::PUT,
            &format!("/servers/{}/connection", lab.server),
            Some(json!({"connected":false}))
        )
        .await
        .0,
        200
    );
    let dropped = job.await.unwrap();
    assert!(!dropped.status.success());
    assert!(lab.groups().iter().any(|&group| group_alive(group)));
    fs::remove_file(gate).unwrap();
    lab.clean_groups().await;
    assert_eq!(
        lab.b_call(
            Method::PUT,
            &format!("/servers/{}/connection", lab.server),
            Some(json!({"connected":true}))
        )
        .await
        .0,
        200
    );
    lab.git(&work, &["fetch", "origin"]).await;
    assert_eq!(
        lab.git(&work, &["rev-parse", "origin/main"]).await,
        expected
    );
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"received after disconnect"
    );
    assert_eq!(details(&lab).await["transactions"][0]["state"], "synced");
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn startup_waits_for_orphan_receive_then_recovers_before_opening_routes() {
    let mut lab = Lab::new(true).await;
    let work = clone(&lab, "restart").await;
    fs::write(work.join("hello.txt"), "committed before crash").unwrap();
    stage(&lab, &work).await;
    let new = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let gate = hold(&lab, "after");
    let job = background_push(&lab, &work);
    wait_for("引用已推进", || gate.with_extension("seen").exists()).await;
    lab.a.stop(); // 只 SIGKILL 此測試開的 Core；讓它的 receive-pack 繼續持有鎖。
    assert!(!job.await.unwrap().status.success());
    assert!(lab.groups().iter().any(|&group| group_alive(group)));
    let log = lab.a.data_dir().join("logs/tap-code.log");
    let scratch = lab.root.path().to_path_buf();
    let source_path = source(&lab);
    // restart_with 等到啟動訊息才返回；另用測試執行緒放行持鎖的接收，不掛住 async runtime。
    let release = std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + WAIT;
        let expected = "正在等待上一次共享接收程序退出";
        let waited = loop {
            if fs::read_to_string(&log).is_ok_and(|text| text.contains(expected)) {
                break true;
            }
            if std::time::Instant::now() >= deadline {
                break false;
            }
            std::thread::sleep(Duration::from_millis(25));
        };
        let before = fs::read(source_path.join("hello.txt")).unwrap();
        fs::remove_file(gate).unwrap();
        assert!(waited, "Core 未等待残留接收程序");
        assert_eq!(before, b"v1\n");
    });
    lab.a.restart_with(|cmd, _| Lab::configure_a(cmd, &scratch));
    release.join().unwrap();
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"committed before crash"
    );
    let info = details(&lab).await;
    assert_eq!(info["transactions"][0]["state"], "synced");
    assert_eq!(info["head"], new.trim());
    assert_eq!(info["appliedCommit"], new.trim());
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn concurrent_reader_waits_until_the_push_has_written_back() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "writes-first").await;
    fs::write(work.join("hello.txt"), "pushed version").unwrap();
    stage(&lab, &work).await;
    let next = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let gate = hold(&lab, "before");
    let job = background_push(&lab, &work);
    wait_for("推送拿到目录锁", || {
        gate.with_extension("seen").exists()
    })
    .await;
    let mut reader = lab.local().await;
    frame::write_frame(&mut reader, &Frame::Open(lab.open(true)))
        .await
        .unwrap();
    let seen = {
        // 留在同一個 future，避免取消已讀半框的讀取動作。
        let ready = async { frame::read_frame(&mut reader).await.unwrap() };
        tokio::pin!(ready);
        assert!(timeout(Duration::from_millis(300), &mut ready)
            .await
            .is_err());
        fs::remove_file(gate).unwrap();
        assert_ok(&job.await.unwrap());
        timeout(WAIT, ready).await.unwrap()
    };
    assert!(
        matches!(seen, Some(Frame::Ready(ready)) if ready.head.as_deref() == Some(next.trim()))
    );
    assert_eq!(
        fs::read(source(&lab).join("hello.txt")).unwrap(),
        b"pushed version"
    );
    // 等這個使用者的程序完成，再檢查所有記下的程序組。
    assert!(matches!(
        next_frame(&mut reader).await,
        Some(Frame::Data(_))
    ));
    frame::write_frame(&mut reader, &Frame::cancel("test complete"))
        .await
        .unwrap();
    lab.clean_groups().await;
}

async fn git_input(lab: &Lab, work: &Path, args: &[&str], bytes: &[u8]) -> String {
    let mut child = lab
        .git_command(work)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(bytes).await.unwrap();
    let out = timeout(WAIT, child.wait_with_output())
        .await
        .unwrap()
        .unwrap();
    assert_ok(&out);
    String::from_utf8(out.stdout).unwrap().trim().into()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fsck_rejects_literal_git_directories_and_dotdot_trees() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "literal-tree").await;
    let base = details(&lab).await["head"].clone();
    let sha = lab.git(&work, &["rev-parse", "HEAD:hello.txt"]).await;
    fn object(mode: &str, name: &str, hex: &str) -> Vec<u8> {
        let mut bytes = format!("{mode} {name}\0").into_bytes();
        bytes.extend(
            (0..40)
                .step_by(2)
                .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()),
        );
        bytes
    }
    let hash = ["hash-object", "--literally", "-t", "tree", "-w", "--stdin"];
    let dot = git_input(&lab, &work, &hash, &object("100644", "..", sha.trim())).await;
    let config = git_input(&lab, &work, &hash, &object("100644", "config", sha.trim())).await;
    let upper = git_input(&lab, &work, &hash, &object("40000", ".GIT", &config)).await;
    let inner = git_input(&lab, &work, &hash, &object("40000", ".git", &config)).await;
    let nested = git_input(&lab, &work, &hash, &object("40000", "nested", &inner)).await;
    for (tree, hint) in [
        (dot, "hasDotdot"),
        (upper, "hasDotgit"),
        (nested, "hasDotgit"),
    ] {
        let commit = lab
            .git(
                &work,
                &[
                    "commit-tree",
                    &tree,
                    "-p",
                    base.as_str().unwrap(),
                    "-m",
                    "invalid test tree",
                ],
            )
            .await;
        unchanged(
            &lab,
            &base,
            push(&lab, &work, &[&format!("{}:main", commit.trim())]).await,
            hint,
        )
        .await;
    }
}

/// 送 SIGTERM 並等執行內核自己結束；`wait` 內沒結束就算失敗。
async fn terminate(lab: &mut Lab, wait: Duration) -> Duration {
    let mut child = lab.a.child.take().unwrap();
    // SAFETY：只對這個測試自己開的執行內核送訊號。
    unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            // 被訊號中止不算正常停止：恢復開始前就該登記好停止訊號。
            assert!(status.success(), "执行内核不是正常结束：{status}");
            return start.elapsed();
        }
        if start.elapsed() > wait {
            let _ = child.kill();
            let _ = child.wait();
            panic!("执行内核没有在时限内结束");
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// 正常停止時推送正卡在 hook 結束前（引用未動）或引用已更新之後：都要在 systemd 的 30 秒之內結束，而且不再啟動
/// 也不會把 `index.lock` 留在使用者的倉庫。
async fn stop_while_receiving(when: &str) {
    let mut lab = Lab::new(true).await;
    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    lab.git(&src, &["add", "-A"]).await;
    lab.git(&src, &["commit", "-qm", "init"]).await;
    let work = clone(&lab, "stopping").await;
    fs::write(work.join("hello.txt"), "written after restart").unwrap();
    stage(&lab, &work).await;
    let gate = hold(&lab, when);
    if when == "hook" {
        let hook = paths(&lab).shadow_git.join("hooks/pre-receive");
        let real = lab.root.path().join("real-pre-receive");
        fs::rename(&hook, &real).unwrap();
        fs::write(
            &hook,
            format!(
                "#!/bin/sh\n{} \"$@\" || exit $?\n: > {}\nwhile [ -f {} ]; do sleep .025; done\n",
                quote(&real),
                quote(&gate.with_extension("seen")),
                quote(&gate)
            ),
        )
        .unwrap();
        fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let job = background_push(&lab, &work);
    wait_for("接收已持鎖", || gate.with_extension("seen").exists()).await;
    let lock = src.join(".git/index.lock");
    assert!(lock.exists());
    terminate(&mut lab, Duration::from_secs(20)).await;
    assert!(!job.await.unwrap().status.success());
    assert!(!lock.exists(), "{when}：停止後鎖還在");
    assert!(no_temps(&src));
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
    lab.git(
        &src,
        &["commit", "-q", "--allow-empty", "-m", "still usable"],
    )
    .await;

    fs::remove_file(gate).unwrap();
    let scratch = lab.root.path().to_path_buf();
    for _ in 0..2 {
        lab.a.restart_with(|cmd, _| Lab::configure_a(cmd, &scratch));
        assert_eq!(details(&lab).await["state"], "active");
        if when == "after" {
            assert_eq!(
                fs::read(src.join("hello.txt")).unwrap(),
                b"written after restart"
            );
            assert_eq!(details(&lab).await["transactions"][0]["state"], "synced");
        } else {
            assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
        }
        assert!(!lock.exists());
    }
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stopping_before_the_reference_moves_releases_the_source() {
    stop_while_receiving("hook").await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stopping_after_the_reference_moves_releases_the_source_and_resumes() {
    stop_while_receiving("after").await;
}

/// 寫回途中正常停止：這次寫回會做完才結束，停止後來源是推送後的完整狀態，沒有鎖也沒有暫存檔。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stopping_during_writeback_finishes_it_before_exiting() {
    const COUNT: usize = 600;
    let mut lab = Lab::new(true).await;
    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    let name = |i: usize| format!("data/item-{i:04}");
    fs::create_dir(src.join("data")).unwrap();
    for i in 0..COUNT {
        fs::write(src.join(name(i)), "old").unwrap();
    }
    lab.git(&src, &["add", "-A"]).await;
    lab.git(&src, &["commit", "-qm", "init"]).await;
    let work = clone(&lab, "midway").await;
    for i in 0..COUNT {
        fs::write(work.join(name(i)), "new content").unwrap();
    }
    stage(&lab, &work).await;
    let written = |root: &Path| {
        (0..COUNT)
            .filter(|&i| fs::read(root.join(name(i))).is_ok_and(|text| text == b"new content"))
            .count()
    };
    let job = background_push(&lab, &work);
    let deadline = Instant::now() + WAIT;
    let progress = loop {
        assert!(Instant::now() < deadline, "没有开始写回");
        match written(&src) {
            0 => tokio::time::sleep(Duration::from_millis(1)).await,
            some => break some,
        }
    };
    assert!(progress < COUNT, "寫回已經做完，沒有測到途中");
    assert!(src.join(".git/index.lock").exists());
    terminate(&mut lab, Duration::from_secs(20)).await;
    let _ = job.await.unwrap();
    assert!(!src.join(".git/index.lock").exists(), "停止後鎖還在");
    assert_eq!(written(&src), COUNT);
    assert!(no_temps(&src));

    let scratch = lab.root.path().to_path_buf();
    lab.a.restart_with(|cmd, _| Lab::configure_a(cmd, &scratch));
    let info = details(&lab).await;
    assert_eq!(info["state"], "active");
    assert_eq!(info["transactions"][0]["state"], "synced");
    assert_eq!(written(&src), COUNT);
    lab.clean_groups().await;
}

/// 啟動時正在等上一次的接收程序退出：這時被要求停止要立刻結束，不等滿十分鐘。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stopping_while_startup_waits_for_an_orphan_receive_ends_promptly() {
    let mut lab = Lab::new(true).await;
    let work = clone(&lab, "orphan").await;
    fs::write(work.join("hello.txt"), "later").unwrap();
    stage(&lab, &work).await;
    let gate = hold(&lab, "after");
    let job = background_push(&lab, &work);
    wait_for("引用已推进", || gate.with_extension("seen").exists()).await;
    lab.a.stop();
    assert!(!job.await.unwrap().status.success());
    let log = lab.a.data_dir().join("logs/tap-code.log");
    let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_tap-code-server"));
    command
        .args(["--data-dir", lab.a.data_dir().to_str().unwrap()])
        .args(["serve", "--listen", "127.0.0.1:0"])
        .env("TAP_CODE_PRICES_AUTO_SYNC", "0")
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    Lab::configure_a(&mut command, lab.root.path());
    lab.a.child = Some(command.spawn().unwrap());
    wait_for("启动等待接收退出", || {
        fs::read_to_string(&log).is_ok_and(|text| text.contains("正在等待上一次共享接收程序退出"))
    })
    .await;
    let took = terminate(&mut lab, Duration::from_secs(10)).await;
    assert!(took < Duration::from_secs(3), "{took:?}");
    fs::remove_file(gate).unwrap();
    lab.clean_groups().await;
    let scratch = lab.root.path().to_path_buf();
    for _ in 0..2 {
        lab.a.restart_with(|cmd, _| Lab::configure_a(cmd, &scratch));
        assert_eq!(fs::read(source(&lab).join("hello.txt")).unwrap(), b"later");
        assert_eq!(details(&lab).await["state"], "active");
    }
}

/// hook 留下一個關閉了標準輸出的後代：等滿時限後轉為等待，不寫回也不要求人工處理；後代離開後自動完成。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_descendant_left_by_the_receive_is_waited_for_in_the_background() {
    let mut lab = Lab::new(true).await;
    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    lab.git(&src, &["add", "-A"]).await;
    lab.git(&src, &["commit", "-qm", "init"]).await;
    let work = clone(&lab, "lingering").await;
    fs::write(work.join("hello.txt"), "written later").unwrap();
    stage(&lab, &work).await;
    let gate = hold(&lab, "descendant");
    let hook = paths(&lab).shadow_git.join("hooks/pre-receive");
    let real = lab.root.path().join("real-pre-receive");
    fs::rename(&hook, &real).unwrap();
    fs::write(
        &hook,
        format!(
            "#!/bin/sh\n{} \"$@\" || exit $?\n(while [ -f {} ]; do sleep .025; done) </dev/null >/dev/null 2>&1 &\n",
            quote(&real),
            quote(&gate)
        ),
    )
    .unwrap();
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
    let mut command = lab.git_command(&work);
    command.args(["push", "origin", "HEAD:main"]);
    let out = timeout(WAIT * 3, command.output()).await.unwrap().unwrap();
    let message = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(!out.status.success(), "{message}");
    assert!(message.contains("推送结果待确认"), "{message}");
    assert!(message.contains("退出后会自动继续"), "{message}");
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
    assert!(src.join(".git/index.lock").exists());
    let info = details(&lab).await;
    assert_eq!(info["state"], "blocked", "{info}");

    fs::remove_file(gate).unwrap();
    wait_for("后代退出后自动写回", || {
        fs::read(src.join("hello.txt")).unwrap() == b"written later"
    })
    .await;
    let deadline = Instant::now() + WAIT;
    while details(&lab).await["state"] != "active" {
        assert!(Instant::now() < deadline, "没有自动恢复");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let scratch = lab.root.path().to_path_buf();
    for _ in 0..2 {
        let info = details(&lab).await;
        assert_eq!(info["state"], "active", "{info}");
        assert_eq!(info["transactions"][0]["state"], "synced", "{info}");
        assert!(!src.join(".git/index.lock").exists());
        assert!(no_temps(&src));
        lab.a.restart_with(|cmd, _| Lab::configure_a(cmd, &scratch));
    }
    lab.clean_groups().await;
}

fn phase_time(lab: &Lab) -> String {
    fs::read_to_string(lab.a.data_dir().join("logs/tap-code.log"))
        .unwrap()
        .lines()
        .rev()
        .find(|line| line.contains("共享文件夹写回完成："))
        .unwrap()
        .split_once("共享文件夹写回完成：")
        .unwrap()
        .1
        .splitn(3, '，')
        .nth(2)
        .unwrap()
        .to_owned()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "在編譯機單獨量測 50 MiB 新增與 8832 檔刪除"]
async fn benchmark_writeback() {
    use std::io::{Read, Write};
    const LARGE: usize = 5 * 1024 * 1024;
    const SMALL: usize = 10 * 1024 * 1024 / 2200;
    let mut random = fs::File::open("/dev/urandom").unwrap();
    let mut bytes = vec![0; LARGE];
    let names = |i: usize| format!("payload/{:02}/item-{i:04}", i / 100);
    for run in 0..3 {
        let lab = Lab::new(true).await;
        let work = clone(&lab, "bench-2208").await;
        for i in 0..2208 {
            let file = work.join(names(i));
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            if i < 8 {
                random.read_exact(&mut bytes).unwrap();
                fs::write(file, &bytes).unwrap();
            } else {
                let mut file = fs::File::create(file).unwrap();
                let line = format!("合成测试资料，轮次 {run}，序号 {i}。\n");
                file.write_all(&line.as_bytes().repeat(SMALL.div_ceil(line.len()))[..SMALL])
                    .unwrap();
            }
        }
        let baseline = lab.root.path().join("direct.git");
        let baseline = baseline.to_str().unwrap();
        lab.git(&work, &["init", "--bare", "-q", baseline]).await;
        lab.git(&work, &["push", "-q", baseline, "HEAD:main"]).await;
        stage(&lab, &work).await;
        let direct_at = Instant::now();
        lab.git(&work, &["push", "-q", baseline, "HEAD:main"]).await;
        let direct_s = direct_at.elapsed().as_secs_f64();
        let start = Instant::now();
        assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
        let push_s = start.elapsed().as_secs_f64();
        println!(
            "bench add 2208 files {} bytes: direct {direct_s:.3} s; push {push_s:.3} s; {}",
            8 * LARGE + 2200 * SMALL,
            phase_time(&lab)
        );
        lab.clean_groups().await;
    }
    let lab = Lab::new(true).await;
    let src = source(&lab).join("deletion");
    for i in 0..8832 {
        let file = src.join(format!("{:02}/item-{i:04}", i / 256));
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, format!("Synthetic deletion test {i:04}\n")).unwrap();
    }
    let work = clone(&lab, "bench-8832").await;
    fs::remove_dir_all(work.join("deletion")).unwrap();
    stage(&lab, &work).await;
    let start = Instant::now();
    assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
    println!(
        "bench deletion 8832 files: push {:.3} s; {}",
        start.elapsed().as_secs_f64(),
        phase_time(&lab)
    );
    assert!(!src.exists());
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pausing_before_pre_receive_cancels_the_group_before_waiting_for_the_folder() {
    let lab = Lab::new(true).await;
    let work = clone(&lab, "pause-before-hook").await;
    fs::write(work.join("hello.txt"), "not accepted").unwrap();
    stage(&lab, &work).await;
    let old = details(&lab).await["head"].clone();
    let gate = hold(&lab, "before");
    let job = background_push(&lab, &work);
    wait_for("接收程序持有目录锁", || {
        gate.with_extension("seen").exists()
    })
    .await;
    let (status, paused) = lab
        .a_call(
            Method::PATCH,
            &format!("/pool/shares/{}", lab.share),
            Some(json!({"state":"paused"})),
        )
        .await;
    assert_eq!(status, 200, "{paused}");
    assert_eq!(paused["state"], "paused");
    assert!(!job.await.unwrap().status.success());
    lab.clean_groups().await;
    assert_eq!(details(&lab).await["head"], old);
    assert_eq!(fs::read(source(&lab).join("hello.txt")).unwrap(), b"v1\n");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn receive_admits_the_next_push_before_the_previous_close_handshake() {
    let lab = Lab::new(true).await;
    async fn open(lab: &Lab) -> crate::common::WsSocket {
        let mut request = format!("ws://{}/api/v1/pool/git", lab.a.address)
            .into_client_request()
            .unwrap();
        request.headers_mut().insert(
            "authorization",
            format!("Bearer {}", lab.secret).parse().unwrap(),
        );
        request
            .headers_mut()
            .insert("user-agent", "Tap-Code/test".parse().unwrap());
        let (mut socket, _) = timeout(WAIT, tokio_tungstenite::connect_async(request))
            .await
            .unwrap()
            .unwrap();
        let mut open = lab.open(false);
        open.service = "git-receive-pack".into();
        open.git_protocol = None;
        socket
            .send(Message::Binary(Frame::Open(open).encode().into()))
            .await
            .unwrap();
        socket
    }
    async fn next(ws: &mut crate::common::WsSocket) -> Frame {
        loop {
            match timeout(WAIT, ws.next()).await.unwrap().unwrap().unwrap() {
                Message::Binary(bytes) => return Frame::decode(&bytes).unwrap(),
                Message::Ping(_) | Message::Pong(_) => (),
                other => panic!("expected Git frame, got {other:?}"),
            }
        }
    }
    let mut one = open(&lab).await;
    assert!(matches!(next(&mut one).await, Frame::Ready(_)));
    one.send(Message::Binary(Frame::Eof.encode().into()))
        .await
        .unwrap();
    while !matches!(next(&mut one).await, Frame::Exit(_)) {}
    // 模擬 helper 已讀到 EXIT，但 WebSocket 的 Close 還沒有被讀到或回覆。
    let mut two = open(&lab).await;
    let frame = next(&mut two).await;
    assert!(matches!(frame, Frame::Ready(_)), "{frame:?}");
    two.send(Message::Binary(Frame::Eof.encode().into()))
        .await
        .unwrap();
    while !matches!(next(&mut two).await, Frame::Exit(_)) {}
    drop(one);
    drop(two);
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_checks_disk_gitignore_allows_editing_gitignore_and_applies_on_next_snapshot() {
    let lab = Lab::new(true).await;
    let init_detail = details(&lab).await;
    assert_eq!(
        init_detail["useGitignore"], true,
        "新建共享默认开启按 .gitignore 排除"
    );

    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    fs::write(src.join(".git/info/exclude"), "info_secret.txt\n").unwrap();
    fs::write(src.join(".gitignore"), "*.tmp\nignored_dir/\n").unwrap();
    fs::create_dir_all(src.join("sub")).unwrap();
    fs::write(src.join("sub/.gitignore"), "*.bak\n").unwrap();
    fs::write(src.join("sub/ok.txt"), "ok\n").unwrap();
    fs::write(src.join("drop_later.txt"), "will be ignored later\n").unwrap();
    fs::write(src.join("local.tmp"), "local ignored\n").unwrap();
    fs::create_dir_all(src.join("ignored_dir")).unwrap();
    fs::write(src.join("ignored_dir/inside.txt"), "local ignored dir\n").unwrap();
    fs::write(src.join("sub/local.bak"), "nested ignored\n").unwrap();
    fs::write(src.join("info_secret.txt"), "info exclude ignored\n").unwrap();

    // 1. clone 觸發快照：驗證 .gitignore、nested/.gitignore、.git/info/exclude 皆已套用且 .gitignore 檔本身照常共享。
    let work = clone(&lab, "gi-work").await;
    assert!(work.join(".gitignore").is_file());
    assert!(work.join("sub/.gitignore").is_file());
    assert!(work.join("sub/ok.txt").is_file());
    assert!(work.join("drop_later.txt").is_file());
    assert!(!work.join("local.tmp").exists());
    assert!(!work.join("ignored_dir/inside.txt").exists());
    assert!(!work.join("sub/local.bak").exists());
    assert!(!work.join("info_secret.txt").exists());

    let head_before = details(&lab).await["head"].as_str().unwrap().to_string();

    // 2. B 強行推來符合 A 磁碟 .gitignore / 子目錄 .gitignore / .git/info/exclude 的路徑，全部拒絕。
    for bad in [
        "pushed.tmp",
        "ignored_dir/from_b.txt",
        "sub/pushed.bak",
        "info_secret.txt",
    ] {
        let probe = clone(&lab, &format!("gi-bad-{}", uuid::Uuid::new_v4())).await;
        let target = probe.join(bad);
        fs::create_dir_all(target.parent().unwrap()).unwrap();
        fs::write(&target, "should be rejected").unwrap();
        lab.git(&probe, &["add", "-f", bad]).await;
        lab.git(&probe, &["commit", "-qm", "push ignored"]).await;
        let out = push(&lab, &probe, &["HEAD:main"]).await;
        assert!(!out.status.success(), "应拒绝被忽略路径 {bad}");
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains(&format!("路径在排除规则内：{bad}")),
            "实际 stderr：{stderr}"
        );
        assert_eq!(details(&lab).await["head"].as_str().unwrap(), head_before);
    }

    // 3. B 在同一次推送中既修改 .gitignore（移除 *.tmp）又同時推入 bypass.tmp：
    //    因 pre-receive 照 A 端目前磁碟上的規則判斷，仍須拒絕。
    {
        let bypass = clone(&lab, "gi-bypass").await;
        fs::write(bypass.join(".gitignore"), "ignored_dir/\n").unwrap();
        fs::write(bypass.join("bypass.tmp"), "attempt bypass").unwrap();
        lab.git(&bypass, &["add", "-f", ".gitignore", "bypass.tmp"])
            .await;
        lab.git(
            &bypass,
            &["commit", "-qm", "edit gitignore and push ignored"],
        )
        .await;
        let out = push(&lab, &bypass, &["HEAD:main"]).await;
        assert!(
            !out.status.success(),
            "同次推送修改 .gitignore 不得绕过当前磁盘规则"
        );
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            stderr.contains("路径在排除规则内：bypass.tmp"),
            "实际 stderr：{stderr}"
        );
        assert_eq!(details(&lab).await["head"].as_str().unwrap(), head_before);
        assert!(!src.join("bypass.tmp").exists());
    }

    // 4. B 單獨修改 .gitignore（新增 drop_later.txt、取消 *.tmp）：是一般修改，可寫回 A 磁碟；
    //    寫回後下一次快照才照新規則把 drop_later.txt 移除（歷史仍保留），且之後推送 .tmp 會被允許。
    let old_head = lab.git(&work, &["rev-parse", "HEAD"]).await;
    fs::write(work.join(".gitignore"), "ignored_dir/\ndrop_later.txt\n").unwrap();
    stage(&lab, &work).await;
    assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
    assert_eq!(
        fs::read_to_string(src.join(".gitignore")).unwrap(),
        "ignored_dir/\ndrop_later.txt\n"
    );

    // 下一次拉取觸發 A 端快照：drop_later.txt 依新 .gitignore 被排除，工作樹移除，但舊提交歷史仍在。
    lab.git(&work, &["pull", "--ff-only", "origin", "main"])
        .await;
    assert!(
        !work.join("drop_later.txt").exists(),
        "新被排除的文件应在下次拉取时从副本移除"
    );
    assert!(src.join("drop_later.txt").is_file(), "A 端本机文件保持不变");
    let old_blob = lab
        .git(
            &work,
            &["show", &format!("{}:drop_later.txt", old_head.trim())],
        )
        .await;
    assert_eq!(
        old_blob, "will be ignored later\n",
        "历史中已共享的版本不会删除"
    );

    // *.tmp 已從 A 磁碟 .gitignore 移除，現在 B 可以推送 allowed.tmp 並寫回 A。
    fs::write(work.join("allowed.tmp"), "now allowed\n").unwrap();
    stage(&lab, &work).await;
    assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
    assert_eq!(
        fs::read_to_string(src.join("allowed.tmp")).unwrap(),
        "now allowed\n"
    );

    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn branch_push_writes_back_and_direct_check_tracks_branch_and_pause() {
    let lab = Lab::new(true).await;
    let feat_dir = lab.root.path().join("feat-repo");
    fs::create_dir_all(&feat_dir).unwrap();
    fs::write(feat_dir.join("code.txt"), "v1\n").unwrap();
    lab.git(&feat_dir, &["init", "-q", "-b", "feature-a"]).await;
    lab.git(&feat_dir, &["add", "code.txt"]).await;
    lab.git(&feat_dir, &["commit", "-qm", "init feature-a"])
        .await;

    let (code, created) = lab
        .a_call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": feat_dir, "peers": [&lab.backend]})),
        )
        .await;
    assert_eq!(code, 200, "{created}");
    assert_eq!(created["branch"], "feature-a");
    assert_eq!(created["versioned"], true);
    assert_eq!(created["syncState"], "active");
    let share_id = created["id"].as_str().unwrap().to_string();
    let tip_a = created["head"].as_str().unwrap().to_string();
    let feat_paths = SharePaths::for_share(lab.a.data_dir(), &share_id);

    // 1. 直連 HTTP /check：初始在 feature-a 且無改動。
    let (st, chk1) = lab
        .request(
            &lab.a,
            Method::GET,
            &format!("/pool/shares/{share_id}/check?branches=true"),
            &lab.secret,
            None,
        )
        .await;
    assert_eq!(st, 200, "{chk1}");
    assert_eq!(chk1["branch"], "feature-a");
    assert_eq!(chk1["versioned"], true);
    assert_eq!(chk1["syncState"], "active");
    assert_eq!(chk1["changed"], false);
    assert_eq!(chk1["head"], tip_a);
    assert_eq!(chk1["branches"], true);

    // 來源有 index.lock 時 /check 回 200 且 changed 為 null；移除鎖後恢復正常。
    let lock_path = feat_dir.join(".git/index.lock");
    fs::write(&lock_path, "external-git-lock").unwrap();
    let (st_locked, chk_locked) = lab
        .request(
            &lab.a,
            Method::GET,
            &format!("/pool/shares/{share_id}/check?branches=true"),
            &lab.secret,
            None,
        )
        .await;
    assert_eq!(st_locked, 200, "{chk_locked}");
    assert_eq!(chk_locked["changed"], Value::Null, "{chk_locked}");
    fs::remove_file(&lock_path).unwrap();
    let (st_unlocked, chk_unlocked) = lab
        .request(
            &lab.a,
            Method::GET,
            &format!("/pool/shares/{share_id}/check?branches=true"),
            &lab.secret,
            None,
        )
        .await;
    assert_eq!(st_unlocked, 200, "{chk_unlocked}");
    assert_eq!(chk_unlocked["changed"], false, "{chk_unlocked}");

    // 2. B 取得 feature-a：推別的分支被拒，來源與影子完全不變；推 feature-a 則寫回，來源的 `.git` 不變。
    let feat_url = format!("tap-pool://{}/{share_id}", lab.server);
    let replica = lab.root.path().join("feat-replica");
    lab.git(
        lab.root.path(),
        &[
            "clone",
            "-q",
            "-b",
            "feature-a",
            &feat_url,
            replica.to_str().unwrap(),
        ],
    )
    .await;
    assert_eq!(
        fs::read_to_string(replica.join("code.txt")).unwrap(),
        "v1\n"
    );

    fn snapshot_dir(root: &Path) -> Vec<(String, Vec<u8>)> {
        fn walk(base: &Path, dir: &Path, out: &mut Vec<(String, Vec<u8>)>) {
            let mut list: Vec<_> = fs::read_dir(dir)
                .unwrap()
                .map(|e| e.unwrap().path())
                .collect();
            list.sort();
            for p in list {
                let rel = p.strip_prefix(base).unwrap().to_string_lossy().into_owned();
                if p.is_dir() {
                    out.push((format!("{rel}/"), vec![]));
                    walk(base, &p, out);
                } else {
                    out.push((rel, fs::read(&p).unwrap()));
                }
            }
        }
        let mut out = Vec::new();
        walk(root, root, &mut out);
        out
    }
    let src_git_before = snapshot_dir(&feat_dir.join(".git"));
    let shadow_refs_before = snapshot_dir(&feat_paths.shadow_git.join("refs"));

    fs::write(replica.join("code.txt"), "from-b\n").unwrap();
    stage(&lab, &replica).await;
    let out_push = push(&lab, &replica, &["HEAD:main"]).await;
    assert!(!out_push.status.success(), "推到別的分支必須被拒");
    let stderr = String::from_utf8_lossy(&out_push.stderr);
    assert!(
        stderr.contains("只能写入当前分支 feature-a，请先切换到 feature-a 再推送"),
        "main 沒有共享過，應請推送方切換到目前的分支，實際：{stderr}"
    );
    assert_eq!(
        fs::read_to_string(feat_dir.join("code.txt")).unwrap(),
        "v1\n"
    );
    assert_eq!(snapshot_dir(&feat_dir.join(".git")), src_git_before);
    assert_eq!(
        snapshot_dir(&feat_paths.shadow_git.join("refs")),
        shadow_refs_before
    );
    assert_ok(&push(&lab, &replica, &["HEAD:feature-a"]).await);
    let tip_a = lab
        .git(&replica, &["rev-parse", "HEAD"])
        .await
        .trim()
        .to_string();
    assert_eq!(
        fs::read_to_string(feat_dir.join("code.txt")).unwrap(),
        "from-b\n"
    );
    assert_eq!(snapshot_dir(&feat_dir.join(".git")), src_git_before);
    // 3. A 切到 feature-b（檔案未變）→ 直連 /check 回 branch=feature-b, changed=true；
    //    再進入 detached → 直連 /check 回 syncState=paused_detached, head=tip_a, changed=false。
    lab.git(&feat_dir, &["switch", "-q", "-c", "feature-b"])
        .await;
    let (st, chk_b) = lab
        .request(
            &lab.a,
            Method::GET,
            &format!("/pool/shares/{share_id}/check?branches=true"),
            &lab.secret,
            None,
        )
        .await;
    assert_eq!(st, 200, "{chk_b}");
    assert_eq!(chk_b["branch"], "feature-b");
    assert_eq!(chk_b["versioned"], true);
    assert_eq!(chk_b["syncState"], "active");
    assert_eq!(chk_b["changed"], true);

    lab.git(&feat_dir, &["switch", "-q", "--detach"]).await;
    let (st, chk_det) = lab
        .request(
            &lab.a,
            Method::GET,
            &format!("/pool/shares/{share_id}/check?branches=true"),
            &lab.secret,
            None,
        )
        .await;
    assert_eq!(st, 200, "{chk_det}");
    assert!(chk_det.get("branch").is_none());
    assert_eq!(chk_det["versioned"], true);
    assert_eq!(chk_det["syncState"], "paused_detached");
    assert_eq!(chk_det["head"], tip_a);
    assert_eq!(chk_det["changed"], false);

    // detached 狀態下推送仍被拒，影子與來源都不變；format=1 共享來源資料夾移走後推送，狀態標為 missing。
    let det_git_before = snapshot_dir(&feat_dir.join(".git"));
    let det_refs_before = snapshot_dir(&feat_paths.shadow_git.join("refs"));
    let out_det_push = push(&lab, &replica, &["HEAD:feature-a"]).await;
    assert!(!out_det_push.status.success(), "detached 狀態推送必須被拒");
    assert_eq!(
        fs::read_to_string(feat_dir.join("code.txt")).unwrap(),
        "from-b\n"
    );
    assert_eq!(snapshot_dir(&feat_dir.join(".git")), det_git_before);
    assert_eq!(
        snapshot_dir(&feat_paths.shadow_git.join("refs")),
        det_refs_before
    );

    let main_repo = lab.root.path().join("format1-missing-repo");
    fs::create_dir_all(&main_repo).unwrap();
    fs::write(main_repo.join("m.txt"), "m1\n").unwrap();
    lab.git(&main_repo, &["init", "-q", "-b", "main"]).await;
    lab.git(&main_repo, &["add", "m.txt"]).await;
    lab.git(&main_repo, &["commit", "-qm", "init main"]).await;
    let (mc, m_share) = lab
        .a_call(
            Method::POST,
            "/pool/shares",
            Some(json!({"path": main_repo, "peers": [&lab.backend]})),
        )
        .await;
    assert_eq!(mc, 200, "{m_share}");
    let m_id = m_share["id"].as_str().unwrap().to_string();
    let m_url = format!("tap-pool://{}/{m_id}", lab.server);
    let m_replica = lab.root.path().join("format1-missing-replica");
    lab.git(
        lab.root.path(),
        &["clone", "-q", &m_url, m_replica.to_str().unwrap()],
    )
    .await;
    fs::write(m_replica.join("m.txt"), "m2-from-b\n").unwrap();
    stage(&lab, &m_replica).await;
    fs::rename(&main_repo, lab.root.path().join("format1-moved-away")).unwrap();
    let out_missing_push = push(&lab, &m_replica, &["HEAD:main"]).await;
    assert!(!out_missing_push.status.success(), "來源移走後推送必須失敗");
    let (dc, m_detail) = lab
        .a_call(Method::GET, &format!("/pool/shares/{m_id}"), None)
        .await;
    assert_eq!(dc, 200, "{m_detail}");
    assert_eq!(
        m_detail["state"], "missing",
        "format=1 共享來源移走後推送必須標記為 missing：{m_detail}"
    );

    lab.clean_groups().await;
}

/// 持鎖時間與寫回耗時：三種推送各三次。`f0aee1f2` 沒有鎖，該欄自然從缺，用同一個測試比較寫回耗時。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "在編譯機單獨量測 10、1000、10000 檔的持鎖時間"]
async fn benchmark_source_lock() {
    for count in [10, 1000, 10_000] {
        for run in 0..3 {
            let lab = Lab::new(true).await;
            let src = source(&lab);
            lab.git(&src, &["init", "-q", "-b", "main"]).await;
            for i in 0..count {
                let file = src.join(format!("data/{:03}/item-{i:05}", i / 100));
                fs::create_dir_all(file.parent().unwrap()).unwrap();
                fs::write(file, format!("synthetic {i}\n")).unwrap();
            }
            lab.git(&src, &["add", "-A"]).await;
            lab.git(&src, &["commit", "-qm", "init"]).await;
            let work = clone(&lab, "bench-lock").await;
            for i in 0..count {
                let file = work.join(format!("data/{:03}/item-{i:05}", i / 100));
                fs::write(file, format!("changed {i} in run {run}\n")).unwrap();
            }
            stage(&lab, &work).await;
            let start = Instant::now();
            assert_ok(&push(&lab, &work, &["HEAD:main"]).await);
            println!(
                "bench lock {count} files: push {:.3} s; {}",
                start.elapsed().as_secs_f64(),
                phase_time(&lab)
            );
            lab.clean_groups().await;
        }
    }
}
