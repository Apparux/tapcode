//! 真 Core、真配對與 Git：以臨時工作樹製造衝突，驗證管理接口和備份邊界。
use crate::{
    pool_read::Lab,
    pool_receive::{background_push, clone, details, hold, paths, source, stage, wait_for},
};
use reqwest::Method;
use serde_json::{json, Value};
use std::{fs, os::unix::fs::symlink, path::PathBuf};

struct Conflict {
    lab: Lab,
    work: PathBuf,
    tx: String,
    head: String,
    url: String,
}

impl Conflict {
    async fn new() -> Self {
        let lab = Lab::new(true).await;
        let work = clone(&lab, "resolve-b").await;
        fs::write(work.join("hello.txt"), "version B").unwrap();
        fs::write(work.join("added.txt"), "added by B").unwrap();
        stage(&lab, &work).await;
        let head = lab
            .git(&work, &["rev-parse", "HEAD"])
            .await
            .trim()
            .to_string();
        let gate = hold(&lab, "after");
        let job = background_push(&lab, &work);
        wait_for("接收引用已发布", || {
            gate.with_extension("seen").exists()
        })
        .await;
        fs::write(source(&lab).join("hello.txt"), "local A").unwrap();
        fs::remove_file(gate).unwrap();
        assert!(!job.await.unwrap().status.success());
        lab.clean_groups().await;
        let share = details(&lab).await;
        let tx = share["blockedTx"].as_str().unwrap().to_owned();
        let url = format!("/pool/shares/{}/transactions/{tx}", lab.share);
        Self {
            lab,
            work,
            tx,
            head,
            url,
        }
    }
    async fn record(&self) -> Value {
        let (status, body) = self.lab.a_call(Method::GET, &self.url, None).await;
        assert_eq!(status, 200, "{body}");
        body
    }
    async fn action(&self, action: &str) -> (u16, Value) {
        let record = self.record().await;
        self.lab
            .a_call(
                Method::POST,
                &format!("{}/resolve", self.url),
                Some(json!({"action":action,"seen":record["seen"]})),
            )
            .await
    }
    async fn status(&self, query: &str) -> Value {
        let (status, reply) = self
            .lab
            .request(
                &self.lab.a,
                Method::GET,
                &format!("/pool/shares/{}/status?{query}", self.lab.share),
                &self.lab.secret,
                None,
            )
            .await;
        assert_eq!(status, 200, "{reply}");
        reply
    }
    async fn verify_head(&self, want: &str, descendant: bool) {
        let view = details(&self.lab).await;
        assert_eq!(view["state"], "active", "{view}");
        assert_eq!(view["head"], view["appliedCommit"]);
        let head = view["head"].as_str().unwrap();
        if descendant {
            assert_ne!(head, want);
            self.lab
                .git(
                    &paths(&self.lab).shadow_git,
                    &["merge-base", "--is-ancestor", want, head],
                )
                .await;
        } else {
            assert_eq!(head, want);
        }
        self.lab.git(&self.work, &["fetch", "origin"]).await;
        assert_eq!(
            self.lab
                .git(&self.work, &["rev-parse", "origin/main"])
                .await
                .trim(),
            head
        );
        self.lab.clean_groups().await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retry_needs_a_matching_batch_and_rejects_stale_or_relayed_mutations() {
    let c = Conflict::new().await;
    let rec = c.record().await;
    assert!(rec["items"]
        .as_array()
        .unwrap()
        .iter()
        .any(|item| item["path"] == "hello.txt" && item["state"] == "conflict"));
    assert_eq!(
        c.status(&format!("stream={}", c.tx)).await["state"],
        "conflict"
    );
    assert_eq!(c.status(&format!("commit={}", c.head)).await["tx"], c.tx);
    assert_eq!(
        c.status(&format!("stream={}", uuid::Uuid::new_v4())).await["state"],
        "not_received"
    );
    let forward = format!("/servers/{}/api{}", c.lab.server, c.url);
    let (read, row) = c.lab.b_call(Method::GET, &forward, None).await;
    assert_eq!(read, 200, "{row}");
    assert_eq!(row["writable"], false);
    assert_eq!(
        c.lab
            .b_call(
                Method::POST,
                &format!("{forward}/resolve"),
                Some(json!({"action":"retry","seen":rec["seen"]}))
            )
            .await
            .0,
        403
    );
    let share = format!("/pool/shares/{}", c.lab.share);
    for (method, url) in [
        (Method::DELETE, share.clone()),
        (Method::POST, format!("{share}/rebuild")),
    ] {
        let (code, error) = c.lab.a_call(method, &url, None).await;
        assert_eq!(code, 409, "{error}");
        assert_eq!(error["error"], "请先处理写回冲突");
    }
    assert_eq!(
        c.lab
            .a_call(Method::DELETE, &format!("{}/artifacts", c.url), None)
            .await
            .0,
        409
    );
    let (code, _) = c.action("retry").await;
    assert_eq!(code, 409);
    assert!(!source(&c.lab).join("added.txt").exists());
    fs::write(source(&c.lab).join("hello.txt"), "v1\n").unwrap();
    let (code, stale) = c
        .lab
        .a_call(
            Method::POST,
            &format!("{}/resolve", c.url),
            Some(json!({"action":"retry","seen":rec["seen"]})),
        )
        .await;
    assert_eq!(code, 409);
    assert_eq!(stale["code"], "conflict_changed");
    let (code, reply) = c.action("retry").await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["state"], "synced");
    assert_eq!(
        c.status(&format!("stream={}", c.tx)).await["resolution"],
        "retry"
    );
    assert_eq!(
        fs::read(source(&c.lab).join("hello.txt")).unwrap(),
        b"version B"
    );
    assert_eq!(
        fs::read(source(&c.lab).join("added.txt")).unwrap(),
        b"added by B"
    );
    c.verify_head(&c.head, false).await;
    let retained = c.record().await;
    assert_eq!(retained["artifacts"], true);
    let (code, _) = c
        .lab
        .a_call(Method::DELETE, &format!("{}/artifacts", c.url), None)
        .await;
    assert_eq!(code, 204);
    assert_eq!(c.record().await["artifacts"], false);
    assert_eq!(c.record().await["resolution"], "retry");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn apply_b_saves_the_current_file_and_never_follows_a_symlink() {
    let c = Conflict::new().await;
    let source = source(&c.lab);
    let outside = c.lab.root.path().join("outside");
    fs::write(&outside, b"must stay").unwrap();
    fs::remove_file(source.join("hello.txt")).unwrap();
    symlink(&outside, source.join("hello.txt")).unwrap();
    assert_eq!(c.action("apply_b").await.0, 409);
    assert_eq!(fs::read(&outside).unwrap(), b"must stay");
    assert!(!source.join("added.txt").exists());
    fs::remove_file(source.join("hello.txt")).unwrap();
    fs::write(source.join("hello.txt"), b"local before apply").unwrap();
    let (code, reply) = c.action("apply_b").await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["resolution"], "apply_b");
    let replaced = paths(&c.lab).recovery_dir.join(&c.tx).join("replaced");
    let dir = fs::read_dir(replaced)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    assert_eq!(
        fs::read(dir.join("hello.txt")).unwrap(),
        b"local before apply"
    );
    assert_eq!(fs::read(source.join("hello.txt")).unwrap(), b"version B");
    c.verify_head(&c.head, false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn keep_a_leaves_conflicting_files_and_builds_a_descendant() {
    let c = Conflict::new().await;
    let (code, reply) = c.action("keep_a").await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["state"], "resolved");
    assert_eq!(reply["skipped"], json!(["hello.txt"]));
    assert_eq!(
        fs::read(source(&c.lab).join("hello.txt")).unwrap(),
        b"local A"
    );
    assert_eq!(
        fs::read(source(&c.lab).join("added.txt")).unwrap(),
        b"added by B"
    );
    c.verify_head(&c.head, true).await;
    let history = format!("/pool/shares/{}/transactions?limit=1", c.lab.share);
    let (code, rows) = c.lab.a_call(Method::GET, &history, None).await;
    assert_eq!(code, 200);
    assert_eq!(rows["transactions"][0]["resolution"], "keep_a");
    assert_eq!(rows["nextBefore"], Value::Null);
    assert_eq!(
        c.status(&format!("commit={}", c.head)).await["state"],
        "resolved"
    );
    let path = format!("/pool/shares/{}/rebuild", c.lab.share);
    let (code, rebuilt) = c.lab.a_call(Method::POST, &path, None).await;
    assert_eq!(code, 200, "{rebuilt}");
    assert_eq!(rebuilt["epoch"], 2);
    assert_eq!(c.record().await["artifacts"], true);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn moved_share_requires_confirmation_to_link_a_different_directory() {
    let lab = Lab::new(true).await;
    let old = source(&lab);
    let copy = clone(&lab, "original").await;
    let moved = lab.root.path().join("moved");
    fs::rename(&old, &moved).unwrap();
    let fetched = lab
        .git_command(&copy)
        .args(["fetch", "origin"])
        .output()
        .await
        .unwrap();
    assert!(!fetched.status.success());
    assert_eq!(details(&lab).await["state"], "missing");
    let new = lab.root.path().join("different");
    fs::create_dir(&new).unwrap();
    fs::write(new.join("hello.txt"), "new location").unwrap();
    let route = format!("/pool/shares/{}", lab.share);
    let (code, reply) = lab
        .a_call(Method::PATCH, &route, Some(json!({"path":new})))
        .await;
    assert_eq!(code, 409);
    assert_eq!(reply["code"], "confirm_required");
    let (code, reply) = lab
        .a_call(
            Method::PATCH,
            &route,
            Some(json!({"path":new,"confirm":true})),
        )
        .await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["id"], lab.share);
    assert_eq!(reply["state"], "active");
    assert_eq!(fs::read(moved.join("hello.txt")).unwrap(), b"v1\n");
    assert_eq!(fs::read(new.join("hello.txt")).unwrap(), b"new location");
    lab.git(&copy, &["fetch", "origin"]).await;
    lab.clean_groups().await;
}

/// 放棄寫回：只有這台的管理者能做，經其他伺服器轉送、對方的裝置與沒有登入的都拒絕；放棄後 B 查得到，之後照常推送。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn only_the_owner_can_abandon_a_writeback() {
    let lab = Lab::new(true).await;
    let src = source(&lab);
    lab.git(&src, &["init", "-q", "-b", "main"]).await;
    lab.git(&src, &["add", "-A"]).await;
    lab.git(&src, &["commit", "-qm", "init"]).await;
    let work = clone(&lab, "abandon-b").await;
    fs::write(work.join("hello.txt"), "version B").unwrap();
    stage(&lab, &work).await;
    let head = lab.git(&work, &["rev-parse", "HEAD"]).await;
    let gate = hold(&lab, "after");
    let job = background_push(&lab, &work);
    wait_for("接收引用已发布", || {
        gate.with_extension("seen").exists()
    })
    .await;
    let away = ["symbolic-ref", "HEAD", "refs/heads/other"];
    lab.git(&src, &away).await;
    fs::remove_file(gate).unwrap();
    job.await.unwrap();
    lab.clean_groups().await;
    let share = details(&lab).await;
    let tx = share["blockedTx"].as_str().unwrap().to_owned();
    let url = format!("/pool/shares/{}/transactions/{tx}", lab.share);
    let c = Conflict {
        head: head.trim().into(),
        lab,
        work,
        tx,
        url,
    };
    let record = c.record().await;
    assert_eq!(record["source"]["branch"], "other", "{record}");
    let body = json!({"seen": record["abandonSeen"].as_str().unwrap()});
    let route = format!("{}/abandon", c.url);

    let forward = format!("/servers/{}/api{route}", c.lab.server);
    let relayed = c.lab.b_call(Method::POST, &forward, Some(body.clone()));
    assert_eq!(relayed.await.0, 403);
    for secret in [c.lab.secret.as_str(), "not-a-credential"] {
        let (status, reply) = c
            .lab
            .request(&c.lab.a, Method::POST, &route, secret, Some(body.clone()))
            .await;
        assert!([401, 403].contains(&status), "{status} {reply}");
    }
    let (status, reply) = c.lab.a_call(Method::POST, &route, Some(json!({}))).await;
    assert_eq!((status, &reply["code"]), (400, &json!("invalid_request")));
    assert_eq!(details(&c.lab).await["state"], "blocked");

    let (status, reply) = c.lab.a_call(Method::POST, &route, Some(body)).await;
    assert_eq!(status, 200, "{reply}");
    assert_eq!(reply["state"], "abandoned");
    let seen = c.status(&format!("stream={}", c.tx)).await;
    assert_eq!(
        (&seen["state"], &seen["resolution"]),
        (&json!("resolved"), &json!("abandoned"))
    );
    let after = details(&c.lab).await;
    assert_eq!(after["state"], "active", "{after}");
    assert_eq!(after["transactions"][0]["state"], "abandoned", "{after}");
    assert!(after["blockedTx"].is_null());
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
    assert_eq!(c.record().await["artifacts"], true);
    let (status, _) = c
        .lab
        .a_call(Method::DELETE, &format!("{}/artifacts", c.url), None)
        .await;
    assert_eq!(status, 204);

    // 同一個分支重新可用後，下一次同步接在保留的提交後面，B 照常取得與推送。
    c.lab
        .git(&src, &["symbolic-ref", "HEAD", "refs/heads/main"])
        .await;
    c.lab.git(&c.work, &["fetch", "origin"]).await;
    c.lab
        .git(
            &c.work,
            &["merge-base", "--is-ancestor", &c.head, "origin/main"],
        )
        .await;
    c.lab
        .git(&c.work, &["reset", "-q", "--hard", "origin/main"])
        .await;
    assert_eq!(fs::read(c.work.join("hello.txt")).unwrap(), b"v1\n");
    fs::write(c.work.join("hello.txt"), "again").unwrap();
    stage(&c.lab, &c.work).await;
    let pushed = background_push(&c.lab, &c.work).await.unwrap();
    assert!(
        pushed.status.success(),
        "{}",
        String::from_utf8_lossy(&pushed.stderr)
    );
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"again");
    c.lab.clean_groups().await;
}

