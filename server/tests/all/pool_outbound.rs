//! 核心池反向出站架構端到端整合測試（`A -> B` 單向連線、零入站埠、多內核隔離、離線獨立運作與撤銷授權）。
//!
//! 嚴格驗證單向網路拓撲：遠端執行內核 `B1`、`B2` 從未添加 `A`、不知道 `A` 的監聽位址，`A` 的 `pool_peers`
//! 始終為 0 筆；僅由擁有端 `A` 添加 `B1`／`B2` 並主動連出 `WS /api/v1/pool/reverse-channel`，完成授權、冪等開副本與會話、
//! `git pull`、`git push` 自動寫回、併發非快進保護、本機改動衝突保護、UI 中轉閒置保持與按需自動喚醒、離線獨立運作與重連恢復。

use crate::{common::TestBackend, pool_replicas::StalledHead};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::Duration,
};
use tap_code_server::storage::Store;
use tokio::time::Instant;

const WAIT: Duration = Duration::from_secs(30);

struct OutboundLab {
    a: TestBackend,
    b1: TestBackend,
    b2: Option<TestBackend>,
    root: tempfile::TempDir,
    client: reqwest::Client,
    project_dir: PathBuf,
    project_id: String,
    a_backend_id: String,
    b1_server_id: String,
    b1_backend_id: String,
    b2_server_id: Option<String>,
    b2_backend_id: Option<String>,
    relay_idle_secs: Option<u64>,
}

impl OutboundLab {
    async fn new(with_b2: bool, relay_idle_secs: Option<u64>) -> Self {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        fs::create_dir_all(&home).unwrap();

        let configure_common = |cmd: &mut Command, home_dir: &Path| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", home_dir)
                .env("XDG_CONFIG_HOME", home_dir)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
        };

        let home_a = home.clone();
        let a = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            configure_common(cmd, &home_a);
            if let Some(secs) = relay_idle_secs {
                cmd.env("TAP_CODE_RELAY_IDLE_SECS", secs.to_string());
            }
        });

        let home_b1 = home.clone();
        let b1 = TestBackend::start_watching_with(&[root.path()], move |cmd, _| {
            configure_common(cmd, &home_b1);
        });

        let b2 = if with_b2 {
            let home_b2 = home.clone();
            Some(TestBackend::start_watching_with(
                &[root.path()],
                move |cmd, _| {
                    configure_common(cmd, &home_b2);
                },
            ))
        } else {
            None
        };

        let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
        let a_backend_id = Store::open(a.data_dir()).unwrap().backend_id().unwrap();
        let b1_backend_id = Store::open(b1.data_dir()).unwrap().backend_id().unwrap();

        // 在 A 上建立含真實 Git 提交歷史與已暫存（staged）改動的本地項目。
        let project_dir = root.path().join("local-project");
        fs::create_dir_all(&project_dir).unwrap();
        fs::write(project_dir.join("hello.txt"), "v1\n").unwrap();
        fs::write(project_dir.join("shared.txt"), "base\n").unwrap();
        Self::host_git(&project_dir, &["init", "-b", "main"]);
        Self::host_git(&project_dir, &["config", "user.email", "owner@tap.local"]);
        Self::host_git(&project_dir, &["config", "user.name", "Local Owner"]);
        Self::host_git(&project_dir, &["add", "hello.txt", "shared.txt"]);
        Self::host_git(&project_dir, &["commit", "-m", "initial commit"]);
        // 在本地 .git/index 放入一筆 staged 但未提交的改動，驗證遠端寫回絕不破壞本地 .git 歷史與暫存區。
        fs::write(project_dir.join("staged-local.txt"), "staged-in-index\n").unwrap();
        Self::host_git(&project_dir, &["add", "staged-local.txt"]);

        let (p_code, p_val) = Self::call_raw(
            &client,
            &a,
            Method::POST,
            "/projects",
            Some(json!({
                "name": "本地核心项目",
                "path": project_dir,
            })),
        )
        .await;
        assert!(
            p_code == 200 || p_code == 201,
            "add project failed: {p_code} {p_val}"
        );
        let project_id = p_val["id"].as_str().unwrap().to_string();

        // 僅在 A 上用訪問憑據單向添加 B1（以及可選的 B2）；B1、B2 完全不知道 A 的位址。
        let (s1_code, s1_val) = Self::call_raw(
            &client,
            &a,
            Method::POST,
            "/servers",
            Some(json!({
                "name": "远程内核 B1",
                "url": b1.url(),
                "token": b1.token,
            })),
        )
        .await;
        assert_eq!(s1_code, 200, "{s1_val}");
        assert_eq!(s1_val["state"], "online", "{s1_val}");
        assert_eq!(s1_val["backendId"], b1_backend_id);
        assert_eq!(s1_val["kernelPool"], true);
        assert_eq!(s1_val["kernelPoolReverse"], true);
        let b1_server_id = s1_val["id"].as_str().unwrap().to_string();

        let (b2_server_id, b2_backend_id) = if let Some(ref b2_host) = b2 {
            let bid = Store::open(b2_host.data_dir())
                .unwrap()
                .backend_id()
                .unwrap();
            let (s2_code, s2_val) = Self::call_raw(
                &client,
                &a,
                Method::POST,
                "/servers",
                Some(json!({
                    "name": "远程内核 B2",
                    "url": b2_host.url(),
                    "token": b2_host.token,
                })),
            )
            .await;
            assert_eq!(s2_code, 200, "{s2_val}");
            assert_eq!(s2_val["backendId"], bid);
            assert_eq!(s2_val["kernelPoolReverse"], true);
            (Some(s2_val["id"].as_str().unwrap().to_string()), Some(bid))
        } else {
            (None, None)
        };

        let lab = Self {
            a,
            b1,
            b2,
            root,
            client,
            project_dir,
            project_id,
            a_backend_id,
            b1_server_id,
            b1_backend_id,
            b2_server_id,
            b2_backend_id,
            relay_idle_secs,
        };
        lab.assert_one_way_isolation().await;
        lab
    }

    fn restart_a(&mut self) {
        let home = self.root.path().join("home");
        let idle = self.relay_idle_secs;
        self.a.restart_with(move |cmd, _| {
            cmd.env("TAP_CODE_POOL", "1")
                .env("TAP_CODE_HOLD", "0")
                .env("HOME", &home)
                .env("XDG_CONFIG_HOME", &home)
                .env("GIT_CONFIG_GLOBAL", "/dev/null");
            if let Some(secs) = idle {
                cmd.env("TAP_CODE_RELAY_IDLE_SECS", secs.to_string());
            }
        });
    }

    fn host_git(cwd: &Path, args: &[&str]) {
        let (git_bin, git_path) = tap_code_server::pool::shadow::git_binary_and_path();
        let status = Command::new(git_bin)
            .args(args)
            .current_dir(cwd)
            .env("PATH", git_path)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .status()
            .unwrap();
        assert!(status.success(), "host git {args:?} failed");
    }

    async fn executor_git(
        executor: &TestBackend,
        cwd: &Path,
        args: &[&str],
    ) -> std::process::Output {
        let (git_bin, base_path) = tap_code_server::pool::shadow::git_binary_and_path();
        let helper_bin = executor.data_dir().canonicalize().unwrap().join("bin");
        let joined_path = std::env::join_paths(
            std::iter::once(helper_bin).chain(std::env::split_paths(&base_path)),
        )
        .unwrap();
        tokio::process::Command::new(git_bin)
            .args(args)
            .current_dir(cwd)
            .env("PATH", joined_path)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("LC_ALL", "C")
            .output()
            .await
            .unwrap()
    }

    async fn call_raw(
        client: &reqwest::Client,
        host: &TestBackend,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> (u16, Value) {
        let mut req = client
            .request(method, host.api(path))
            .bearer_auth(&host.token)
            .header("user-agent", "Tap-Code/test");
        if let Some(payload) = body {
            req = req
                .header("content-type", "application/json")
                .body(payload.to_string());
        }
        let resp = req.send().await.unwrap();
        let code = resp.status().as_u16();
        let bytes = resp.bytes().await.unwrap();
        (code, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    async fn a_call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        Self::call_raw(&self.client, &self.a, method, path, body).await
    }

    async fn b1_call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        Self::call_raw(&self.client, &self.b1, method, path, body).await
    }

    async fn b2_call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        Self::call_raw(
            &self.client,
            self.b2.as_ref().expect("b2 enabled"),
            method,
            path,
            body,
        )
        .await
    }

    /// 核對嚴格單向隔離：B1／B2 的 `servers` 清單為空，且 A 的舊版入站 `pool_peers` 為 0 筆。
    async fn assert_one_way_isolation(&self) {
        let (code1, s1) = self.b1_call(Method::GET, "/servers", None).await;
        assert_eq!(code1, 200);
        assert_eq!(s1, json!([]), "B1 不得配置任何指向 A 的服务器");

        if self.b2.is_some() {
            let (code2, s2) = self.b2_call(Method::GET, "/servers", None).await;
            assert_eq!(code2, 200);
            assert_eq!(s2, json!([]), "B2 不得配置任何指向 A 的服务器");
        }

        let store_a = Store::open(self.a.data_dir()).unwrap();
        let inbound_peers: i64 = store_a
            .0
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM pool_peers", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            inbound_peers, 0,
            "单向出站模式下 B 绝不能入站连向 A 登记 pool_peers"
        );
    }
}

