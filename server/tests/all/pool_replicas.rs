//! 兩台隔離 Core 的副本端到端測試：只使用本測試建立的 Git、裝置憑據和目錄。
use crate::{
    pool_read::Lab,
    pool_receive::{background_push, hold, source, stage, wait_for},
};
use reqwest::Method;
use serde_json::{json, Value};
use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf, time::Duration};

pub(super) struct Copy {
    pub(super) lab: Lab,
    pub(super) id: String,
    pub(super) path: PathBuf,
}
impl Copy {
    pub(super) async fn added() -> Self {
        Self::configured(false).await
    }
    pub(super) async fn configured(fast_poll: bool) -> Self {
        Self::with(Lab::configured(true, None, fast_poll).await).await
    }
    /// 在已建好的兩台之間添加副本（尚未取得）。
    pub(super) async fn with(lab: Lab) -> Self {
        let (status, value) = lab
            .b_call(
                Method::POST,
                "/pool/replicas",
                Some(json!({"serverId":lab.server,"folderId":lab.share})),
            )
            .await;
        assert_eq!(status, 201, "{value}");
        let id = value["id"].as_str().unwrap().to_owned();
        let path = PathBuf::from(value["path"].as_str().unwrap());
        assert_eq!(path, lab.b.data_dir().join("pool/replicas").join(&id));
        assert!(!path.exists());
        Self { lab, id, path }
    }
    pub(super) fn route(&self, suffix: &str) -> String {
        format!("/pool/replicas/{}{suffix}", self.id)
    }
    pub(super) async fn clone(&self) -> Value {
        let (status, row) = self
            .lab
            .b_call(Method::POST, &self.route("/clone"), None)
            .await;
        assert_eq!(status, 200, "{row}");
        assert_eq!(row["state"], "ready");
        row
    }
    pub(super) async fn pushes(&self, suffix: &str) -> Vec<Value> {
        let (status, body) = self
            .lab
            .b_call(Method::GET, &self.route(&format!("/pushes{suffix}")), None)
            .await;
        assert_eq!(status, 200, "{body}");
        body["pushes"].as_array().unwrap().clone()
    }
    pub(super) async fn change(&self, name: &str, value: &str) {
        fs::write(self.path.join(name), value).unwrap();
        stage(&self.lab, &self.path).await;
    }
    pub(super) async fn toggle(&self, connected: bool) {
        let (code, body) = self
            .lab
            .b_call(
                Method::PUT,
                &format!("/servers/{}/connection", self.lab.server),
                Some(json!({"connected":connected})),
            )
            .await;
        assert_eq!(code, 200, "{body}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn deferred_clone_fetch_and_remove_keep_the_worktree() {
    let c = Copy::added().await;
    let again = c
        .lab
        .b_call(
            Method::POST,
            "/pool/replicas",
            Some(json!({"serverId":c.lab.server,"folderId":c.lab.share})),
        )
        .await
        .1;
    assert_eq!(again["id"], c.id);
    let mut dir = c.path.parent().unwrap().to_owned();
    fs::create_dir_all(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(dir.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
    dir.push(&c.id);
    fs::create_dir(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(dir.join("keep-local"), "must stay").unwrap();
    assert_eq!(
        c.lab.b_call(Method::POST, &c.route("/clone"), None).await.0,
        409
    );
    assert_eq!(fs::read(dir.join("keep-local")).unwrap(), b"must stay");
    fs::remove_file(dir.join("keep-local")).unwrap();
    let cloned = c.clone().await;
    assert_eq!(cloned["branch"], "main");
    assert_eq!(
        fs::metadata(&c.path).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        c.lab
            .git(&c.path, &["remote", "get-url", "origin"])
            .await
            .trim(),
        format!("tap-pool://{}/{}", c.lab.server, c.lab.share)
    );
    assert_eq!(
        c.lab
            .git(&c.path, &["rev-parse", "--abbrev-ref", "@{u}"])
            .await
            .trim(),
        "origin/main"
    );
    fs::write(source(&c.lab).join("hello.txt"), "new source").unwrap();
    fs::write(c.path.join("hello.txt"), "dirty B").unwrap();
    let (status, row) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(status, 200, "{row}");
    assert_eq!(row["hasUpdate"], true);
    assert_eq!(row["head"], cloned["head"]);
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"dirty B");
    assert_eq!(
        c.lab
            .git(&c.path, &["show", "origin/main:hello.txt"])
            .await
            .trim(),
        "new source"
    );
    assert_eq!(
        c.lab.b_call(Method::DELETE, &c.route(""), None).await.0,
        204
    );
    assert_eq!(
        c.lab.b_call(Method::GET, "/pool/replicas", None).await.1["replicas"],
        json!([])
    );
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"dirty B");
    c.lab.clean_groups().await;
}

/// 在背景取得：請求馬上回 202，之後查得到進度與結果；取消後不留下目錄，也不記成錯誤，可以再取得。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_background_clone_reports_progress_and_can_be_cancelled() {
    let c = Copy::added().await;
    let route = c.route("/clone");
    let start = || {
        c.lab
            .b_call(Method::POST, &route, Some(json!({"background":true})))
    };
    let ask = || c.lab.b_call(Method::GET, &route, None);
    let (status, body) = ask().await;
    assert_eq!((status, &body["code"]), (404, &json!("not_running")));
    assert_eq!(c.lab.b_call(Method::DELETE, &route, None).await.0, 404);

    let gate = hold(&c.lab, "upload");
    let (status, body) = start().await;
    assert_eq!(status, 202, "{body}");
    assert_eq!(body["pending"], true);
    wait_for("來源開始傳送", || {
        gate.with_extension("seen").exists()
    })
    .await;
    let (status, body) = ask().await;
    assert_eq!(status, 202, "{body}");
    assert_eq!(body["progress"]["phase"], "preparing", "{body}");
    assert_eq!(c.lab.b_call(Method::DELETE, &route, None).await.0, 204);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    let (status, body) = loop {
        let answer = ask().await;
        if answer.0 != 202 {
            break answer;
        }
        assert!(std::time::Instant::now() < deadline, "取消沒有生效");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert_eq!((status, &body["code"]), (409, &json!("cancelled")));
    assert!(!c.path.exists());
    assert!(fs::read_dir(c.path.parent().unwrap()).unwrap().all(|e| !e
        .unwrap()
        .file_name()
        .to_string_lossy()
        .starts_with(".clone-")));
    let row = &c.lab.b_call(Method::GET, "/pool/replicas", None).await.1["replicas"][0];
    assert_eq!(row["state"], "not_cloned", "{row}");
    assert_eq!(row["error"], Value::Null, "{row}");

    fs::remove_file(gate).unwrap();
    let (mut status, mut row) = start().await;
    while status == 202 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        (status, row) = ask().await;
    }
    assert_eq!(status, 200, "{row}");
    assert_eq!(row["state"], "ready");
    assert!(c.path.join("hello.txt").exists());
    c.lab.clean_groups().await;
}

/// 會話頁只查自己的副本：給了 `id` 或 `path` 就只回傳相符的副本（兩者是「或」），來源清單照舊；都沒給時回傳全部。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn listing_can_be_narrowed_to_the_replica_a_session_uses() {
    let c = Copy::added().await;
    c.clone().await;
    let base = c.path.to_str().unwrap().to_owned();
    let ids = |list: &Value| -> Vec<String> {
        list["replicas"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["id"].as_str().unwrap().to_owned())
            .collect()
    };
    let list = |query: String| {
        let lab = &c.lab;
        async move {
            let (status, body) = lab
                .b_call(Method::GET, &format!("/pool/replicas{query}"), None)
                .await;
            assert_eq!(status, 200, "{body}");
            assert_eq!(body["servers"].as_array().unwrap().len(), 1, "{body}");
            body
        }
    };
    let all = list(String::new()).await;
    assert_eq!(ids(&all), [c.id.clone()]);
    let by_id = list(format!("?id={}", c.id)).await;
    assert_eq!(ids(&by_id), [c.id.clone()]);
    assert_eq!(by_id["replicas"][0]["local"], all["replicas"][0]["local"]);
    assert!(ids(&list("?id=r-missing".into()).await).is_empty());
    // 工作目錄是副本本身或其中的子目錄；相鄰的同名前綴目錄、其他目錄、空的路徑都不算。
    for inside in [
        base.clone(),
        format!("{base}/"),
        format!("{base}/src/deep"),
        format!("{}//{}/./src", c.path.parent().unwrap().display(), c.id),
    ] {
        assert_eq!(
            ids(&list(format!("?path={inside}")).await),
            [c.id.clone()],
            "{inside}"
        );
    }
    for outside in [
        format!("{base}-other"),
        "/elsewhere".to_owned(),
        String::new(),
    ] {
        assert!(
            ids(&list(format!("?path={outside}")).await).is_empty(),
            "{outside}"
        );
    }
    // 會話記著的副本已不存在、工作目錄仍在副本裡：照路徑找得到。
    assert_eq!(
        ids(&list(format!("?id=r-missing&path={base}/src")).await),
        [c.id.clone()]
    );
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn epoch_change_archives_local_files_and_clone_uses_the_new_history() {
    let c = Copy::added().await;
    c.clone().await;
    fs::write(c.path.join("untracked"), "kept locally").unwrap();
    let old = c.lab.git(&c.path, &["rev-parse", "HEAD"]).await;
    fs::write(source(&c.lab).join("hello.txt"), "rebuilt content").unwrap();
    let (status, rebuilt) = c
        .lab
        .a_call(
            Method::POST,
            &format!("/pool/shares/{}/rebuild", c.lab.share),
            None,
        )
        .await;
    assert_eq!(status, 200, "{rebuilt}");
    let (status, failed) = c.lab.b_call(Method::POST, &c.route("/fetch"), None).await;
    assert_eq!(status, 409, "{failed}");
    assert_eq!(failed["code"], "rebuilt");
    let (status, prompt) = c.lab.b_call(Method::POST, &c.route("/clone"), None).await;
    assert_eq!(status, 409, "{prompt}");
    assert_eq!(prompt["code"], "archive_confirmation_required");
    assert_eq!(prompt["dirty"], 1);
    let (status, fresh) = c
        .lab
        .b_call(
            Method::POST,
            &c.route("/clone"),
            Some(json!({
                "archiveConfirm": {
                    "epoch": rebuilt["epoch"],
                    "sessions": 0,
                    "dirty": 1,
                    "unpushed": [],
                }
            })),
        )
        .await;
    assert_eq!(status, 200, "{fresh}");
    assert_eq!(fresh["epoch"], rebuilt["epoch"]);
    assert_ne!(fresh["head"], old.trim());
    let saved = fs::read_dir(c.path.parent().unwrap())
        .unwrap()
        .flatten()
        .find(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(&format!("{}.old-", c.id))
        })
        .unwrap()
        .path();
    assert_eq!(fs::read(saved.join("untracked")).unwrap(), b"kept locally");
    assert_eq!(
        fs::read(c.path.join("hello.txt")).unwrap(),
        b"rebuilt content"
    );
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn first_send_prepares_replica_and_offline_failure_leaves_draft_with_caller() {
    let c = Copy::added().await;
    c.toggle(false).await;
    let draft = "keep this first message";
    // 頁面在建立成功前保留草稿；建立請求不需要、更不會消耗首則訊息。
    let delivered = c.lab.root.path().join("first-message");
    let wait_for_input = format!(
        "IFS= read -r line; printf '%s' \"$line\" > {}",
        crate::pool_read::quote(&delivered)
    );
    let request = json!({"replicaId":c.id,"agent":"shell","args":["-c",wait_for_input]});
    let (status, error) = c
        .lab
        .b_call(Method::POST, "/sessions", Some(request.clone()))
        .await;
    assert_eq!(status, 503, "{error}");
    assert_eq!(error["code"], "server_disconnected");
    assert_eq!(
        c.lab.b_call(Method::GET, "/sessions", None).await.1,
        json!([])
    );
    assert!(!delivered.exists());
    assert!(!c.path.exists());
    c.toggle(true).await;
    let (status, session) = c
        .lab
        .b_call(Method::POST, "/sessions", Some(request.clone()))
        .await;
    assert_eq!(status, 201, "{session}");
    assert!(c.path.join("hello.txt").exists());
    let id = session["id"].as_str().unwrap();
    // 建立成功才循原有會話串流送首則訊息，並核對真的送進 shell。
    use futures_util::SinkExt;
    use tokio_tungstenite::tungstenite::Message;
    let (mut ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{id}/stream",
        c.lab.b.address
    ))
    .await
    .unwrap();
    ws.send(Message::Text(
        json!({"type":"auth","token":c.lab.b.token,"after":0})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    crate::common::until_match(&mut ws, "status", |_| true).await;
    ws.send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    crate::common::until_match(&mut ws, "control", |value| value["mine"] == true).await;
    ws.send(Message::Text(
        json!({"type":"submit","id":1,"text":draft})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    crate::common::until_match(&mut ws, "input_ack", |value| value["id"] == 1).await;
    wait_for("first message delivered", || {
        fs::read_to_string(&delivered).is_ok_and(|text| text == draft)
    })
    .await;
    drop(ws);
    c.toggle(false).await;
    let (status, offline) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId":c.id,"agent":"shell","args":["-c","true"]})),
        )
        .await;
    assert_eq!(status, 201, "{offline}");
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_receipts_distinguish_written_rejected_and_conflicted() {
    let c = Copy::added().await;
    c.clone().await;
    c.change("ok", "written").await;
    assert!(crate::pool_receive::push(&c.lab, &c.path, &["HEAD:main"])
        .await
        .status
        .success());
    assert_eq!(c.pushes("").await[0]["state"], "synced");
    assert!(crate::pool_receive::push(&c.lab, &c.path, &["HEAD:main"])
        .await
        .status
        .success());
    assert_eq!(c.pushes("").await.len(), 1);
    c.change(".gitmodules", "rejected").await;
    let out = crate::pool_receive::push(&c.lab, &c.path, &["HEAD:main"]).await;
    assert!(!out.status.success());
    assert_eq!(c.pushes("").await[0]["state"], "not_received");
    // Conflict uses a clean independent replica so no prohibited intermediate commit reaches this push.
    let c = Copy::added().await;
    c.clone().await;
    c.change("hello.txt", "B conflict").await;
    let gate = hold(&c.lab, "after");
    let job = background_push(&c.lab, &c.path);
    wait_for("writeback gate", || gate.with_extension("seen").exists()).await;
    fs::write(source(&c.lab).join("hello.txt"), "A conflict").unwrap();
    fs::remove_file(gate).unwrap();
    assert!(!job.await.unwrap().status.success());
    assert_eq!(c.pushes("").await[0]["state"], "conflict");
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn disconnected_push_records_unknown_and_rechecks_without_repeating_the_push() {
    let c = Copy::configured(true).await;
    c.clone().await;
    c.change("lost-reply", "written once").await;
    let gate = hold(&c.lab, "after");
    let job = background_push(&c.lab, &c.path);
    wait_for("receive completed", || gate.with_extension("seen").exists()).await;
    c.toggle(false).await;
    let out = job.await.unwrap();
    assert!(!out.status.success());
    assert_eq!(c.pushes("").await[0]["state"], "unknown");
    fs::remove_file(gate).unwrap();
    c.lab.clean_groups().await;
    c.toggle(true).await;
    let stop = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        let result = c.pushes("").await;
        if result[0]["state"] == "synced" {
            assert_eq!(result.len(), 1);
            break;
        }
        assert!(tokio::time::Instant::now() < stop, "{result:?}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // 回應遺失後手動重送同一提交，A 不可再次建立寫回事務。
    let before = crate::pool_receive::details(&c.lab).await["transactions"].clone();
    assert_eq!(before.as_array().unwrap().len(), 1);
    assert!(crate::pool_receive::push(&c.lab, &c.path, &["HEAD:main"])
        .await
        .status
        .success());
    assert_eq!(
        crate::pool_receive::details(&c.lab).await["transactions"],
        before
    );
    assert_eq!(c.pushes("").await.len(), 1);
    assert_eq!(
        fs::read(source(&c.lab).join("lost-reply")).unwrap(),
        b"written once"
    );
}

/// 來源離線時按「推送」：提交後記下來，恢復連線就自動送出，只送到按下時的那個提交；可以取消；來源另有新版本時停下並寫明。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_offline_push_waits_for_the_source_and_sends_only_that_commit() {
    let c = Copy::configured(true).await;
    c.clone().await;
    let route = c.route("/push");
    let push = |body: Value| c.lab.b_call(Method::POST, &route, Some(body));
    let row = || async {
        c.lab.b_call(Method::GET, "/pool/replicas", None).await.1["replicas"][0].clone()
    };
    let settled = |want: fn(&Value) -> bool| async move {
        let stop = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let now = row().await;
            if want(&now) {
                return now;
            }
            assert!(tokio::time::Instant::now() < stop, "{now}");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let src = source(&c.lab);

    // 沒帶 queue（舊用戶端）照舊回錯誤，也不提交。
    c.toggle(false).await;
    fs::write(c.path.join("queued.txt"), "first").unwrap();
    let (status, body) = push(json!({})).await;
    assert_eq!(status, 503, "{body}");
    assert_eq!(row().await["queuedPush"], Value::Null);

    // 推送前的清單離線時也列得出來，指紋可以帶回推送。
    let preview = c.route("/push-preview");
    let (status, listed) = c.lab.b_call(Method::POST, &preview, None).await;
    assert_eq!((status, &listed["total"]), (200, &json!(1)), "{listed}");
    let (status, body) =
        push(json!({"queue":true,"message":"离线的改动","expect":listed["fingerprint"]})).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["push"], Value::Null);
    assert_eq!(body["committed"], true);
    assert_eq!(body["replica"]["queuedPush"], body["queued"]);
    assert_eq!(body["replica"]["local"]["ahead"], 1);
    // 之後才做的提交不跟著送出。
    c.change("later.txt", "not asked").await;
    let later = c.lab.git(&c.path, &["rev-parse", "HEAD"]).await;
    c.toggle(true).await;
    let now = settled(|row| row["queuedPush"].is_null()).await;
    assert_eq!(now["latestPush"]["state"], "synced", "{now}");
    assert_eq!(now["latestPush"]["commit"], body["queued"]["commit"]);
    assert_eq!(c.pushes("").await.len(), 1);
    assert_eq!(
        crate::pool_receive::details(&c.lab).await["transactions"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(fs::read(src.join("queued.txt")).unwrap(), b"first");
    assert!(!src.join("later.txt").exists());
    assert_eq!(c.lab.git(&c.path, &["rev-parse", "HEAD"]).await, later);
    assert_eq!(now["local"]["ahead"], 1, "{now}");

    // 取消：恢復連線後不送出，提交留著。
    c.toggle(false).await;
    let (status, body) = push(json!({"queue":true})).await;
    assert_eq!((status, &body["committed"]), (200, &json!(false)), "{body}");
    assert_eq!(c.lab.b_call(Method::DELETE, &route, None).await.0, 204);
    c.toggle(true).await;
    settled(|row| row["state"] == "ready").await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(!src.join("later.txt").exists());

    // 等待期間來源也有新版本：不合併、不覆蓋，寫明原因。
    c.toggle(false).await;
    let (status, body) = push(json!({"queue":true})).await;
    assert_eq!(status, 200, "{body}");
    fs::write(src.join("hello.txt"), "A moved on").unwrap();
    c.toggle(true).await;
    let now = settled(|row| row["queuedPush"]["error"].is_string()).await;
    let reason = now["queuedPush"]["error"].as_str().unwrap();
    assert!(reason.contains("来源有新的版本"), "{reason}");
    assert!(!src.join("later.txt").exists());
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"A moved on");
    assert_eq!(c.lab.b_call(Method::DELETE, &route, None).await.0, 204);
    assert_eq!(row().await["queuedPush"], Value::Null);
    c.lab.clean_groups().await;
}

/// A 處理完寫回衝突之後，B 的推送紀錄跟著更新，不會一直停在「冲突」。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_recorded_conflict_follows_the_resolution_on_the_owner() {
    let c = Copy::added().await;
    c.clone().await;
    c.change("hello.txt", "B version").await;
    let gate = hold(&c.lab, "after");
    let job = background_push(&c.lab, &c.path);
    wait_for("引用已推进", || gate.with_extension("seen").exists()).await;
    fs::write(source(&c.lab).join("hello.txt"), "A version").unwrap();
    fs::remove_file(gate).unwrap();
    assert!(!job.await.unwrap().status.success());
    let row = &c.pushes("?recheck=1").await[0];
    assert_eq!(row["state"], "conflict");
    let tx = row["tx"].as_str().unwrap().to_owned();
    let route = format!("/pool/shares/{}/transactions/{tx}", c.lab.share);
    let (_, detail) = c.lab.a_call(Method::GET, &route, None).await;
    let (status, body) = c
        .lab
        .a_call(
            Method::POST,
            &format!("{route}/resolve"),
            Some(json!({"action":"keep_a","seen":detail["seen"]})),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    let row = &c.pushes("?recheck=1").await[0];
    assert_eq!(row["state"], "resolved", "{row}");
    assert_eq!(row["resolution"], "keep_a", "{row}");
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn background_fetch_and_revocation_never_change_local_files() {
    let c = Copy::configured(true).await;
    c.clone().await;
    fs::write(
        source(&c.lab).join("hello.txt"),
        "publish by background fetch",
    )
    .unwrap();
    fs::write(c.path.join("hello.txt"), "offline editable").unwrap();
    async fn wait(c: &Copy, pred: impl Fn(&Value) -> bool) {
        let limit = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let (_, list) = c.lab.b_call(Method::GET, "/pool/replicas", None).await;
            let row = &list["replicas"][0];
            if pred(row) {
                break;
            }
            assert!(tokio::time::Instant::now() < limit, "{row}");
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    }
    wait(&c, |r| r["hasUpdate"] == true).await;
    assert_eq!(
        fs::read(c.path.join("hello.txt")).unwrap(),
        b"offline editable"
    );
    let (status, _) = c
        .lab
        .a_call(
            Method::DELETE,
            &format!("/pool/shares/{}", c.lab.share),
            None,
        )
        .await;
    assert_eq!(status, 200);
    wait(&c, |r| r["state"] == "revoked").await;
    assert_eq!(
        fs::read(c.path.join("hello.txt")).unwrap(),
        b"offline editable"
    );
    c.lab.clean_groups().await;
}

/// 後端替使用者跑的 git（右側欄「Git」的拉取）與會話裡手動執行的 git 都要找得到 `git-remote-tap-pool`：
/// 後端自己的 PATH 沒有 `<資料目錄>/bin`，以前 Git 面板拉取副本時回 `remote helper 'tap-pool' aborted session`。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn git_panel_and_terminal_pull_a_replica_through_the_helper() {
    let c = Copy::added().await;
    let root = c.lab.root.path();
    let (go, log, rc) = (
        root.join("go"),
        root.join("fetch.log"),
        root.join("fetch.rc"),
    );
    // 終端等到測試放行才手動 `git fetch`，結束碼寫進檔案。
    let script = format!(
        "n=0; while [ ! -f {go} ] && [ \"$n\" -lt 1200 ]; do sleep .05; n=$((n+1)); done; git fetch origin > {log} 2>&1; echo $? > {rc}; exec sleep 120",
        go = crate::pool_read::quote(&go),
        log = crate::pool_read::quote(&log),
        rc = crate::pool_read::quote(&rc),
    );
    let (status, session) = c
        .lab
        .b_call(
            Method::POST,
            "/sessions",
            Some(json!({"replicaId":c.id,"agent":"shell","args":["-c",script]})),
        )
        .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_owned();
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"v1\n");

    // A 有新的改動：B 在 Git 面板按拉取，經 helper 取回並快轉。
    fs::write(source(&c.lab).join("hello.txt"), "pulled by git panel\n").unwrap();
    let (status, pulled) = c
        .lab
        .b_call(
            Method::POST,
            &format!("/sessions/{session}/git/pull"),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, 200, "{pulled}");
    assert_eq!(
        fs::read(c.path.join("hello.txt")).unwrap(),
        b"pulled by git panel\n"
    );

    // 同一個會話的終端裡手動 `git fetch`：會話的 PATH 也帶著 helper。
    fs::write(source(&c.lab).join("hello.txt"), "fetched in terminal\n").unwrap();
    fs::write(&go, b"").unwrap();
    wait_for("terminal fetch", || {
        fs::read_to_string(&rc).is_ok_and(|text| text.ends_with('\n'))
    })
    .await;
    assert_eq!(
        fs::read_to_string(&rc).unwrap().trim(),
        "0",
        "{}",
        fs::read_to_string(&log).unwrap_or_default()
    );
    assert_eq!(
        c.lab
            .git(&c.path, &["show", "origin/main:hello.txt"])
            .await
            .trim(),
        "fetched in terminal"
    );
    let (status, _) = c
        .lab
        .b_call(
            Method::POST,
            &format!("/sessions/{session}/terminate"),
            Some(json!({})),
        )
        .await;
    assert!(status < 300, "{status}");
    c.lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mutual_servers_never_flip_needs_confirmation_and_repairing_requires_confirm_for_both_sources(
) {
    use crate::common::TestBackend;
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap();
    let api = |srv: &TestBackend, method: Method, route: &str, body: Option<Value>| {
        let client = client.clone();
        let url = srv.api(route);
        let tok = srv.token.clone();
        async move {
            let mut req = client.request(method, url).bearer_auth(tok);
            if let Some(b) = body {
                req = req
                    .header("content-type", "application/json")
                    .body(b.to_string());
            }
            let res = req.send().await.unwrap();
            let code = res.status().as_u16();
            let text = res.text().await.unwrap();
            let val = serde_json::from_str::<Value>(&text).unwrap_or(Value::Null);
            (code, val)
        }
    };

    // 1. 互相加入的兩台執行內核（B 加入 A，A 也加入 B），每 1 秒背景輪詢一次。
    let mut c = Copy::configured(true).await;
    let (code_ab, b_on_a) = api(
        &c.lab.a,
        Method::POST,
        "/servers",
        Some(json!({"url": c.lab.b.url(), "token": c.lab.b.token})),
    )
    .await;
    assert!(code_ab < 300, "{code_ab} {b_on_a}");

    let cloned = c.clone().await;
    assert_eq!(cloned["needsConfirmation"], false);

    // 等 A 對 B 的出站反向通道連上（使 B 同時收到反向通道 Catalog 與自身的直連輪詢）。
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        let has_owner: bool =
            rusqlite::Connection::open(c.lab.b.data_dir().join("tap-code.sqlite3"))
                .unwrap()
                .query_row("SELECT EXISTS(SELECT 1 FROM pool_owners)", [], |r| r.get(0))
                .unwrap();
        if has_owner {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "反向通道未建立");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    async fn read_rep(c: &Copy) -> Value {
        let (st, list) = c.lab.b_call(Method::GET, "/pool/replicas", None).await;
        assert_eq!(st, 200, "{list}");
        list["replicas"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == c.id)
            .unwrap()
            .clone()
    }
    let get_rep = || read_rep(&c);
    // 更新一次 -> 等背景輪詢與反向清單推送 -> A 再修改 -> 偵測到 sourceChanged -> 再更新：全程 needsConfirmation 為 false。
    fs::write(source(&c.lab).join("hello.txt"), "mutual-v2\n").unwrap();
    let (st_u1, u1) = c.lab.b_call(Method::POST, &c.route("/update"), None).await;
    assert_eq!(st_u1, 200, "{u1}");
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"mutual-v2\n");

    for _ in 0..10 {
        tokio::time::sleep(Duration::from_millis(220)).await;
        let r = get_rep().await;
        assert_eq!(r["needsConfirmation"], false, "更新後不得誤標需確認：{r}");
    }

    fs::write(source(&c.lab).join("hello.txt"), "mutual-v3\n").unwrap();
    let detect_end = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let r = get_rep().await;
        assert_eq!(r["needsConfirmation"], false, "偵測期間不得誤標：{r}");
        if r["sourceChanged"] == true {
            break;
        }
        assert!(
            tokio::time::Instant::now() < detect_end,
            "未偵測到來源新改動：{r}"
        );
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
    let (st_u2, u2) = c.lab.b_call(Method::POST, &c.route("/update"), None).await;
    assert_eq!(st_u2, 200, "{u2}");
    assert_eq!(fs::read(c.path.join("hello.txt")).unwrap(), b"mutual-v3\n");

    // A 的共享清單變動（新增另一個共享觸發反向 Catalog 推送）後，再等超過兩輪背景檢查仍為 false。
    let extra_dir = c.lab.root.path().join("extra-share");
    fs::create_dir_all(&extra_dir).unwrap();
    fs::write(extra_dir.join("e.txt"), "e1\n").unwrap();
    let (st_ex, ex_share) = c
        .lab
        .a_call(
            Method::POST,
            "/pool/shares",
            Some(json!({
                "path": extra_dir,
                "name": "extra",
                "excludes": [],
                "peers": [c.lab.backend],
            })),
        )
        .await;
    assert_eq!(st_ex, 200, "{ex_share}");
    let ex_share_id = ex_share["id"].as_str().unwrap().to_string();
    for _ in 0..10 {
        tokio::time::sleep(Duration::from_millis(220)).await;
        let r = get_rep().await;
        assert_eq!(
            r["needsConfirmation"], false,
            "清單變動後不得誤標需確認：{r}"
        );
    }

    // 2. 已被舊版誤標的副本：不自動清除標記，使用者按一次確認後，清單再變動與後續檢查皆維持 false。
    // 模擬舊版本留下的資料要在 B 停機時寫入；否則外部 SQL 繞過副本鎖，
    // 正在執行的背景檢查會把讀到的舊資料寫回，測不到真正的升級情況。
    c.lab.b.stop();
    rusqlite::Connection::open(c.lab.b.data_dir().join("tap-code.sqlite3"))
        .unwrap()
        .execute(
            "UPDATE pool_replicas SET source_device = 'legacy-overwritten-reverse-dev', needs_confirmation = 1 WHERE id = ?1",
            [&c.id],
        )
        .unwrap();
    let home = c.lab.root.path().join("home");
    c.lab.b.restart_with(|cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", &home)
            .env("TAP_CODE_POOL_FETCH_INTERVAL_SECS", "2")
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    // B 重啟後改用新的測試埠，恢復 A → B 反向通道，B → A 的裝置不換。
    let (code, _) = api(
        &c.lab.a,
        Method::POST,
        &format!("/servers/{}/reconnect", b_on_a["id"].as_str().unwrap()),
        Some(json!({"url":c.lab.b.url(),"token":c.lab.b.token})),
    )
    .await;
    assert_eq!(code, 200);
    let get_rep = || read_rep(&c);
    assert_eq!(get_rep().await["needsConfirmation"], true);
    let (st_need, err_need) = c.lab.b_call(Method::POST, &c.route("/update"), None).await;
    assert_eq!(st_need, 409, "{err_need}");
    assert_eq!(err_need["code"], "confirm_required");

    let (st_conf, confirmed) = c
        .lab
        .b_call(
            Method::POST,
            &c.route("/fetch"),
            Some(json!({"confirm": true})),
        )
        .await;
    assert_eq!(st_conf, 200, "{confirmed}");
    assert_eq!(confirmed["needsConfirmation"], false);

    // 清單再變動（刪除剛加的共享觸發反向 Catalog 推送）並再等超過兩輪背景檢查：維持 false 不再反覆。
    assert_eq!(
        c.lab
            .a_call(Method::DELETE, &format!("/pool/shares/{ex_share_id}"), None)
            .await
            .0,
        200
    );
    for _ in 0..10 {
        tokio::time::sleep(Duration::from_millis(220)).await;
        let r = get_rep().await;
        assert_eq!(
            r["needsConfirmation"], false,
            "確認一次後清單再變動仍須維持 false：{r}"
        );
    }

    // 3. 直連伺服器項目真的重新配對（更換裝置）：必須要求確認，按確認後恢復。
    let (st_reconn_b, reconn_b) = api(
        &c.lab.b,
        Method::POST,
        &format!("/servers/{}/reconnect", c.lab.server),
        Some(json!({"url": c.lab.a.url(), "token": c.lab.a.token})),
    )
    .await;
    assert_eq!(st_reconn_b, 200, "{reconn_b}");
    let wait_direct_confirm = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        if get_rep().await["needsConfirmation"] == true {
            break;
        }
        assert!(
            tokio::time::Instant::now() < wait_direct_confirm,
            "直連重新配對後必須要求確認"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let (st_u_blocked, err_u_blocked) = c.lab.b_call(Method::POST, &c.route("/update"), None).await;
    assert_eq!(st_u_blocked, 409, "{err_u_blocked}");
    assert_eq!(err_u_blocked["code"], "confirm_required");
    let (st_c_direct, c_direct) = c
        .lab
        .b_call(
            Method::POST,
            &c.route("/fetch"),
            Some(json!({"confirm": true})),
        )
        .await;
    assert_eq!(st_c_direct, 200, "{c_direct}");
    assert_eq!(c_direct["needsConfirmation"], false);
    c.lab.clean_groups().await;

    // 4. 純反向通道來源（B 沒有將 A 加入 servers）換裝置重新配對：同樣必須要求確認，確認後恢復且不反覆。
    let rev_root = tempfile::tempdir().unwrap();
    let rev_home = rev_root.path().join("home");
    fs::create_dir_all(&rev_home).unwrap();
    let start_rev = |home: &std::path::Path| {
        let h = home.to_path_buf();
        TestBackend::start_watching_with(&[rev_root.path()], move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("TAP_CODE_POOL_FETCH_INTERVAL_SECS", "1")
                .env("HOME", &h)
                .env("XDG_CONFIG_HOME", &h)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        })
    };
    let ra = start_rev(&rev_home);
    let rb = start_rev(&rev_home);
    let (_, rb_info) = api(&rb, Method::GET, "/info", None).await;
    let rb_bid = rb_info["backendId"].as_str().unwrap().to_string();

    let (st_add_rb, rb_on_ra) = api(
        &ra,
        Method::POST,
        "/servers",
        Some(json!({"url": rb.url(), "token": rb.token})),
    )
    .await;
    assert_eq!(st_add_rb, 200, "{rb_on_ra}");
    assert_eq!(rb_on_ra["state"], "online", "{rb_on_ra}");
    assert_eq!(rb_on_ra["backendId"], rb_bid, "{rb_on_ra}");
    let rb_srv_id = rb_on_ra["id"].as_str().unwrap().to_string();

    let rev_src = rev_root.path().join("rev-proj");
    fs::create_dir_all(&rev_src).unwrap();
    fs::write(rev_src.join("a.txt"), "r1\n").unwrap();
    let (_, rev_proj) = api(
        &ra,
        Method::POST,
        "/projects",
        Some(json!({"name": "rev-proj", "path": rev_src})),
    )
    .await;
    let (_, rev_share) = api(
        &ra,
        Method::POST,
        "/pool/shares",
        Some(json!({"name": "rev-proj", "path": rev_src, "excludes": [], "peers": [rb_bid]})),
    )
    .await;
    assert!(rev_share["id"].is_string(), "{rev_share}");
    let (st_exec, exec_res) = api(
        &ra,
        Method::POST,
        "/pool/execute",
        Some(json!({
            "idempotencyKey": "rev-repair-init",
            "projectId": rev_proj["id"],
            "serverId": rb_srv_id,
            "agent": "shell",
            "args": ["-c", "true"],
        })),
    )
    .await;
    assert_eq!(st_exec, 201, "{exec_res}");
    let rev_rep_id = exec_res["replicaId"].as_str().unwrap().to_string();
    let rev_sess_id = exec_res["session"]["id"].as_str().unwrap().to_string();
    let _ = api(
        &rb,
        Method::POST,
        &format!("/sessions/{rev_sess_id}/terminate"),
        Some(json!({})),
    )
    .await;

    let get_rev_rep = || async {
        let (st, list) = api(&rb, Method::GET, "/pool/replicas", None).await;
        assert_eq!(st, 200, "{list}");
        list["replicas"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == rev_rep_id)
            .unwrap()
            .clone()
    };
    assert_eq!(get_rev_rep().await["needsConfirmation"], false);

    // A 重新配對 B（換成 B 新核發的裝置憑據並撤銷舊裝置，使反向通道以新裝置連回 B）：
    let (st_reconn_ra, reconn_ra) = api(
        &ra,
        Method::POST,
        &format!("/servers/{rb_srv_id}/reconnect"),
        Some(json!({"url": rb.url(), "token": rb.token})),
    )
    .await;
    assert_eq!(st_reconn_ra, 200, "{reconn_ra}");

    let wait_rev_confirm = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        let r = get_rev_rep().await;
        if r["state"] == "ready" && r["needsConfirmation"] == true {
            break;
        }
        assert!(
            tokio::time::Instant::now() < wait_rev_confirm,
            "反向通道來源換裝置後必須要求確認：{r}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let (st_ru_blocked, err_ru_blocked) = api(
        &rb,
        Method::POST,
        &format!("/pool/replicas/{rev_rep_id}/update"),
        None,
    )
    .await;
    assert_eq!(st_ru_blocked, 409, "{err_ru_blocked}");
    assert_eq!(err_ru_blocked["code"], "confirm_required");

    let (st_rc_ok, rc_ok) = api(
        &rb,
        Method::POST,
        &format!("/pool/replicas/{rev_rep_id}/fetch"),
        Some(json!({"confirm": true})),
    )
    .await;
    assert_eq!(st_rc_ok, 200, "{rc_ok}");
    assert_eq!(rc_ok["needsConfirmation"], false);

    fs::write(rev_src.join("a.txt"), "r2\n").unwrap();
    let (st_ru_ok, ru_ok) = api(
        &rb,
        Method::POST,
        &format!("/pool/replicas/{rev_rep_id}/update"),
        None,
    )
    .await;
    assert_eq!(st_ru_ok, 200, "{ru_ok}");
    for _ in 0..8 {
        tokio::time::sleep(Duration::from_millis(220)).await;
        assert_eq!(get_rev_rep().await["needsConfirmation"], false);
    }
}

/// A 不在要寫入的分支上時，B 的推送紀錄要分得清「未收下」與「已收下、等 A 切換回去」。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn push_receipts_explain_the_branch_of_a() {
    let c = Copy::added().await;
    let src = source(&c.lab);
    c.lab.git(&src, &["init", "-q", "-b", "main"]).await;
    c.lab.git(&src, &["add", "-A"]).await;
    c.lab.git(&src, &["commit", "-qm", "init"]).await;
    c.clone().await;
    c.change("ok", "written").await;
    let push = || crate::pool_receive::push(&c.lab, &c.path, &["HEAD:main"]);
    assert!(push().await.status.success());
    // 分支由結束後的查詢補寫。
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    while c.pushes("").await[0]["branch"] != "main" {
        assert!(tokio::time::Instant::now() < deadline, "没有补写分支");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert_eq!(c.pushes("").await[0]["state"], "synced");

    c.change("ok", "second").await;
    c.lab
        .git(&src, &["symbolic-ref", "HEAD", "refs/heads/other"])
        .await;
    let out = push().await;
    assert!(!out.status.success());
    let refused = c.pushes("").await.remove(0);
    assert_eq!(refused["state"], "not_received", "{refused}");
    let message = refused["message"].as_str().unwrap();
    assert!(
        message.contains("当前在分支 other，不能写入 main") && message.contains("重新推送"),
        "{refused}"
    );
    assert_eq!(fs::read(src.join("ok")).unwrap(), b"written");

    c.lab
        .git(&src, &["symbolic-ref", "HEAD", "refs/heads/main"])
        .await;
    let gate = hold(&c.lab, "after");
    let job = background_push(&c.lab, &c.path);
    wait_for("引用已推进", || gate.with_extension("seen").exists()).await;
    c.lab
        .git(&src, &["symbolic-ref", "HEAD", "refs/heads/other"])
        .await;
    fs::remove_file(gate).unwrap();
    assert!(!job.await.unwrap().status.success());
    let paused = c.pushes("").await.remove(0);
    assert_eq!(paused["state"], "conflict", "{paused}");
    let message = paused["message"].as_str().unwrap();
    assert!(message.starts_with("推送已接收，写回已暂停"), "{paused}");
    assert!(!message.contains("重新推送"), "{paused}");
    assert_eq!(fs::read(src.join("ok")).unwrap(), b"written");
    assert!(!src.join(".git/index.lock").exists());
    c.lab.clean_groups().await;
}

/// 直連：B 推送後，A 在寫回之前切到別的分支；這筆寫回停在等待。
async fn waiting_copy() -> (Copy, PathBuf) {
    let c = Copy::added().await;
    let src = source(&c.lab);
    c.lab.git(&src, &["init", "-q", "-b", "main"]).await;
    c.lab.git(&src, &["add", "-A"]).await;
    c.lab.git(&src, &["commit", "-qm", "init"]).await;
    c.clone().await;
    c.change("hello.txt", "first push").await;
    let gate = hold(&c.lab, "after");
    let job = background_push(&c.lab, &c.path);
    wait_for("引用已推进", || gate.with_extension("seen").exists()).await;
    head_to(&c, "other").await;
    fs::remove_file(gate).unwrap();
    let out = job.await.unwrap();
    assert!(String::from_utf8_lossy(&out.stderr).contains("推送已接收，写回已暂停"));
    (c, src)
}

async fn head_to(c: &Copy, branch: &str) {
    let target = format!("refs/heads/{branch}");
    c.lab
        .git(&source(&c.lab), &["symbolic-ref", "HEAD", &target])
        .await;
}

async fn share_of(c: &Copy) -> Value {
    let share = format!("/pool/shares/{}", c.lab.share);
    c.lab.a_call(Method::GET, &share, None).await.1
}

/// 切換回去後 B 從按鈕更新或推送，A 先把停下的寫回做完，再照常處理這一次。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn syncing_from_the_other_side_finishes_a_waiting_writeback() {
    for push in [false, true] {
        let (c, src) = waiting_copy().await;
        let button = async |c: &Copy| {
            let route = c.route(if push { "/push" } else { "/update" });
            let body = push.then(|| json!({"message":"second push"}));
            c.lab.b_call(Method::POST, &route, body).await
        };
        if push {
            fs::write(c.path.join("second.txt"), "second push").unwrap();
        }
        // 還沒切換回去：B 得到封鎖，A 一項都不寫。
        let (status, body) = button(&c).await;
        assert_eq!((status, &body["code"]), (409, &json!("blocked")), "{body}");
        assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
        assert_eq!(share_of(&c).await["state"], "blocked");

        head_to(&c, "main").await;
        let (status, body) = button(&c).await;
        assert_eq!(status, 200, "{body}");
        assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"first push");
        assert_eq!(src.join("second.txt").exists(), push);
        let after = share_of(&c).await;
        assert_eq!(after["state"], "active", "{after}");
        assert!(!src.join(".git/index.lock").exists());
        let rows = c.pushes("?recheck=1").await;
        assert!(rows.iter().all(|row| row["state"] == "synced"), "{rows:?}");
        c.lab.clean_groups().await;
    }
}

/// 讓來源像在沒有回應的磁碟上：`.git/HEAD` 換成沒有人寫入的 FIFO，讀它的 Git 一直等。丟棄時換回原檔並放行。
pub(super) struct StalledHead {
    head: PathBuf,
    saved: PathBuf,
    fifo: PathBuf,
}
impl StalledHead {
    pub(super) fn new(source: &std::path::Path) -> Self {
        let git = source.join(".git");
        let [head, saved, fifo] = ["HEAD", "HEAD.saved", "HEAD.fifo"].map(|name| git.join(name));
        fs::copy(&head, &saved).unwrap();
        let made = std::process::Command::new("mkfifo").arg(&fifo).status();
        assert!(made.unwrap().success());
        fs::rename(&fifo, &head).unwrap();
        Self { head, saved, fifo }
    }
}
impl Drop for StalledHead {
    fn drop(&mut self) {
        use std::{io::Write, os::unix::fs::OpenOptionsExt};
        // 先換回原檔，之後開啟的都讀得到；已在等的逐一放行，到沒有讀者為止。
        fs::hard_link(&self.head, &self.fifo).unwrap();
        fs::rename(&self.saved, &self.head).unwrap();
        let mut open = fs::OpenOptions::new();
        open.write(true).custom_flags(libc::O_NONBLOCK);
        while let Ok(mut fifo) = open.open(&self.fifo) {
            let _ = fifo.write_all(b"ref: refs/heads/main\n");
            drop(fifo);
            std::thread::sleep(Duration::from_millis(50));
        }
        fs::remove_file(&self.fifo).unwrap();
    }
}

/// 來源所在的磁碟沒有回應時，再多的清單查詢也只是自己在等，A 的其他請求照常回應。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stalled_source_only_holds_up_the_list_itself() {
    let (c, src) = waiting_copy().await;
    head_to(&c, "main").await;
    let c = std::sync::Arc::new(c);
    let list = |c: std::sync::Arc<Copy>| async move {
        let route = format!("/pool/servers/{}/available", c.lab.server);
        c.lab.b_call(Method::GET, &route, None).await
    };
    let stalled = StalledHead::new(&src);
    // 比執行緒數多：若在非同步執行緒上觀測，全部都會被占住。
    let count = std::thread::available_parallelism().unwrap().get() + 2;
    let waiting: Vec<_> = (0..count).map(|_| tokio::spawn(list(c.clone()))).collect();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(waiting.iter().all(|job| !job.is_finished()), "沒有在觀測");
    let other = c.lab.a_call(Method::GET, "/pool/peers", None);
    let (status, body) = tokio::time::timeout(Duration::from_secs(5), other)
        .await
        .expect("其他請求被觀測來源拖住");
    assert_eq!(status, 200, "{body}");
    assert!(waiting.iter().all(|job| !job.is_finished()));

    drop(stalled);
    for job in waiting {
        let (status, body) = job.await.unwrap();
        assert_eq!(status, 200, "{body}");
    }
    let (_, body) = list(c.clone()).await;
    assert_eq!(body["shares"][0]["state"], "active", "{body}");
    c.lab.clean_groups().await;
}

/// 沒有授權的裝置連過來，不能讓停下的寫回繼續。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unauthorized_device_cannot_continue_a_waiting_writeback() {
    let (c, src) = waiting_copy().await;
    head_to(&c, "main").await;
    let peer = share_of(&c).await["peers"][0].as_str().unwrap().to_owned();
    let route = format!("/pool/peers/{peer}");
    let (status, body) = c.lab.a_call(Method::DELETE, &route, None).await;
    assert!([200, 204].contains(&status), "{status} {body}");
    for args in [&["fetch", "origin"][..], &["push", "origin", "HEAD"]] {
        let mut git = c.lab.git_command(&c.path);
        let out = git.args(args).output().await.unwrap();
        assert!(!out.status.success(), "{args:?}");
        assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
        assert_eq!(share_of(&c).await["state"], "blocked");
    }
    c.lab.clean_groups().await;
}
