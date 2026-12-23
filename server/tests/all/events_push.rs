//! 事件通道（src/events.rs）即時脈衝與四類新推送（resources、servers、update、parsers）整合測試。

use crate::common;

use futures_util::{SinkExt, StreamExt};
use reqwest::Method;
use serde_json::{json, Value};
use std::process::Command;
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message;

struct Backend {
    inner: common::TestBackend,
}

impl std::ops::Deref for Backend {
    type Target = common::TestBackend;
    fn deref(&self) -> &Self::Target {
        &self.inner
    }
}

impl Backend {
    fn start() -> Self {
        let inner = common::TestBackend::start_with(|cmd, data_dir| {
            // 在看守啟動並鎖定 data_dir 之後才於其下建立假 HOME，避免先建獨立 tempdir 再啟看守的 SIGKILL 空窗。
            let home = data_dir.join(".test-home");
            std::fs::create_dir_all(&home).unwrap();
            cmd.env("HOME", &home)
                .env_remove("CODEX_HOME")
                .env_remove("CLAUDE_CONFIG_DIR");
        });
        Self { inner }
    }

    fn api(&self, path: &str) -> String {
        self.inner.api(path)
    }

    async fn call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut request = reqwest::Client::new()
            .request(method, self.api(path))
            .bearer_auth(&self.inner.token);
        if let Some(body) = body {
            request = request
                .header("content-type", "application/json")
                .body(body.to_string());
        }
        let response = request.send().await.unwrap();
        let status = response.status().as_u16();
        let bytes = response.bytes().await.unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }
}

type EventsSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect_events(backend: &Backend) -> EventsSocket {
    let (mut ws, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
            .await
            .unwrap();
    ws.send(Message::Text(
        json!({"type": "auth", "token": backend.token})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    ws
}

async fn next_json(ws: &mut EventsSocket, limit: Duration) -> Option<Value> {
    let deadline = Instant::now() + limit;
    while let Some(rest) = deadline.checked_duration_since(Instant::now()) {
        match tokio::time::timeout(rest, ws.next()).await {
            Ok(Some(Ok(Message::Text(text)))) => {
                if let Ok(value) = serde_json::from_str::<Value>(&text) {
                    return Some(value);
                }
            }
            Ok(Some(Ok(Message::Ping(data)))) => {
                let _ = ws.send(Message::Pong(data)).await;
            }
            Ok(Some(Ok(_))) => continue,
            _ => return None,
        }
    }
    None
}

async fn until_type(ws: &mut EventsSocket, kind: &str, limit: Duration) -> Value {
    let deadline = Instant::now() + limit;
    while let Some(rest) = deadline.checked_duration_since(Instant::now()) {
        let Some(value) = next_json(ws, rest).await else {
            break;
        };
        if value["type"].as_str() == Some(kind) {
            return value;
        }
    }
    panic!("超时未收到事件：{kind}");
}

#[tokio::test]
async fn info_declares_ws_push_capabilities() {
    let backend = Backend::start();
    let (status, info) = backend.call(Method::GET, "/info", None).await;
    assert_eq!(status, 200);
    let caps = &info["capabilities"];
    assert_eq!(caps["wsResources"], json!(true));
    assert_eq!(caps["wsServers"], json!(true));
    assert_eq!(caps["wsUpdate"], json!(true));
    assert_eq!(caps["wsParsers"], json!(true));
    assert_eq!(caps["wsUsageToday"], json!(true));
    assert_eq!(caps["wsLogs"], json!(true));
    assert_eq!(caps["wsChannels"], json!(true));
    assert_eq!(caps["wsAgentJobs"], json!(true));
    assert_eq!(caps["wsAccountSwitch"], json!(true));
    assert_eq!(caps["wsWorktreeChanges"], json!(true));
    assert_eq!(caps["wsPr"], json!(true));
}

#[tokio::test]
async fn events_pushes_initial_snapshots_and_pulse_updates_quickly() {
    let backend = Backend::start();
    let mut ws = connect_events(&backend).await;

    // 連線後應立即收到初始快照（包含新增的 servers、update、parsers）。
    let mut seen = std::collections::HashSet::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while seen.len() < 7 {
        let rest = deadline
            .checked_duration_since(Instant::now())
            .expect("等待初始事件超時");
        let message = next_json(&mut ws, rest).await.expect("連線意外中斷");
        if let Some(kind) = message["type"].as_str() {
            if matches!(
                kind,
                "sessions" | "shells" | "quota" | "teams" | "servers" | "update" | "parsers"
            ) {
                seen.insert(kind.to_string());
            }
        }
    }
    assert!(seen.contains("servers"));
    assert!(seen.contains("update"));
    assert!(seen.contains("parsers"));

    // 觸發專案新增：事件脈衝應於遠短於舊 1 秒輪詢週期的時間內即時推送。
    let dir = tempfile::tempdir_in(backend.data_dir()).unwrap();
    let started = Instant::now();
    let (status, _) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({
                "name": "PulseDemo",
                "path": dir.path().to_str().unwrap(),
            })),
        )
        .await;
    assert_eq!(status, 201);
    let pushed = until_type(&mut ws, "projects", Duration::from_secs(2)).await;
    let elapsed = started.elapsed();
    assert!(
        pushed["projects"]
            .as_array()
            .unwrap()
            .iter()
            .any(|project| project["name"] == "PulseDemo"),
        "projects 推送未包含新建項目：{pushed}"
    );
    assert!(
        elapsed < Duration::from_millis(800),
        "事件脈衝推送耗時過長：{elapsed:?}"
    );

    // 觸發解析器檢查：應透過事件連線推送最新 parsers 摘要。
    let (status, _) = backend
        .call(Method::POST, "/agents/claude/parser/check", None)
        .await;
    assert_eq!(status, 200);
    let parsers = until_type(&mut ws, "parsers", Duration::from_secs(3)).await;
    let claude = parsers["parsers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["agent"] == "claude")
        .expect("parsers 推送應包含 claude");
    assert!(claude["at"].as_u64().is_some());
}

#[tokio::test]
async fn events_resources_on_demand_summary_and_detail() {
    let backend = Backend::start();
    let mut ws = connect_events(&backend).await;
    let _ = until_type(&mut ws, "parsers", Duration::from_secs(5)).await;

    // 尚未訂閱前，等待短時間內不應推送 resources。
    let unexpected = next_json(&mut ws, Duration::from_millis(300)).await;
    assert!(
        unexpected.as_ref().and_then(|v| v["type"].as_str()) != Some("resources"),
        "未訂閱不應推送 resources：{unexpected:?}"
    );

    // 訂閱概覽層級（detail: false）。
    ws.send(Message::Text(
        json!({"type": "resources", "on": true, "detail": false})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let summary = until_type(&mut ws, "resources", Duration::from_secs(5)).await;
    assert_eq!(summary["detail"], json!(false));
    assert!(summary["data"]["at"].as_u64().is_some());

    // 升級為詳情層級（detail: true）。
    ws.send(Message::Text(
        json!({"type": "resources", "on": true, "detail": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let detail = loop {
        let message = until_type(&mut ws, "resources", Duration::from_secs(5)).await;
        if message["detail"] == json!(true) {
            break message;
        }
    };
    assert!(detail["data"]["sessions"].is_array());
    assert!(detail["data"]["leftovers"].is_array());

    // 退訂後連線維持正常。
    ws.send(Message::Text(
        json!({"type": "resources", "on": false}).to_string().into(),
    ))
    .await
    .unwrap();
    ws.send(Message::Text(json!({"type": "ping"}).to_string().into()))
        .await
        .unwrap();
    let pong = until_type(&mut ws, "pong", Duration::from_secs(2)).await;
    assert_eq!(pong["type"], json!("pong"));
}

#[tokio::test]
async fn events_pushes_servers_pairing_and_cancel() {
    let local = Backend::start();
    let remote = Backend::start();
    let mut ws = connect_events(&local).await;
    let initial = until_type(&mut ws, "servers", Duration::from_secs(5)).await;
    assert_eq!(initial["servers"], json!([]));

    // 遠端建立配對碼，本機發起添加伺服器。
    let (status, code_resp) = remote
        .call(Method::POST, "/pairings", Some(json!({"by": "测试主机"})))
        .await;
    assert_eq!(status, 200, "建立配對碼失敗：{code_resp}");
    let code = code_resp["short"].as_str().unwrap().to_string();

    let (status, started) = local
        .call(
            Method::POST,
            "/servers",
            Some(json!({
                "url": format!("http://{}", remote.address),
                "code": code,
            })),
        )
        .await;
    assert_eq!(status, 200, "發起配對失敗：{started}");
    let id = started["id"].as_str().unwrap().to_string();

    // 應即時經 WS 推送包含該配對中伺服器的清單。
    let pairing_push = until_type(&mut ws, "servers", Duration::from_secs(3)).await;
    let entry = pairing_push["servers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["id"] == id)
        .expect("servers 推送應包含正在配對的伺服器");
    assert_eq!(entry["state"], json!("pairing"));
    assert!(entry["pairing"]["check"].as_str().is_some());

    // 取消配對後應即時經 WS 推送移除結果。
    let (status, _) = local
        .call(Method::DELETE, &format!("/servers/{id}/pairing"), None)
        .await;
    assert_eq!(status, 204);
    let cancelled = until_type(&mut ws, "servers", Duration::from_secs(3)).await;
    assert!(
        !cancelled["servers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| item["id"] == id),
        "取消配對後 servers 推送不應再保留該伺服器：{cancelled}"
    );
}

#[tokio::test]
async fn events_pushes_usage_today_logs_channels_agent_jobs_and_account_switch() {
    let backend = Backend::start();
    let mut ws = connect_events(&backend).await;
    let _ = until_type(&mut ws, "parsers", Duration::from_secs(5)).await;

    // 1. 今日用量按需訂閱。
    ws.send(Message::Text(
        json!({"type": "usage-today", "on": true, "tz": 480})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let usage = until_type(&mut ws, "usage-today", Duration::from_secs(5)).await;
    assert_eq!(usage["tz"], json!(480));
    assert!(usage["report"].is_object());
    ws.send(Message::Text(
        json!({"type": "usage-today", "on": false})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();

    // 2. 通知渠道與日誌按需訂閱：新增渠道同時驗證 channels 與 logs 增量即時推送。
    ws.send(Message::Text(
        json!({"type": "channels", "on": true}).to_string().into(),
    ))
    .await
    .unwrap();
    let initial_channels = until_type(&mut ws, "channels", Duration::from_secs(3)).await;
    assert_eq!(initial_channels["channels"], json!([]));

    ws.send(Message::Text(
        json!({"type": "logs", "on": true, "after": 0})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    // 讀完既有開機日誌，避免干擾後續增量斷言。
    let _ = next_json(&mut ws, Duration::from_millis(250)).await;

    let (status, created) = backend
        .call(
            Method::POST,
            "/push/channels",
            Some(json!({
                "kind": "webhook",
                "format": "json",
                "name": "即时推送验证渠道",
                "url": "https://example.com/hook",
            })),
        )
        .await;
    assert_eq!(status, 201, "建立通知渠道失敗：{created}");
    let channel_id = created["id"].as_str().unwrap().to_string();

    let mut saw_channel = false;
    let mut saw_log = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    while !(saw_channel && saw_log) {
        let rest = deadline
            .checked_duration_since(Instant::now())
            .expect("等待 channels 與 logs 推送超時");
        let msg = next_json(&mut ws, rest).await.expect("連線意外中斷");
        match msg["type"].as_str() {
            Some("channels") => {
                if msg["channels"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|item| item["id"] == channel_id)
                {
                    saw_channel = true;
                }
            }
            Some("logs") => {
                if msg["entries"].as_array().unwrap().iter().any(|entry| {
                    entry["message"]
                        .as_str()
                        .is_some_and(|text| text.contains("即时推送验证渠道"))
                }) {
                    saw_log = true;
                }
            }
            _ => {}
        }
    }

    // 刪除渠道應即時推送空清單。
    let (status, _) = backend
        .call(
            Method::DELETE,
            &format!("/push/channels/{channel_id}"),
            None,
        )
        .await;
    assert_eq!(status, 200);
    let after_delete = until_type(&mut ws, "channels", Duration::from_secs(3)).await;
    assert_eq!(after_delete["channels"], json!([]));

    ws.send(Message::Text(
        json!({"type": "channels", "on": false}).to_string().into(),
    ))
    .await
    .unwrap();
    ws.send(Message::Text(
        json!({"type": "logs", "on": false}).to_string().into(),
    ))
    .await
    .unwrap();

    // 3. Agent 任務快照按需訂閱。
    ws.send(Message::Text(
        json!({"type": "agent-jobs", "on": true}).to_string().into(),
    ))
    .await
    .unwrap();
    let jobs = until_type(&mut ws, "agent-jobs", Duration::from_secs(3)).await;
    assert!(jobs["jobs"].is_object());
    ws.send(Message::Text(
        json!({"type": "agent-jobs", "on": false})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();

    // 4. 帳號切換進度訂閱不存在操作時回報 missing: true。
    ws.send(Message::Text(
        json!({
            "type": "account-switch",
            "on": true,
            "agent": "agy",
            "operationId": "no-such-op",
        })
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    let missing = until_type(&mut ws, "account-switch", Duration::from_secs(3)).await;
    assert_eq!(missing["agent"], json!("agy"));
    assert_eq!(missing["operationId"], json!("no-such-op"));
    assert_eq!(missing["missing"], json!(true));
}

#[tokio::test]
async fn events_follow_worktree_changes_pushes_on_git_edit() {
    let backend = Backend::start();
    let repo = tempfile::tempdir_in(backend.data_dir()).unwrap();
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(repo.path())
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    git(&["init", "-b", "main"]);
    git(&["config", "user.name", "Test"]);
    git(&["config", "user.email", "test@example.com"]);
    std::fs::write(repo.path().join("README.md"), "hello\n").unwrap();
    git(&["add", "README.md"]);
    git(&["commit", "-m", "init"]);

    let (status, project) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({
                "name": "WtRepo",
                "path": repo.path().to_str().unwrap(),
            })),
        )
        .await;
    assert_eq!(status, 201, "{project}");
    let project_id = project["id"].as_str().unwrap().to_string();

    let (status, session) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "shell",
                "worktree": {"name": "plan-a", "base": "main"},
            })),
        )
        .await;
    assert_eq!(status, 201, "{session}");
    let session_id = session["id"].as_str().unwrap().to_string();
    let wt_path = session["worktree"]["path"].as_str().unwrap().to_string();

    let mut ws = connect_events(&backend).await;
    let _ = until_type(&mut ws, "parsers", Duration::from_secs(5)).await;

    ws.send(Message::Text(
        json!({"type": "follow", "id": session_id, "worktree": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let initial = until_type(&mut ws, "worktree-changes", Duration::from_secs(5)).await;
    assert_eq!(initial["id"], json!(session_id));
    assert_eq!(initial["changes"]["files"], json!([]));

    // 在 worktree 內新增檔案並暫存（更新 .git/index 觸發 inotify）。
    std::fs::write(std::path::Path::new(&wt_path).join("added.txt"), "line1\n").unwrap();
    let staged = Command::new("git")
        .current_dir(&wt_path)
        .args(["add", "added.txt"])
        .output()
        .unwrap();
    assert!(staged.status.success());

    let updated = loop {
        let msg = until_type(&mut ws, "worktree-changes", Duration::from_secs(6)).await;
        if msg["id"] == json!(session_id)
            && msg["changes"]["files"]
                .as_array()
                .is_some_and(|files| files.iter().any(|f| f["path"] == "added.txt"))
        {
            break msg;
        }
    };
    assert!(updated["changes"]["files"]
        .as_array()
        .unwrap()
        .iter()
        .any(|f| f["path"] == "added.txt"));

    ws.send(Message::Text(
        json!({"type": "unfollow", "id": session_id, "worktree": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let _ = backend
        .call(
            Method::POST,
            &format!("/sessions/{session_id}/terminate"),
            None,
        )
        .await;
}

#[tokio::test]
async fn events_pr_on_demand_watch_refresh_and_unsubscribe() {
    let backend = Backend::start();
    let repo = tempfile::tempdir_in(backend.data_dir()).unwrap();
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(repo.path())
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    git(&["init", "-b", "main"]);
    git(&["config", "user.name", "Test"]);
    git(&["config", "user.email", "test@example.com"]);
    std::fs::write(repo.path().join("README.md"), "hello\n").unwrap();
    git(&["add", "README.md"]);
    git(&["commit", "-m", "init"]);

    let (status, project) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({
                "name": "PrRepo",
                "path": repo.path().to_str().unwrap(),
            })),
        )
        .await;
    assert_eq!(status, 201, "{project}");
    let project_id = project["id"].as_str().unwrap().to_string();

    let (status, session) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({
                "projectId": project_id,
                "agent": "shell",
            })),
        )
        .await;
    assert_eq!(status, 201, "{session}");
    let session_id = session["id"].as_str().unwrap().to_string();

    let mut ws1 = connect_events(&backend).await;
    let mut ws2 = connect_events(&backend).await;
    let _ = until_type(&mut ws1, "parsers", Duration::from_secs(5)).await;
    let _ = until_type(&mut ws2, "parsers", Duration::from_secs(5)).await;

    // 第一條連線訂閱，應收到 PR 資訊快照。
    ws1.send(Message::Text(
        json!({"type": "pr", "on": true, "id": session_id})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let first = until_type(&mut ws1, "pr", Duration::from_secs(8)).await;
    assert_eq!(first["id"], json!(session_id));
    assert!(first["info"]["available"].is_boolean());

    // 第二條連線訂閱同一個會話，應直接從新鮮快取即時收到。
    ws2.send(Message::Text(
        json!({"type": "pr", "on": true, "id": session_id})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let cached = until_type(&mut ws2, "pr", Duration::from_secs(2)).await;
    assert_eq!(cached["id"], json!(session_id));
    assert_eq!(cached["info"], first["info"]);

    // 要求強制重查，兩條連線都應收到刷新後的推送。
    ws1.send(Message::Text(
        json!({"type": "pr", "on": true, "id": session_id, "refresh": true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let refreshed1 = until_type(&mut ws1, "pr", Duration::from_secs(8)).await;
    let refreshed2 = until_type(&mut ws2, "pr", Duration::from_secs(8)).await;
    assert_eq!(refreshed1["id"], json!(session_id));
    assert_eq!(refreshed2["id"], json!(session_id));

    ws1.send(Message::Text(
        json!({"type": "pr", "on": false, "id": session_id})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    ws2.send(Message::Text(
        json!({"type": "pr", "on": false, "id": session_id})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let _ = backend
        .call(
            Method::POST,
            &format!("/sessions/{session_id}/terminate"),
            None,
        )
        .await;
}