async fn wait_until<F, Fut>(label: &str, mut pred: F)
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    let deadline = Instant::now() + WAIT;
    while !pred().await {
        assert!(Instant::now() < deadline, "等待条件超时：{label}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn adding_server_grants_no_project_access_until_authorized() {
    let lab = OutboundLab::new(false, None).await;

    // A 的 /pool/peers 應列出已添加的 B1 及其反向通道能力，但尚未授權任何共享。
    let (p_code, peers) = lab.a_call(Method::GET, "/pool/peers", None).await;
    assert_eq!(p_code, 200, "{peers}");
    let b1_peer = peers["peers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["backendId"] == lab.b1_backend_id)
        .expect("B1 should appear in pool/peers");
    assert_eq!(b1_peer["serverId"], lab.b1_server_id);
    assert_eq!(b1_peer["reverseCapable"], true);
    assert_eq!(b1_peer["connected"], true);

    // 未授權時，B1 上無任何副本與來源內核連線。
    let (r_code, b1_rep) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(r_code, 200);
    assert_eq!(b1_rep["replicas"], json!([]));
    assert_eq!(b1_rep["servers"], json!([]));

    // 未建立共享直接呼叫 /pool/execute 必須拒絕（403 not_authorized）。
    let (e1_code, e1_body) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "unauth-1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(e1_code, 403, "{e1_body}");
    assert_eq!(e1_body["code"], "not_authorized");

    // 建立共享但未授權給 B1，呼叫 /pool/execute 依然拒絕（403 not_authorized）。
    let (auth_code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [],
            })),
        )
        .await;
    assert_eq!(auth_code, 200, "{share}");
    assert_eq!(share["peers"], json!([]));

    let (e2_code, e2_body) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "unauth-2",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(e2_code, 403, "{e2_body}");
    assert_eq!(e2_body["code"], "not_authorized");

    lab.assert_one_way_isolation().await;
}