/// 逐個檔案選擇：先看得到兩邊的差異，一個採用 B、一個保留 A；A 被取代的版本留在恢復區。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn conflicts_can_be_compared_and_settled_file_by_file() {
    let c = Conflict::new().await;
    let source = source(&c.lab);
    // 第二個衝突：B 新增的檔案，A 也建了一份。
    fs::write(source.join("added.txt"), "added by A\nsecond\n").unwrap();
    let rec = c.record().await;
    let item = |path: &str| {
        let items = rec["items"].as_array().unwrap();
        items.iter().find(|i| i["path"] == path).unwrap().clone()
    };
    assert_eq!(item("hello.txt")["selectable"], true, "{rec}");
    assert_eq!(item("added.txt")["selectable"], true, "{rec}");

    let compare = |path: &str| {
        let (lab, url) = (&c.lab, format!("{}/diff?path={path}", c.url));
        async move { lab.a_call(Method::GET, &url, None).await }
    };
    let (code, body) = compare("hello.txt").await;
    assert_eq!((code, &body["kind"]), (200, &json!("text")), "{body}");
    let text = body["diff"].as_str().unwrap();
    assert!(
        text.contains("\n-local A\n") && text.contains("\n+version B\n"),
        "{text}"
    );
    assert!(
        !text.contains(c.lab.root.path().to_str().unwrap()),
        "{text}"
    );
    assert_eq!(compare("not-in-this-push.txt").await.0, 404);
    fs::write(source.join("hello.txt"), b"local\0binary").unwrap();
    assert_eq!(compare("hello.txt").await.1["kind"], "binary");
    fs::write(source.join("hello.txt"), "version B").unwrap();
    assert_eq!(compare("hello.txt").await.1["kind"], "same");
    fs::write(source.join("hello.txt"), vec![b'x'; 1024 * 1024 + 1]).unwrap();
    assert_eq!(compare("hello.txt").await.1["kind"], "too_large");
    fs::remove_file(source.join("hello.txt")).unwrap();
    let (code, body) = compare("hello.txt").await;
    assert_eq!((code, &body["kind"]), (200, &json!("text")), "{body}");
    assert!(
        body["diff"]
            .as_str()
            .unwrap()
            .ends_with("@@ -0,0 +1 @@\n+version B\n\\ No newline at end of file\n"),
        "{body}"
    );
    // 對照不留下暫存的內容。
    let tx = paths(&c.lab).recovery_dir.join(&c.tx);
    assert!(fs::read_dir(tx).unwrap().all(|entry| !entry
        .unwrap()
        .file_name()
        .to_string_lossy()
        .starts_with("compare-")));

    fs::write(source.join("hello.txt"), "local A").unwrap();
    let resolve = |action: &'static str, theirs: Value| {
        let c = &c;
        async move {
            let seen = c.record().await["seen"].clone();
            let body = json!({"action":action,"seen":seen,"theirs":theirs});
            c.lab
                .a_call(Method::POST, &format!("{}/resolve", c.url), Some(body))
                .await
        }
    };
    // 不是衝突的檔案，或配上別的處理方式時，一項都不動。
    assert_eq!(resolve("keep_a", json!(["other.txt"])).await.0, 400);
    assert_eq!(resolve("apply_b", json!(["hello.txt"])).await.0, 400);
    assert_eq!(fs::read(source.join("hello.txt")).unwrap(), b"local A");

    let (code, reply) = resolve("keep_a", json!(["hello.txt"])).await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["state"], "resolved");
    assert_eq!(reply["theirs"], json!(["hello.txt"]));
    assert_eq!(reply["skipped"], json!(["added.txt"]));
    assert_eq!(fs::read(source.join("hello.txt")).unwrap(), b"version B");
    assert_eq!(
        fs::read(source.join("added.txt")).unwrap(),
        b"added by A\nsecond\n"
    );
    let replaced = paths(&c.lab).recovery_dir.join(&c.tx).join("replaced");
    let dir = fs::read_dir(replaced).unwrap().next().unwrap().unwrap();
    assert_eq!(fs::read(dir.path().join("hello.txt")).unwrap(), b"local A");
    assert_eq!(c.record().await["theirs"], json!(["hello.txt"]));
    c.verify_head(&c.head, true).await;
    // 處理完就不再提供對照。
    assert_eq!(compare("hello.txt").await.0, 409);
}
