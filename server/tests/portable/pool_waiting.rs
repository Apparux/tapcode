//! 兩個平台都能編譯的端對端：真的兩台執行內核、真的 Git 與 hook。對方推送之後、寫回之前來源切到別的分支，寫回停在
//! 等待；切換回去後「重试」做完，另一筆則放棄，之後照常推送。來源由 `post-receive` 切走，不靠計時。
use crate::common::TestBackend;
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

struct Lab {
    a: TestBackend,
    b: TestBackend,
    client: reqwest::Client,
    root: tempfile::TempDir,
    source: PathBuf,
    share: String,
    replica: String,
    copy: PathBuf,
}

async fn call(
    client: &reqwest::Client,
    to: &TestBackend,
    method: Method,
    path: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = client
        .request(method, to.api(path))
        .bearer_auth(&to.token)
        .header("content-type", "application/json");
    if let Some(body) = body {
        request = request.body(body.to_string());
    }
    let reply = request.send().await.unwrap();
    let status = reply.status().as_u16();
    let bytes = reply.bytes().await.unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

fn git(config: &Path, dir: &Path, args: &[&str]) {
    let out = Command::new("git")
        .args(["-c", "user.name=test", "-c", "user.email=test@example.org"])
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", config)
        .output()
        .unwrap();
    let error = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "git {args:?}：{error}");
}