/// 兩台互相連線時，來源在 B1 有兩筆登記（反向通道與 B1 自己添加的伺服器）：兩筆帶同一個執行內核識別，從伺服器那一筆
/// 添加已有的共享資料夾時沿用原本的副本。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn adding_a_mutual_source_reuses_the_replica_from_the_reverse_channel() {
    let lab = OutboundLab::new(false, None).await;
    let (code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({"path": lab.project_dir, "grant": [&lab.b1_server_id]})),
        )
        .await;
    assert_eq!(code, 200, "{share}");
    let (code, run) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "mutual-reuse",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(code, 201, "{run}");

    let (code, server) = lab
        .b1_call(
            Method::POST,
            "/servers",
            Some(json!({"url": lab.a.url(), "token": lab.a.token})),
        )
        .await;
    assert!(code < 300, "{code} {server}");
    let added = lab
        .b1_call(
            Method::POST,
            "/pool/replicas",
            Some(json!({"serverId": server["id"], "folderId": share["id"]})),
        )
        .await;
    assert_eq!(added.0, 201, "{}", added.1);
    assert_eq!(added.1["id"], run["replicaId"]);

    let (_, list) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(list["replicas"].as_array().unwrap().len(), 1, "{list}");
    let sources = list["servers"].as_array().unwrap();
    assert_eq!(sources.len(), 2, "{list}");
    assert!(
        sources.iter().all(|s| s["backendId"] == lab.a_backend_id),
        "{list}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outbound_authorize_execute_pull_and_push_auto_writeback_without_inbound_port() {
    let lab = OutboundLab::new(false, None).await;

    let git_head_before = fs::read(lab.project_dir.join(".git/HEAD")).unwrap();
    let git_index_before = fs::read(lab.project_dir.join(".git/index")).unwrap();

    // 1. A 授權本地項目給 B1（以 serverId 授權，自動正規化為 B1.backendId）。
    let (auth_code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [&lab.b1_server_id],
            })),
        )
        .await;
    assert_eq!(auth_code, 200, "{share}");
    let share_id = share["id"].as_str().unwrap().to_string();
    assert_eq!(share["peers"], json!([&lab.b1_backend_id]));

    // 2. A 呼叫 /pool/execute 在 B1 上自動建立副本並啟動會話（同時驗證首則訊息送達與冪等重試）。
    let exec_req = json!({
        "idempotencyKey": "exec-idem-k1",
        "projectId": lab.project_id,
        "serverId": lab.b1_server_id,
        "agent": "shell",
        "args": ["-c", "IFS= read -r line; printf '%s' \"$line\" > .tap-prompt-check; sleep 0.2"],
        "initialPrompt": "hello-remote-pool",
        "title": "远程构建会话",
    });
    // 第一次在背景做：還沒好時查進度，做完的結果跟一次等到底的一樣；重試不帶 background 也接得上。
    let mut in_background = exec_req.clone();
    in_background["background"] = json!(true);
    let (mut ex_code, mut ex_val) = lab
        .a_call(Method::POST, "/pool/execute", Some(in_background))
        .await;
    while ex_code == 202 {
        assert_eq!(ex_val["pending"], true, "{ex_val}");
        tokio::time::sleep(Duration::from_millis(50)).await;
        (ex_code, ex_val) = lab
            .a_call(Method::GET, "/pool/execute/exec-idem-k1", None)
            .await;
    }
    assert_eq!(ex_code, 201, "{ex_val}");
    let replica_id = ex_val["replicaId"].as_str().unwrap().to_string();
    let remote_project_id = ex_val["remoteProjectId"].as_str().unwrap().to_string();
    let session_id = ex_val["session"]["id"].as_str().unwrap().to_string();
    assert_eq!(ex_val["session"]["ownerBackendId"], lab.a_backend_id);
    assert_eq!(ex_val["session"]["ownerProjectId"], lab.project_id);
    assert_eq!(ex_val["session"]["poolShareId"], share_id);
    assert_eq!(ex_val["session"]["poolReplicaId"], replica_id);

    let replica_path = PathBuf::from(ex_val["replica"]["path"].as_str().unwrap());
    assert_eq!(
        fs::read_to_string(replica_path.join("hello.txt")).unwrap(),
        "v1\n"
    );

    // 連續重試相同 idempotencyKey：回 200 OK 且絕不重複開副本或重複開會話。
    for _ in 0..2 {
        let (retry_code, retry_val) = lab
            .a_call(Method::POST, "/pool/execute", Some(exec_req.clone()))
            .await;
        assert_eq!(retry_code, 200, "{retry_val}");
        assert_eq!(retry_val["replicaId"], replica_id);
        assert_eq!(retry_val["session"]["id"], session_id);
    }

    // 不同參數複用相同 idempotencyKey 必須回 409 idempotency_conflict。
    let (conflict_code, conflict_val) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "exec-idem-k1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "echo different"],
            })),
        )
        .await;
    assert_eq!(conflict_code, 409, "{conflict_val}");
    assert_eq!(conflict_val["code"], "idempotency_conflict");

    // 確認 B1 上只有 1 個副本、1 個會話與 1 條待送首則訊息，且經 A 中轉串流可雙向收發輸入輸出。
    let (_, b1_replicas) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
    assert_eq!(b1_replicas["replicas"].as_array().unwrap().len(), 1);
    let (_, b1_sessions) = lab.b1_call(Method::GET, "/sessions", None).await;
    assert_eq!(b1_sessions.as_array().unwrap().len(), 1);
    assert_eq!(b1_sessions[0]["ownerProjectId"], lab.project_id);
    let queued = b1_sessions[0]["queue"]
        .as_array()
        .expect("initialPrompt queued");
    assert_eq!(queued.len(), 1, "重试不得重复排入首条消息");
    assert_eq!(queued[0]["text"], "hello-remote-pool");

    {
        use futures_util::SinkExt;
        use tokio_tungstenite::tungstenite::Message;
        let (mut ws, _) = tokio_tungstenite::connect_async(format!(
            "ws://{}/api/v1/servers/{}/api/sessions/{}/stream",
            lab.a.address, lab.b1_server_id, session_id
        ))
        .await
        .unwrap();
        ws.send(Message::Text(
            json!({"type":"auth","token":lab.a.token,"after":0})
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
            json!({"type":"submit","id":1,"text":"live-relayed-input"})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
        crate::common::until_match(&mut ws, "input_ack", |value| value["id"] == 1).await;
    }

    wait_until("relayed input delivered to remote shell", || async {
        fs::read_to_string(replica_path.join(".tap-prompt-check"))
            .map(|s| s == "live-relayed-input")
            .unwrap_or(false)
    })
    .await;
    let _ = fs::remove_file(replica_path.join(".tap-prompt-check"));

    // 同時驗證 B1 的 POST /sessions 直接帶 idempotencyKey 也具備完整持久化冪等。
    let direct_req = json!({
        "idempotencyKey": "direct-session-k1",
        "projectId": remote_project_id,
        "agent": "shell",
        "args": ["-c", "true"],
    });
    let (d1_code, d1_val) = lab
        .b1_call(Method::POST, "/sessions", Some(direct_req.clone()))
        .await;
    assert_eq!(d1_code, 201, "{d1_val}");
    let (d2_code, d2_val) = lab
        .b1_call(Method::POST, "/sessions", Some(direct_req))
        .await;
    assert_eq!(d2_code, 200, "{d2_val}");
    assert_eq!(d1_val["id"], d2_val["id"]);

    // 3. 在本地 A 修改檔案 -> 在 B1 副本目錄直接執行真實 `git pull --ff-only`，透過反向通道拉取最新內容。
    fs::write(lab.project_dir.join("hello.txt"), "v2-from-local-a\n").unwrap();
    let pull_out = OutboundLab::executor_git(&lab.b1, &replica_path, &["pull", "--ff-only"]).await;
    assert!(
        pull_out.status.success(),
        "git pull failed: {}",
        String::from_utf8_lossy(&pull_out.stderr)
    );
    assert_eq!(
        fs::read_to_string(replica_path.join("hello.txt")).unwrap(),
        "v2-from-local-a\n"
    );

    // 4. 在 B1 副本內本地修改並提交（但不執行 git push）：A 的目錄完全不受影響。
    OutboundLab::host_git(&replica_path, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&replica_path, &["config", "user.name", "Executor B1"]);
    fs::write(replica_path.join("remote-feature.txt"), "built-on-b1\n").unwrap();
    fs::write(replica_path.join("hello.txt"), "v3-from-b1\n").unwrap();
    OutboundLab::host_git(&replica_path, &["add", "remote-feature.txt", "hello.txt"]);
    OutboundLab::host_git(&replica_path, &["commit", "-m", "implement remote feature"]);
    assert!(!lab.project_dir.join("remote-feature.txt").exists());
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("hello.txt")).unwrap(),
        "v2-from-local-a\n"
    );

    // 5. 在 B1 副本內執行真實 `git push` -> 經反向通道寫回 A 的影子倉並自動落盤至 A 的本地目錄，
    //    且 A 本地原有的 .git/HEAD 與 .git/index 暫存區分毫不差！
    let push_out = OutboundLab::executor_git(&lab.b1, &replica_path, &["push"]).await;
    assert!(
        push_out.status.success(),
        "git push failed: {}",
        String::from_utf8_lossy(&push_out.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("hello.txt")).unwrap(),
        "v3-from-b1\n"
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("remote-feature.txt")).unwrap(),
        "built-on-b1\n"
    );
    assert_eq!(
        fs::read(lab.project_dir.join(".git/HEAD")).unwrap(),
        git_head_before,
        "A 的本地 .git/HEAD 不得被影子仓写回污染"
    );
    assert_eq!(
        fs::read(lab.project_dir.join(".git/index")).unwrap(),
        git_index_before,
        "A 的本地 .git/index 暂存区不得被影子仓写回污染"
    );

    // 6. 驗證 A 端遠端副本同步轉發端點（`/pool/remote/{server}/replicas/{replica}/{update|push}`）。
    fs::write(lab.project_dir.join("proxy-sync.txt"), "from-a-via-proxy\n").unwrap();
    let (up_code, up_val) = lab
        .a_call(
            Method::POST,
            &format!(
                "/pool/remote/{}/replicas/{}/update",
                lab.b1_server_id, replica_id
            ),
            None,
        )
        .await;
    assert_eq!(up_code, 200, "{up_val}");
    assert_eq!(
        fs::read_to_string(replica_path.join("proxy-sync.txt")).unwrap(),
        "from-a-via-proxy\n"
    );

    fs::write(replica_path.join("proxy-sync.txt"), "pushed-via-a-proxy\n").unwrap();
    // 推送前經 A 列出要提交的檔，推送時帶回指紋。
    let (pv_code, pv_val) = lab
        .a_call(
            Method::POST,
            &format!(
                "/pool/remote/{}/replicas/{}/push-preview",
                lab.b1_server_id, replica_id
            ),
            Some(json!({"session": session_id})),
        )
        .await;
    assert_eq!(pv_code, 200, "{pv_val}");
    assert_eq!(
        pv_val["files"],
        json!([{"path":"proxy-sync.txt","change":"modified"}])
    );
    // 查看單一檔案的差異同樣經 A 轉給 B1。
    let (df_code, df_val) = lab
        .a_call(
            Method::POST,
            &format!(
                "/pool/remote/{}/replicas/{}/push-preview",
                lab.b1_server_id, replica_id
            ),
            Some(json!({"path": "proxy-sync.txt"})),
        )
        .await;
    assert_eq!(df_code, 200, "{df_val}");
    assert!(
        df_val["diff"]
            .as_str()
            .unwrap()
            .contains("\n+pushed-via-a-proxy\n"),
        "{df_val}"
    );
    let (rp_code, rp_val) = lab
        .a_call(
            Method::POST,
            &format!(
                "/pool/remote/{}/replicas/{}/push",
                lab.b1_server_id, replica_id
            ),
            Some(json!({"message": "push via remote proxy", "expect": pv_val["fingerprint"]})),
        )
        .await;
    assert_eq!(rp_code, 200, "{rp_val}");
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("proxy-sync.txt")).unwrap(),
        "pushed-via-a-proxy\n"
    );

    // 7. 已取得的副本再開會話：B1 開始前先向 A 檢查並快進，結果經 A 轉回呼叫端。
    wait_until("B1 上的会话都已结束", || async {
        let (_, sessions) = lab.b1_call(Method::GET, "/sessions", None).await;
        sessions
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["status"] != "running")
    })
    .await;
    fs::write(lab.project_dir.join("hello.txt"), "v4-from-local-a\n").unwrap();
    let (again_code, again) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "exec-again-k2",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(again_code, 201, "{again}");
    assert_eq!(again["replicaId"], replica_id);
    assert_eq!(again["presync"], json!({"state":"updated","files":1}));
    assert_eq!(
        fs::read_to_string(replica_path.join("hello.txt")).unwrap(),
        "v4-from-local-a\n"
    );

    lab.assert_one_way_isolation().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn multi_kernel_concurrent_isolation_and_non_ff_protection() {
    let lab = OutboundLab::new(true, None).await;
    let b2_server_id = lab.b2_server_id.clone().unwrap();

    // 同一本地項目同時授權給 B1 與 B2。
    let (auth_code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [&lab.b1_server_id, &b2_server_id],
            })),
        )
        .await;
    assert_eq!(auth_code, 200, "{share}");

    // 分別在 B1 與 B2 啟動執行，各自擁有獨立副本工作樹。
    let (c1, ex1) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "multi-b1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(c1, 201, "{ex1}");
    let rep1 = PathBuf::from(ex1["replica"]["path"].as_str().unwrap());

    let (c2, ex2) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "multi-b2",
                "projectId": lab.project_id,
                "serverId": b2_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(c2, 201, "{ex2}");
    let rep2 = PathBuf::from(ex2["replica"]["path"].as_str().unwrap());
    assert_ne!(rep1, rep2);

    OutboundLab::host_git(&rep1, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&rep1, &["config", "user.name", "B1"]);
    OutboundLab::host_git(&rep2, &["config", "user.email", "b2@tap.local"]);
    OutboundLab::host_git(&rep2, &["config", "user.name", "B2"]);

    // B1 先提交並推送 C1 -> 成功寫回 A。
    fs::write(rep1.join("b1.txt"), "commit-from-b1\n").unwrap();
    OutboundLab::host_git(&rep1, &["add", "b1.txt"]);
    OutboundLab::host_git(&rep1, &["commit", "-m", "c1 from b1"]);
    let push1 = OutboundLab::executor_git(&lab.b1, &rep1, &["push"]).await;
    assert!(
        push1.status.success(),
        "{}",
        String::from_utf8_lossy(&push1.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("b1.txt")).unwrap(),
        "commit-from-b1\n"
    );

    // B2 仍停在舊基準 C0，提交 C2 並直接推送 -> 必須因 non-fast-forward 被拒，絕不覆蓋 B1 的成果。
    fs::write(rep2.join("b2.txt"), "commit-from-b2\n").unwrap();
    OutboundLab::host_git(&rep2, &["add", "b2.txt"]);
    OutboundLab::host_git(&rep2, &["commit", "-m", "c2 from b2"]);
    let b2_host = lab.b2.as_ref().unwrap();
    let push2_stale = OutboundLab::executor_git(b2_host, &rep2, &["push"]).await;
    assert!(
        !push2_stale.status.success(),
        "stale push from B2 must be rejected as non-fast-forward"
    );
    assert!(!lab.project_dir.join("b2.txt").exists());
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("b1.txt")).unwrap(),
        "commit-from-b1\n"
    );

    // B2 執行 `git pull --rebase` 對齊 C1 後再次推送 -> 成功合併兩邊成果寫回 A！
    let pull_rebase = OutboundLab::executor_git(b2_host, &rep2, &["pull", "--rebase"]).await;
    assert!(
        pull_rebase.status.success(),
        "pull --rebase failed: {}",
        String::from_utf8_lossy(&pull_rebase.stderr)
    );
    let push2_rebased = OutboundLab::executor_git(b2_host, &rep2, &["push"]).await;
    assert!(
        push2_rebased.status.success(),
        "rebased push failed: {}",
        String::from_utf8_lossy(&push2_rebased.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("b1.txt")).unwrap(),
        "commit-from-b1\n"
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("b2.txt")).unwrap(),
        "commit-from-b2\n"
    );

    lab.assert_one_way_isolation().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn conflict_protection_preserves_local_edits_on_owner() {
    let lab = OutboundLab::new(false, None).await;

    let (auth_code, _) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [&lab.b1_server_id],
            })),
        )
        .await;
    assert_eq!(auth_code, 200);

    let (ex_code, ex) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "conflict-k1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(ex_code, 201, "{ex}");
    let rep = PathBuf::from(ex["replica"]["path"].as_str().unwrap());

    // A 本地使用者直接修改 shared.txt（尚未被 B1 拉取），同時 B1 也修改同一檔案並推送。
    fs::write(
        lab.project_dir.join("shared.txt"),
        "precious-local-edit-on-a\n",
    )
    .unwrap();

    OutboundLab::host_git(&rep, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&rep, &["config", "user.name", "B1"]);
    fs::write(rep.join("shared.txt"), "conflicting-remote-edit-on-b1\n").unwrap();
    OutboundLab::host_git(&rep, &["add", "shared.txt"]);
    OutboundLab::host_git(&rep, &["commit", "-m", "conflicting edit"]);

    let push_conflict = OutboundLab::executor_git(&lab.b1, &rep, &["push"]).await;
    assert!(
        !push_conflict.status.success(),
        "conflicting push against unsaved local edits on A must not silently overwrite A"
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("shared.txt")).unwrap(),
        "precious-local-edit-on-a\n",
        "A 本地未同步的修改必须完好保留，绝不能被远端写回覆盖"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn client_exit_and_offline_standalone_operation_and_reconnect_recovery() {
    // 設定 A 的 UI 中轉閒置時間為 2 秒，驗證 UI 閒置不中斷反向池通道，且中轉請求按需透明自動喚醒。
    let mut lab = OutboundLab::new(false, Some(2)).await;

    let (auth_code, _) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [&lab.b1_server_id],
            })),
        )
        .await;
    assert_eq!(auth_code, 200);

    let (ex_code, ex) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "offline-k1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "sleep 30"],
            })),
        )
        .await;
    assert_eq!(ex_code, 201, "{ex}");
    let replica_id = ex["replicaId"].as_str().unwrap().to_string();
    let remote_project_id = ex["remoteProjectId"].as_str().unwrap().to_string();
    let remote_session_id = ex["session"]["id"].as_str().unwrap().to_string();
    let rep = PathBuf::from(ex["replica"]["path"].as_str().unwrap());

    OutboundLab::host_git(&rep, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&rep, &["config", "user.name", "B1"]);

    // 1. 模擬所有客戶端退出並等待超過 TAP_CODE_RELAY_IDLE_SECS（2 秒）：
    //    - 反向池通道不受 UI 中轉閒置影響，B1 執行 `git push` 依然即時寫回 A！
    //    - 客戶端重新發起中轉請求 `/servers/{b1}/api/sessions` 時無須手動點「连接」即可透明自動喚醒！
    tokio::time::sleep(Duration::from_millis(2800)).await;

    fs::write(rep.join("while-idle.txt"), "pushed-after-relay-idle\n").unwrap();
    OutboundLab::host_git(&rep, &["add", "while-idle.txt"]);
    OutboundLab::host_git(&rep, &["commit", "-m", "push while ui relay idle"]);
    let idle_push = OutboundLab::executor_git(&lab.b1, &rep, &["push"]).await;
    assert!(
        idle_push.status.success(),
        "reverse tunnel must stay alive when UI relay is idle: {}",
        String::from_utf8_lossy(&idle_push.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("while-idle.txt")).unwrap(),
        "pushed-after-relay-idle\n"
    );

    let (relayed_code, relayed_sessions) = lab
        .a_call(
            Method::GET,
            &format!("/servers/{}/api/sessions", lab.b1_server_id),
            None,
        )
        .await;
    assert_eq!(
        relayed_code, 200,
        "UI 中轉閒置後應按需透明自動喚醒，不得回 503：{relayed_sessions}"
    );
    assert!(relayed_sessions
        .as_array()
        .unwrap()
        .iter()
        .any(|s| s["id"] == remote_session_id));

    // 2. 關閉本地擁有端 A（模擬筆記型電腦休眠／關機離線）：
    //    - B1 既有會話繼續獨立運作；
    //    - B1 副本標為 `disconnected`，但 `needsConfirmation` 必須為 `false`；
    //    - B1 可直接在該副本項目新建本地會話並完成本地 Git 提交；
    //    - 離線期間 `git push` 乾淨失敗，不影響 B1 本地提交。
    lab.a.stop();

    wait_until(
        "B1 marks replica disconnected without needsConfirmation",
        || async {
            let (_, list) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
            list["replicas"]
                .as_array()
                .and_then(|arr| arr.iter().find(|r| r["id"] == replica_id))
                .is_some_and(|r| r["state"] == "disconnected" && r["needsConfirmation"] == false)
        },
    )
    .await;

    // 既有會話仍在運行，且在 B1 上直接啟動新會話照常成功！
    let (_, b1_live) = lab.b1_call(Method::GET, "/sessions", None).await;
    assert!(b1_live
        .as_array()
        .unwrap()
        .iter()
        .any(|s| s["id"] == remote_session_id && s["status"] == "running"));

    let (offline_launch_code, offline_sess) = lab
        .b1_call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": remote_project_id,
                "agent": "shell",
                "args": ["-c", "printf 'standalone-ok\n' > standalone.txt"],
            })),
        )
        .await;
    assert_eq!(offline_launch_code, 201, "{offline_sess}");
    assert_eq!(offline_sess["poolReplicaId"], replica_id);

    wait_until("standalone session writes file while A offline", || async {
        fs::read_to_string(rep.join("standalone.txt"))
            .map(|s| s == "standalone-ok\n")
            .unwrap_or(false)
    })
    .await;

    OutboundLab::host_git(&rep, &["add", "standalone.txt"]);
    OutboundLab::host_git(&rep, &["commit", "-m", "offline standalone commit"]);
    let offline_push = OutboundLab::executor_git(&lab.b1, &rep, &["push"]).await;
    assert!(
        !offline_push.status.success(),
        "git push must fail cleanly while A is offline"
    );
    // 離線推送失敗後仍為 disconnected，不得誤標為 revoked 或要求手動確認。
    let (_, list_after_fail) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
    let rep_after_fail = &list_after_fail["replicas"][0];
    assert_eq!(rep_after_fail["state"], "disconnected");
    assert_eq!(rep_after_fail["needsConfirmation"], false);

    // 3. 重新啟動 A（監聽全新隨機埠，B1 仍完全不知道 A 的位址）：
    //    A 背景監督器自動以同一把 TOFU P-256 身份密鑰連回 B1，副本自動恢復 `ready`，B1 推送立即寫回 A！
    lab.restart_a();

    wait_until(
        "A automatically reconnects reverse channel to B1",
        || async {
            let (_, list) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
            list["replicas"]
                .as_array()
                .and_then(|arr| arr.iter().find(|r| r["id"] == replica_id))
                .is_some_and(|r| r["state"] == "ready" && r["needsConfirmation"] == false)
        },
    )
    .await;

    let recovered_push = OutboundLab::executor_git(&lab.b1, &rep, &["push"]).await;
    assert!(
        recovered_push.status.success(),
        "git push after A reconnects failed: {}",
        String::from_utf8_lossy(&recovered_push.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("standalone.txt")).unwrap(),
        "standalone-ok\n"
    );

    let _ = lab
        .b1_call(
            Method::POST,
            &format!("/sessions/{remote_session_id}/terminate"),
            None,
        )
        .await;
    lab.assert_one_way_isolation().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn revoking_single_kernel_blocks_it_immediately_while_other_kernel_continues() {
    let lab = OutboundLab::new(true, None).await;
    let b2_server_id = lab.b2_server_id.clone().unwrap();

    let (auth_code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir,
                "grant": [&lab.b1_server_id, &b2_server_id],
            })),
        )
        .await;
    assert_eq!(auth_code, 200, "{share}");
    let share_id = share["id"].as_str().unwrap().to_string();

    let (c1, ex1) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "rev-b1",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(c1, 201, "{ex1}");
    let b1_replica_id = ex1["replicaId"].as_str().unwrap().to_string();
    let b1_project_id = ex1["remoteProjectId"].as_str().unwrap().to_string();
    let rep1 = PathBuf::from(ex1["replica"]["path"].as_str().unwrap());

    let (c2, ex2) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "rev-b2",
                "projectId": lab.project_id,
                "serverId": b2_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(c2, 201, "{ex2}");
    let rep2 = PathBuf::from(ex2["replica"]["path"].as_str().unwrap());

    // 單獨撤銷 B1 的授權（保留 B2）。
    let (del_code, updated_share) = lab
        .a_call(
            Method::DELETE,
            &format!("/pool/shares/{share_id}/grants/{}", lab.b1_server_id),
            None,
        )
        .await;
    assert_eq!(del_code, 200, "{updated_share}");
    assert_eq!(
        updated_share["peers"],
        json!([lab.b2_backend_id.as_deref().unwrap()])
    );

    // B1 副本應立即由反向通道 Catalog 推送標為 `revoked`。
    wait_until("B1 replica transitions to revoked", || async {
        let (_, list) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
        list["replicas"]
            .as_array()
            .and_then(|arr| arr.iter().find(|r| r["id"] == b1_replica_id))
            .is_some_and(|r| r["state"] == "revoked")
    })
    .await;

    // B1 被撤銷後：A 派發新執行回 403、B1 拉取與推送被拒、B1 直接在副本項目新建會話回 403。
    let (ex_denied_code, ex_denied) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "rev-b1-after",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(ex_denied_code, 403, "{ex_denied}");

    fs::write(lab.project_dir.join("hello.txt"), "after-b1-revoked\n").unwrap();
    let b1_pull = OutboundLab::executor_git(&lab.b1, &rep1, &["pull", "--ff-only"]).await;
    assert!(
        !b1_pull.status.success(),
        "revoked B1 must not pull updates"
    );

    OutboundLab::host_git(&rep1, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&rep1, &["config", "user.name", "B1"]);
    fs::write(rep1.join("illegal.txt"), "should-not-writeback\n").unwrap();
    OutboundLab::host_git(&rep1, &["add", "illegal.txt"]);
    OutboundLab::host_git(&rep1, &["commit", "-m", "attempt after revoke"]);
    let b1_push = OutboundLab::executor_git(&lab.b1, &rep1, &["push"]).await;
    assert!(!b1_push.status.success(), "revoked B1 must not push");
    assert!(!lab.project_dir.join("illegal.txt").exists());

    let (b1_launch_code, b1_launch_err) = lab
        .b1_call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": b1_project_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(b1_launch_code, 403, "{b1_launch_err}");
    assert_eq!(b1_launch_err["code"], "not_shared");

    // 與此同時，仍保有授權的 B2 拉取與推送完全正常！
    let b2_host = lab.b2.as_ref().unwrap();
    let b2_pull = OutboundLab::executor_git(b2_host, &rep2, &["pull", "--ff-only"]).await;
    assert!(
        b2_pull.status.success(),
        "B2 pull failed: {}",
        String::from_utf8_lossy(&b2_pull.stderr)
    );
    assert_eq!(
        fs::read_to_string(rep2.join("hello.txt")).unwrap(),
        "after-b1-revoked\n"
    );

    OutboundLab::host_git(&rep2, &["config", "user.email", "b2@tap.local"]);
    OutboundLab::host_git(&rep2, &["config", "user.name", "B2"]);
    fs::write(rep2.join("b2-after-revoke.txt"), "b2-authorized-ok\n").unwrap();
    OutboundLab::host_git(&rep2, &["add", "b2-after-revoke.txt"]);
    OutboundLab::host_git(&rep2, &["commit", "-m", "b2 push after b1 revoked"]);
    let b2_push = OutboundLab::executor_git(b2_host, &rep2, &["push"]).await;
    assert!(
        b2_push.status.success(),
        "B2 push failed: {}",
        String::from_utf8_lossy(&b2_push.stderr)
    );
    assert_eq!(
        fs::read_to_string(lab.project_dir.join("b2-after-revoke.txt")).unwrap(),
        "b2-authorized-ok\n"
    );

    lab.assert_one_way_isolation().await;
}

// 讀取傳輸中的 PACK 標頭。解包後物件會去重，無法從本機物件數判斷傳輸量。
async fn transfer_counts(
    a: &TestBackend,
    b: &TestBackend,
    source: &Path,
    owner: &str,
    share: &str,
    protocol: &str,
) {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    let paths = tap_code_server::pool::shadow::SharePaths::for_share(a.data_dir(), share);
    let url = format!("tap-pool://{owner}/{share}");
    let mut path = vec![b.data_dir().join("bin")];
    path.extend(std::env::split_paths(
        &tap_code_server::pool::shadow::git_binary_and_path().1,
    ));
    let git = |cwd: &Path| {
        let mut cmd = tokio::process::Command::new("git");
        cmd.env_clear()
            .env("PATH", std::env::join_paths(&path).unwrap())
            .env("HOME", dir)
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("LC_ALL", "C")
            .current_dir(cwd)
            .args([
                "-c",
                protocol,
                "-c",
                "user.name=test",
                "-c",
                "user.email=test@example.invalid",
            ])
            .kill_on_drop(true);
        cmd
    };
    let run = |mut cmd: tokio::process::Command| async move {
        let out = tokio::time::timeout(WAIT, cmd.output())
            .await
            .unwrap()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8(out.stdout).unwrap()
    };
    let count = |name: &str| {
        let data = fs::read(dir.join(name)).unwrap();
        assert_eq!(&data[..4], b"PACK");
        u32::from_be_bytes(data[8..12].try_into().unwrap())
    };
    for n in 0..40 {
        fs::write(source.join(format!("sample-{n}")), vec![n; 8192]).unwrap();
    }
    let mut clone = git(dir);
    clone
        .env("GIT_TRACE_PACKFILE", dir.join("first"))
        .args(["clone", "-q", &url, "copy"]);
    run(clone).await;
    let copy = dir.join("copy");
    for n in 0..40 {
        assert_eq!(
            fs::read(copy.join(format!("sample-{n}"))).unwrap(),
            vec![n; 8192]
        );
    }
    fs::write(source.join("sample-0"), b"changed").unwrap();
    let mut refresh = git(&copy);
    refresh.args(["ls-remote", "origin"]);
    run(refresh).await;
    // 上層尚未選支，直接在測試的影子倉庫建立沒有父提交的第二起點。
    let mut commit = git(&paths.shadow_git);
    commit.args(["commit-tree", "refs/heads/main^{tree}", "-m", "independent"]);
    let oid = run(commit).await;
    let mut publish = git(&paths.shadow_git);
    publish.args(["update-ref", "refs/heads/second", oid.trim()]);
    run(publish).await;
    let private = "refs/tap/archive/private";
    let mut archive = git(&paths.shadow_git);
    archive.args(["update-ref", private, oid.trim()]);
    run(archive).await;
    let mut list = git(&copy);
    list.args(["ls-remote", "origin"]);
    let names = run(list).await;
    assert!(names.contains("refs/heads/second") && !names.contains("refs/tap/"));
    let mut fetch = git(&copy);
    fetch.env("GIT_TRACE_PACKFILE", dir.join("next")).args([
        "fetch",
        "origin",
        "refs/heads/second:refs/remotes/origin/second",
    ]);
    run(fetch).await;
    let mut fsck = git(&copy);
    fsck.args(["fsck", "--full"]);
    run(fsck).await;
    let mut show = git(&copy);
    show.args(["show", "origin/second:sample-0"]);
    assert_eq!(run(show).await, "changed");
    let mut merge = git(&copy);
    merge.args(["merge", "origin/second"]);
    let out = merge.output().await.unwrap();
    assert!(
        !out.status.success()
            && String::from_utf8_lossy(&out.stderr)
                .contains("refusing to merge unrelated histories")
    );
    let mut push = git(&copy);
    push.env("GIT_TRACE_PACKET", dir.join("push-trace")).args([
        "push",
        "origin",
        "HEAD:refs/tap/archive/new",
    ]);
    let out = tokio::time::timeout(WAIT, push.output())
        .await
        .unwrap()
        .unwrap();
    assert!(!out.status.success());
    let trace = fs::read_to_string(dir.join("push-trace")).unwrap();
    assert!(trace.contains("refs/heads/main") && !trace.contains(private));
    let mut refs = git(&paths.shadow_git);
    refs.args(["for-each-ref", "--format=%(refname)", "refs/tap/"]);
    assert_eq!(run(refs).await.trim(), private);
    eprintln!("{protocol} first={} next={}", count("first"), count("next"));
    assert!(count("first") >= 42);
    assert!(count("next") <= 4);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_independent_pack() {
    let lab = super::pool_read::Lab::new(true).await;
    transfer_counts(
        &lab.a,
        &lab.b,
        &lab.root.path().join("source"),
        &lab.server,
        &lab.share,
        "protocol.version=0",
    )
    .await;
    lab.clean_groups().await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reverse_independent_pack() {
    let lab = OutboundLab::new(false, None).await;
    let (code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({"path":lab.project_dir,"grant":[lab.b1_server_id]})),
        )
        .await;
    assert_eq!(code, 200);
    let id = share["id"].as_str().unwrap();
    let (code,_)=lab.a_call(Method::POST,"/pool/execute",Some(json!({"idempotencyKey":"pack-test","projectId":lab.project_id,"serverId":lab.b1_server_id,"agent":"shell","args":["-c","exit 0"]}))).await;
    assert_eq!(code, 201);
    transfer_counts(
        &lab.a,
        &lab.b1,
        &lab.project_dir,
        &lab.a_backend_id,
        id,
        "protocol.version=2",
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reverse_channel_catalog_updates_on_same_tree_branch_switch() {
    let lab = OutboundLab::new(false, None).await;
    let (code, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({"path": lab.project_dir, "grant": [lab.b1_server_id]})),
        )
        .await;
    assert_eq!(code, 200, "{share}");
    assert_eq!(share["branch"], "main");
    assert_eq!(share["versioned"], true);
    assert_eq!(share["syncState"], "active");
    let share_id = share["id"].as_str().unwrap().to_string();

    // 等反向通道在 B1 建立完成且初始目錄可見 branch=main。
    let deadline = Instant::now() + WAIT;
    loop {
        let (st, avail) = lab
            .b1_call(
                Method::GET,
                &format!("/pool/servers/{}/available", lab.a_backend_id),
                None,
            )
            .await;
        if st == 200
            && avail["shares"].as_array().is_some_and(|arr| {
                arr.iter()
                    .any(|s| s["id"] == share_id && s["branch"] == "main")
            })
        {
            break;
        }
        assert!(Instant::now() < deadline, "等待 B1 反向通道目錄逾時");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // 先在 main 上透過 /pool/execute 準備 B1 副本與本機 git-remote-tap-pool helper。
    let (ec, ev) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "rev-cat-init",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "exit 0"]
            })),
        )
        .await;
    assert_eq!(ec, 201, "{ev}");

    // A 切到 feature-rev（檔案內容完全不變），由 B1 經反向通道執行 ls-remote 觸發 A 快照；
    // A 必須更新 pool_shares 並透過反向通道 Catalog 推送新分支 feature-rev 給 B1。
    OutboundLab::host_git(&lab.project_dir, &["switch", "-q", "-c", "feature-rev"]);

    let url = format!("tap-pool://{}/{share_id}", lab.a_backend_id);
    let mut path_dirs = vec![lab.b1.data_dir().join("bin")];
    path_dirs.extend(std::env::split_paths(
        &tap_code_server::pool::shadow::git_binary_and_path().1,
    ));
    let ls = Command::new("git")
        .env_clear()
        .env("PATH", std::env::join_paths(&path_dirs).unwrap())
        .env("HOME", lab.root.path())
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args(["ls-remote", &url])
        .output()
        .unwrap();
    assert!(
        ls.status.success(),
        "ls-remote failed: {}",
        String::from_utf8_lossy(&ls.stderr)
    );
    let ls_out = String::from_utf8_lossy(&ls.stdout);
    assert!(
        ls_out.contains("refs/heads/feature-rev"),
        "影子倉庫應已發佈 feature-rev：{ls_out}"
    );

    let deadline2 = Instant::now() + WAIT;
    loop {
        let (st, avail) = lab
            .b1_call(
                Method::GET,
                &format!("/pool/servers/{}/available", lab.a_backend_id),
                None,
            )
            .await;
        if st == 200
            && avail["shares"].as_array().is_some_and(|arr| {
                arr.iter()
                    .any(|s| s["id"] == share_id && s["branch"] == "feature-rev")
            })
        {
            break;
        }
        assert!(
            Instant::now() < deadline2,
            "檔案未變但分支切換後，反向通道應推送新分支到 B1"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// 經反向通道推送之後、寫回之前 A 切到別的分支。回傳共享與副本的路徑。
async fn waiting_over_reverse(lab: &OutboundLab) -> (String, String) {
    let src = &lab.project_dir;
    let (status, share) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({"path": src, "grant": [&lab.b1_server_id]})),
        )
        .await;
    assert_eq!(status, 200, "{share}");
    let share = format!("/pool/shares/{}", share["id"].as_str().unwrap());
    let (status, session) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey": "waiting-writeback",
                "projectId": lab.project_id,
                "serverId": lab.b1_server_id,
                "agent": "shell",
                "args": ["-c", "true"],
            })),
        )
        .await;
    assert_eq!(status, 201, "{session}");
    let copy = PathBuf::from(session["replica"]["path"].as_str().unwrap());
    let replica = format!("/pool/replicas/{}", session["replicaId"].as_str().unwrap());
    OutboundLab::host_git(&copy, &["config", "user.email", "b1@tap.local"]);
    OutboundLab::host_git(&copy, &["config", "user.name", "B1"]);
    fs::write(copy.join("hello.txt"), "from b1\n").unwrap();
    OutboundLab::host_git(&copy, &["commit", "-qam", "from b1"]);

    // hook 結束前切走：引用照常更新，寫回停在等待。
    let shadow = lab
        .a
        .data_dir()
        .join("pool")
        .join(share.trim_start_matches("/pool/"))
        .join("shadow.git");
    let hook = shadow.join("hooks/post-receive");
    fs::create_dir_all(hook.parent().unwrap()).unwrap();
    fs::write(
        &hook,
        format!(
            "#!/bin/sh\nunset GIT_DIR GIT_QUARANTINE_PATH\ncd '{}' && git symbolic-ref HEAD refs/heads/other\n",
            src.display()
        ),
    )
    .unwrap();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
    let out = OutboundLab::executor_git(&lab.b1, &copy, &["push"]).await;
    fs::remove_file(&hook).unwrap();
    let message = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(message.contains("推送已接收，写回已暂停"), "{message}");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"v1\n");
    wait_until("B 看到封锁", || async {
        b1_row(lab).await["state"] == "blocked"
    })
    .await;
    (share, replica)
}