impl Lab {
    async fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let config = root.path().join("gitconfig");
        fs::write(&config, "").unwrap();
        let start = || {
            TestBackend::start_watching_with(&[root.path()], |command, _| {
                command
                    .env("TAP_CODE_POOL", "1")
                    .env("TAP_CODE_HOLD", "0")
                    .env("HOME", root.path())
                    .env("USERPROFILE", root.path())
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", &config);
            })
        };
        let (a, b) = (start(), start());
        let source = root.path().join("source");
        fs::create_dir(&source).unwrap();
        fs::write(source.join("hello.txt"), "v1\n").unwrap();
        git(&config, &source, &["init", "-q", "-b", "main"]);
        git(&config, &source, &["add", "."]);
        git(&config, &source, &["commit", "-qm", "init"]);

        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(90))
            .build()
            .unwrap();
        let link = json!({"url": a.url(), "token": a.token});
        let (status, server) = call(&client, &b, Method::POST, "/servers", Some(link)).await;
        assert_eq!(status, 200, "{server}");
        let mut peer = Value::Null;
        for _ in 0..600 {
            let (_, list) = call(&client, &a, Method::GET, "/pool/peers", None).await;
            peer = list["peers"][0].clone();
            if peer["deviceValid"] == true {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let input = json!({"path": source, "name": "source", "peers": [peer["backendId"]]});
        let (status, share) = call(&client, &a, Method::POST, "/pool/shares", Some(input)).await;
        assert!([200, 201].contains(&status), "{share}");
        let share = share["id"].as_str().unwrap().to_owned();
        let input = json!({"serverId": server["id"], "folderId": share});
        let (status, row) = call(&client, &b, Method::POST, "/pool/replicas", Some(input)).await;
        assert_eq!(status, 201, "{row}");
        let replica = format!("/pool/replicas/{}", row["id"].as_str().unwrap());
        let clone = format!("{replica}/clone");
        let (status, body) = call(&client, &b, Method::POST, &clone, None).await;
        assert_eq!(status, 200, "{body}");
        Self {
            share: format!("/pool/shares/{share}"),
            replica,
            copy: PathBuf::from(row["path"].as_str().unwrap()),
            a,
            b,
            client,
            root,
            source,
        }
    }

    async fn a_call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        call(&self.client, &self.a, method, path, body).await
    }
    async fn details(&self) -> Value {
        self.a_call(Method::GET, &self.share, None).await.1
    }

    fn head_to(&self, branch: &str) {
        let target = format!("refs/heads/{branch}");
        let config = self.root.path().join("gitconfig");
        git(&config, &self.source, &["symbolic-ref", "HEAD", &target]);
    }
    fn written(&self) -> String {
        fs::read_to_string(self.source.join("hello.txt")).unwrap()
    }

    async fn push(&self, text: &str) -> (u16, Value) {
        fs::write(self.copy.join("hello.txt"), text).unwrap();
        let route = format!("{}/push", self.replica);
        let body = Some(json!({"message": text.trim()}));
        call(&self.client, &self.b, Method::POST, &route, body).await
    }

    /// 推送後來源立刻切到別的分支：引用已更新，寫回停在等待。回傳事務的路徑。
    async fn push_and_leave(&self, text: &str) -> String {
        let id = self.share.trim_start_matches("/pool/");
        let hooks = self
            .a
            .data_dir()
            .join("pool")
            .join(id)
            .join("shadow.git/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let hook = hooks.join("post-receive");
        let source = self.source.to_str().unwrap().replace('\\', "/");
        let script = format!(
            "#!/bin/sh\nunset GIT_DIR GIT_QUARANTINE_PATH\ncd '{source}' && git symbolic-ref HEAD refs/heads/other\n"
        );
        fs::write(&hook, script).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let before = self.written();
        let (_, reply) = self.push(text).await;
        fs::remove_file(&hook).unwrap();
        let share = self.details().await;
        assert_eq!(share["state"], "blocked", "{reply} {share}");
        assert_eq!(self.written(), before);
        let tx = share["blockedTx"].as_str().unwrap();
        format!("{}/transactions/{tx}", self.share)
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_waiting_writeback_is_finished_or_abandoned() {
    let lab = Lab::new().await;
    // 等待 → 切換回去 → 重试。
    let tx = lab.push_and_leave("first\n").await;
    let (_, detail) = lab.a_call(Method::GET, &tx, None).await;
    assert_eq!(detail["waiting"], true, "{detail}");
    assert_eq!(detail["source"]["branch"], "other", "{detail}");
    let resolve = format!("{tx}/resolve");
    let retry = || Some(json!({"action": "retry"}));
    let (status, body) = lab.a_call(Method::POST, &resolve, retry()).await;
    assert_eq!((status, &body["code"]), (409, &json!("waiting_branch")));
    assert_eq!(lab.written(), "v1\n");
    lab.head_to("main");
    let (status, body) = lab.a_call(Method::POST, &resolve, retry()).await;
    assert_eq!((status, &body["state"]), (200, &json!("synced")), "{body}");
    assert_eq!(lab.written(), "first\n");
    assert_eq!(lab.details().await["state"], "active");

    // 另一筆等待 → 放棄：來源不動，備份還在。
    let tx = lab.push_and_leave("second\n").await;
    let (_, detail) = lab.a_call(Method::GET, &tx, None).await;
    let abandon = format!("{tx}/abandon");
    let seen = Some(json!({"seen": detail["abandonSeen"].as_str().unwrap()}));
    let (status, body) = lab.a_call(Method::POST, &abandon, seen).await;
    assert_eq!(
        (status, &body["state"]),
        (200, &json!("abandoned")),
        "{body}"
    );
    assert_eq!(lab.written(), "first\n");
    assert_eq!(lab.details().await["state"], "active");
    let (_, detail) = lab.a_call(Method::GET, &tx, None).await;
    assert_eq!(detail["artifacts"], true, "{detail}");

    // 對方的推送紀錄都有結果；回到原來的分支之後更新，再推送就照常寫回。
    let pushes = format!("{}/pushes?recheck=1", lab.replica);
    let (_, rows) = call(&lab.client, &lab.b, Method::GET, &pushes, None).await;
    assert_eq!(rows["pushes"][0]["resolution"], "abandoned", "{rows}");
    assert_eq!(rows["pushes"][1]["state"], "synced", "{rows}");
    lab.head_to("main");
    let update = format!("{}/update", lab.replica);
    let (status, body) = call(&lab.client, &lab.b, Method::POST, &update, None).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(
        fs::read_to_string(lab.copy.join("hello.txt")).unwrap(),
        "first\n"
    );
    let (status, body) = lab.push("third\n").await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["push"]["state"], "synced", "{body}");
    assert_eq!(lab.written(), "third\n");
    assert!(!lab.source.join(".git/index.lock").exists());
}