async fn b1_row(lab: &OutboundLab) -> Value {
    let (_, list) = lab.b1_call(Method::GET, "/pool/replicas", None).await;
    list["replicas"][0].clone()
}

/// B 沒有收到離線期間的任何更新，重新連線只靠 Hello 的完整清單收斂。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restarted_executor_applies_latest_catalog_without_another_change() {
    let mut lab = OutboundLab::new(false, None).await;
    let (code, info) = lab
        .a_call(
            Method::POST,
            "/pool/shares/authorize",
            Some(json!({
                "path": lab.project_dir, "grant": [lab.b1_server_id]
            })),
        )
        .await;
    assert_eq!(code, 200, "{info}");
    let share = format!("/pool/shares/{}", info["id"].as_str().unwrap());
    let (code, created) = lab
        .a_call(
            Method::POST,
            "/pool/execute",
            Some(json!({
                "idempotencyKey":"restart-copy", "projectId":lab.project_id,
                "serverId":lab.b1_server_id, "agent":"shell", "args":["-c","true"]
            })),
        )
        .await;
    assert_eq!(code, 201, "{created}");
    lab.b1.stop();
    for name in ["first", "second", "last"] {
        let (code, body) = lab
            .a_call(Method::PATCH, &share, Some(json!({"name":name})))
            .await;
        assert_eq!(code, 200, "{body}");
    }
    let home = lab.root.path().join("home");
    lab.b1.restart_with(|cmd, _| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", &home)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    });
    // 測試後端重開會換埠，讓 A 重新連接原本的 B。
    let (code, _) = lab
        .a_call(
            Method::POST,
            &format!("/servers/{}/reconnect", lab.b1_server_id),
            Some(json!({"url":lab.b1.url(),"token":lab.b1.token})),
        )
        .await;
    assert_eq!(code, 200);
    wait_until("B 接回最新名稱及就緒狀態", || async {
        let row = b1_row(&lab).await;
        row["name"] == "last" && row["state"] == "ready"
    })
    .await;
}

/// 反向通道：A 切換分支不會主動通知 B，B 從按鈕更新時重新查詢清單，看到可以連線，A 接著把停下的寫回做完。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reverse_channel_finishes_a_waiting_writeback_after_switching_back() {
    let lab = OutboundLab::new(false, None).await;
    let src = &lab.project_dir;
    let (share, replica) = waiting_over_reverse(&lab).await;
    let update = format!("{replica}/update");
    let (status, body) = lab.b1_call(Method::POST, &update, None).await;
    assert_eq!((status, &body["code"]), (409, &json!("blocked")), "{body}");

    OutboundLab::host_git(src, &["symbolic-ref", "HEAD", "refs/heads/main"]);
    let (status, body) = lab.b1_call(Method::POST, &update, None).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(fs::read(src.join("hello.txt")).unwrap(), b"from b1\n");
    let (_, after) = lab.a_call(Method::GET, &share, None).await;
    assert_eq!(after["state"], "active", "{after}");
    assert_eq!(after["transactions"][0]["state"], "synced", "{after}");
    wait_until("B 恢复就绪", || async {
        b1_row(&lab).await["state"] == "ready"
    })
    .await;
    lab.assert_one_way_isolation().await;
}

/// 來源所在的磁碟沒有回應時，只有主動查詢的那一次在等；同一條反向通道照常送出新的清單，對方照常處理。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stalled_source_does_not_hold_up_the_reverse_channel() {
    let lab = OutboundLab::new(false, None).await;
    let (share, _) = waiting_over_reverse(&lab).await;
    let src = &lab.project_dir;
    OutboundLab::host_git(src, &["symbolic-ref", "HEAD", "refs/heads/main"]);
    let query = format!("/pool/servers/{}/available", lab.a_backend_id);

    let stalled = StalledHead::new(src);
    let send = |request: reqwest::RequestBuilder, host: &TestBackend| {
        tokio::spawn(request.bearer_auth(&host.token).send())
    };
    let waiting = send(lab.client.get(lab.b1.api(&query)), &lab.b1);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(!waiting.is_finished(), "查詢沒有在觀測來源");

    // 第一份清單仍含停下的共享；產生它的時候若去觀測來源，連線迴圈就停在這裡，第二份送不出去。
    let other = lab.root.path().join("other-project");
    fs::create_dir(&other).unwrap();
    fs::write(other.join("note.txt"), "note").unwrap();
    let input = json!({"path": other, "grant": [&lab.b1_server_id]});
    let (status, added) = lab
        .a_call(Method::POST, "/pool/shares/authorize", Some(input))
        .await;
    assert_eq!(status, 200, "{added}");
    tokio::time::sleep(Duration::from_millis(500)).await;
    let grant = lab.a.api(&format!("{share}/grants/{}", lab.b1_server_id));
    let revoke = send(lab.client.delete(grant), &lab.a);
    let revoked = wait_until("B 看到授权已撤销", || async {
        b1_row(&lab).await["state"] == "revoked"
    });
    tokio::time::timeout(Duration::from_secs(10), revoked)
        .await
        .expect("反向通道被觀測來源拖住");
    assert!(!waiting.is_finished(), "來源應仍沒有回應");

    drop(stalled);
    for request in [waiting, revoke] {
        assert_eq!(request.await.unwrap().unwrap().status().as_u16(), 200);
    }
    let (status, list) = lab.b1_call(Method::GET, &query, None).await;
    assert_eq!(status, 200, "{list}");
    assert_eq!(list["shares"].as_array().unwrap().len(), 1, "{list}");
    assert_eq!(list["shares"][0]["id"], added["id"], "{list}");
}
