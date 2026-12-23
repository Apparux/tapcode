//! 通知渠道（src/channels.rs）：後端照系統推送的判斷，把同一則通知送到 Bark 與 Webhook。用本機假的接收端收請求：
//! 有頁面在眼前時不送；都不在眼前時送，標題與內容跟通知串流（本機 App 收到的，與系統推送同一份）一樣，Bark 與通用
//! JSON 另帶在 App 裡打開那個會話的網址。額度提醒跟系統推送一樣，頁面在眼前時也送。各家的格式與簽名、測試通知、
//! 失敗的原因與日誌不留網址也在這裡從頭到尾走一遍。

use axum::{
    body::Bytes,
    extract::{Path, RawQuery},
    http::StatusCode,
    response::IntoResponse,
    routing::post,
    Router,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::{SinkExt, StreamExt};
use hmac::{Hmac, Mac};
use reqwest::Method;
use serde_json::{json, Value};
use sha2::Sha256;
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};
use tokio_tungstenite::tungstenite::Message;

use crate::common;

/// bark-server 產生的那種裝置 key。
const KEY: &str = "ynJ5Ft4atkMkWeo2PAvFhF";

/// 一台測試用的後端：暫時的資料目錄、一把訪問凭据、聽 127.0.0.1 的隨機連接埠；結束時收掉。家目錄也是暫時的：這台
/// 機器上 CLI 的紀錄（~/.codex、~/.claude）寫著真的額度，讀到了會多送額度提醒到假的接收端。
struct HomeDir(std::path::PathBuf);

impl HomeDir {
    fn path(&self) -> &std::path::Path {
        &self.0
    }
}

struct Backend {
    inner: common::TestBackend,
    _home: HomeDir,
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
            let home = data_dir.join(".test-home");
            std::fs::create_dir_all(&home).unwrap();
            cmd.env("HOME", &home)
                .env_remove("CODEX_HOME")
                .env_remove("CLAUDE_CONFIG_DIR");
        });
        let _home = HomeDir(inner.data_dir().join(".test-home"));
        Self { inner, _home }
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

    async fn add(&self, body: Value) -> Value {
        let (status, channel) = self.call(Method::POST, "/push/channels", Some(body)).await;
        assert_eq!(status, 201, "{channel}");
        channel
    }

    async fn channels(&self) -> Vec<Value> {
        let (status, list) = self.call(Method::GET, "/push/channels", None).await;
        assert_eq!(status, 200, "{list}");
        list["channels"].as_array().unwrap().clone()
    }

    /// 這台的 backendId（App 的網址照它認出是哪一台）。
    async fn backend_id(&self) -> String {
        let (status, info) = self.call(Method::GET, "/info", None).await;
        assert_eq!(status, 200, "{info}");
        info["backendId"].as_str().unwrap().to_string()
    }

    /// 會話清單裡的那一筆（清單才有提醒、狀態這些這一刻的欄位）。
    async fn session(&self, id: &str) -> Value {
        let (_, list) = self.call(Method::GET, "/sessions", None).await;
        list.as_array()
            .unwrap()
            .iter()
            .find(|session| session["id"] == id)
            .cloned()
            .unwrap_or(Value::Null)
    }
}

/// 假的接收端收到的一則請求。
#[derive(Debug)]
struct Captured {
    path: String,
    query: String,
    body: Value,
}

/// 本機的假接收端：模擬 Bark 與各家的群機器人，記下收到的請求，照路徑回各家成功或失敗的樣子。
async fn receiver() -> (String, UnboundedReceiver<Captured>) {
    let (sender, receiver) = unbounded_channel();
    let app = Router::new().route(
        "/{*path}",
        post(
            move |Path(path): Path<String>, RawQuery(query): RawQuery, body: Bytes| {
                let sender = sender.clone();
                async move {
                    let path = format!("/{path}");
                    let response = if path.starts_with("/bark/") {
                        (StatusCode::OK, r#"{"code":200,"message":"success","timestamp":1}"#.to_string())
                    } else if let Some(key) = path.strip_prefix("/badbark/") {
                        // bark-server 找不到裝置時回的原因帶著 key。
                        (
                            StatusCode::BAD_REQUEST,
                            format!(r#"{{"code":400,"message":"failed to get device token: failed to get [{key}] device token from database","timestamp":1}}"#),
                        )
                    } else if path.starts_with("/robot/") || path.starts_with("/wecom") {
                        (StatusCode::OK, r#"{"errcode":0,"errmsg":"ok"}"#.to_string())
                    } else if path.starts_with("/feishu/") {
                        (StatusCode::OK, r#"{"code":0,"msg":"success","data":{}}"#.to_string())
                    } else {
                        (StatusCode::NO_CONTENT, String::new())
                    };
                    let _ = sender.send(Captured {
                        path,
                        query: query.unwrap_or_default(),
                        body: serde_json::from_slice(&body).unwrap_or(Value::Null),
                    });
                    response.into_response()
                }
            },
        ),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await });
    (format!("http://{address}"), receiver)
}

/// 從通知串流（Server-Sent Events）讀到下一則：一則一行 `data:`，冒號開頭的是保持連線的註解。
async fn next_notice<S, B, E>(stream: &mut S, buffer: &mut Vec<u8>) -> Option<Value>
where
    S: futures_util::Stream<Item = Result<B, E>> + Unpin,
    B: AsRef<[u8]>,
{
    loop {
        while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
            let line = String::from_utf8_lossy(&buffer[..end]).to_string();
            buffer.drain(..=end);
            if let Some(data) = line.strip_prefix("data:") {
                return serde_json::from_str(data.trim()).ok();
            }
        }
        let chunk = stream.next().await?.ok()?;
        buffer.extend_from_slice(chunk.as_ref());
    }
}

type Socket = common::WsSocket;

/// 讀到某一種訊息為止（整體 30 秒截止時間，避免被每 2 秒 Ping 重設逾時）。
async fn until(socket: &mut Socket, kind: &str) -> Value {
    common::until_match(socket, kind, |_| true).await
}

async fn visible(socket: &mut Socket, visible: bool) {
    socket
        .send(Message::Text(
            json!({"type":"visible","visible":visible})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
}

#[tokio::test]
async fn quota_push_follows_new_sources_without_an_open_session() {
    let backend = Backend::start();
    let (mut page, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
            .await
            .unwrap();
    page.send(Message::Text(
        json!({"type":"auth", "token":backend.token})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    assert_eq!(until(&mut page, "quota").await["windows"], json!([]));

    let day = backend._home.path().join(".codex/sessions/2026/12/01");
    std::fs::create_dir_all(&day).unwrap();
    let record = day.join("rollout-sample.jsonl");
    for used in [13, 27] {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&record)
            .unwrap();
        writeln!(file, "{}", json!({"type":"event_msg", "timestamp":jiff::Timestamp::now().to_string(),
            "payload":{"type":"token_count", "rate_limits":{"primary":{"used_percent":used,"window_minutes":300}}}})).unwrap();
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let message = until(&mut page, "quota").await;
                if message["windows"].as_array().unwrap().iter().any(|w| {
                    w["agent"] == "codex" && w["usedPercent"].as_f64() == Some(used as f64)
                }) {
                    break;
                }
            }
        })
        .await
        .expect("未收到 Codex 写入事件");
    }
    let status = backend.data.path().join("statusline");
    std::fs::create_dir_all(&status).unwrap();
    let temp = status.join("new.tmp");
    std::fs::write(
        &temp,
        json!({"product":"antigravity", "at":tap_code_server::storage::now(),
        "quota":{"gemini-5h":{"remaining_fraction":0.75}}})
        .to_string(),
    )
    .unwrap();
    std::fs::rename(temp, status.join("agy.json")).unwrap();
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let message = until(&mut page, "quota").await;
            if message["windows"]
                .as_array()
                .unwrap()
                .iter()
                .any(|w| w["kind"] == "gemini-5h" && w["usedPercent"].as_f64() == Some(25.0))
            {
                break;
            }
        }
    })
    .await
    .expect("未收到 Antigravity 状态回报");
}

#[tokio::test]
async fn quota_reset_notice_fires_while_sources_are_idle() {
    let backend = Backend::start();
    let mut stream = reqwest::Client::new()
        .get(backend.api("/push/stream"))
        .bearer_auth(&backend.token)
        .header("accept", "text/event-stream")
        .send()
        .await
        .unwrap()
        .bytes_stream();
    let at = tap_code_server::storage::now();
    let status = backend.data.path().join("statusline");
    std::fs::create_dir_all(&status).unwrap();
    std::fs::write(
        status.join("one.json"),
        json!({"at":at,
        "rate_limits":{"five_hour":{"used_percentage":82,"resets_at": at / 1000 + 6}}})
        .to_string(),
    )
    .unwrap();
    let mut buffer = Vec::new();
    let titles = tokio::time::timeout(Duration::from_secs(43), async {
        let mut titles = Vec::new();
        while titles.len() < 2 {
            let notice = next_notice(&mut stream, &mut buffer).await.unwrap();
            if notice["event"] == "quota" {
                titles.push(notice["title"].clone());
            }
        }
        titles
    })
    .await
    .expect("无新写入时仍应按已知时间提醒重置");
    assert_eq!(
        titles,
        [
            "Claude Code 5 小时额度已用 82%",
            "Claude Code 5 小时额度已重置"
        ]
    );
}

/// 等到會話清單裡那一筆的提醒是這段文字（後端讀到 CLI 送出的 OSC 9 了）。
async fn noticed(backend: &Backend, id: &str, text: &str) {
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let session = backend.session(id).await;
        if session["activity"]["attention"]["message"] == text {
            return;
        }
        assert!(Instant::now() < deadline, "等候提醒超时：{session}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn channels_get_the_system_push_only_when_no_page_is_in_front() {
    let backend = Backend::start();
    let (base, mut requests) = receiver().await;
    let generic = backend
        .add(json!({"kind":"webhook","format":"json","url":format!("{base}/hook"),"name":"自己的服务"}))
        .await;
    assert_eq!(generic["name"], "自己的服务");
    assert_eq!(generic["enabled"], true);
    // Bark App 的範例網址：只留到 key 為止，名稱沒填就是 Bark。
    let bark = backend
        .add(json!({"kind":"bark","url":format!("{base}/bark/{KEY}/这里改成你自己的推送内容")}))
        .await;
    assert_eq!(bark["url"], format!("{base}/bark/{KEY}"));
    assert_eq!(bark["name"], "Bark");
    assert_eq!(bark["format"], Value::Null);
    // 停用的不送。
    let off = backend
        .add(json!({"kind":"webhook","format":"wecom","url":format!("{base}/wecom-off")}))
        .await;
    assert_eq!(off["name"], "企业微信群机器人");
    let (status, changed) = backend
        .call(
            Method::PATCH,
            &format!("/push/channels/{}", off["id"].as_str().unwrap()),
            Some(json!({"enabled":false})),
        )
        .await;
    assert_eq!(
        (status, &changed["enabled"]),
        (200, &json!(false)),
        "{changed}"
    );

    // 聽通知串流的（像 Mac 的 Tap-Code.app）：收到的跟推到裝置的系統推送是同一份。
    let mut stream = reqwest::Client::new()
        .get(backend.api("/push/stream"))
        .bearer_auth(&backend.token)
        .header("accept", "text/event-stream")
        .send()
        .await
        .unwrap()
        .bytes_stream();
    let mut buffer = Vec::new();
    // 一個頁面連上、說自己在眼前。
    let (mut page, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
            .await
            .unwrap();
    page.send(Message::Text(
        json!({"type":"auth","token":backend.token})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    until(&mut page, "sessions").await;
    visible(&mut page, true).await;

    // 終端會話：資料夾裡出現 .msg 檔時，用 OSC 9 送出裡面的字（跟 CLI 送出的提醒一樣）。
    let workspace = tempfile::tempdir().unwrap();
    let inbox = tempfile::tempdir().unwrap();
    let (status, project) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({"name":"通知","path":workspace.path().to_str().unwrap()})),
        )
        .await;
    assert_eq!(status, 201, "{project}");
    let script = format!(
        r#"while :; do for f in "{}"/*.msg; do [ -e "$f" ] || continue; printf '\033]9;%s\007' "$(cat "$f")"; rm -f "$f"; done; sleep 0.2; done"#,
        inbox.path().display()
    );
    let (status, session) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({"projectId":project["id"],"agent":"shell","args":["-c",script]})),
        )
        .await;
    assert_eq!(status, 201, "{session}");
    let id = session["id"].as_str().unwrap().to_string();

    // 頁面在眼前：讀到了提醒，等過併成一則的時間也不送。
    std::fs::write(inbox.path().join("1.msg"), "请确认部署第一步").unwrap();
    noticed(&backend, &id, "请确认部署第一步").await;
    let quiet = tokio::time::timeout(
        Duration::from_secs(4),
        next_notice(&mut stream, &mut buffer),
    )
    .await;
    assert!(quiet.is_err(), "页面在眼前时推送了：{quiet:?}");
    assert!(requests.try_recv().is_err(), "页面在眼前时发送到了通知渠道");

    // 頁面不在眼前了：下一則送到通知串流，也送到兩個啟用的渠道，內容一樣。
    visible(&mut page, false).await;
    std::fs::write(inbox.path().join("2.msg"), "请确认部署第二步").unwrap();
    let notice = tokio::time::timeout(
        Duration::from_secs(15),
        next_notice(&mut stream, &mut buffer),
    )
    .await
    .expect("等候推送超时")
    .expect("通知串流已结束");
    assert_eq!(notice["body"], "需要你确认：请确认部署第二步", "{notice}");
    assert_eq!(notice["event"], "needs_you");
    let mut got = Vec::new();
    while got.len() < 2 {
        let request = tokio::time::timeout(Duration::from_secs(15), requests.recv())
            .await
            .expect("等候通知渠道的请求超时")
            .unwrap();
        got.push(request);
    }
    got.sort_by(|a, b| a.path.cmp(&b.path));
    let (to_bark, to_hook) = (&got[0], &got[1]);
    // 點通知在 App 裡打開這個會話：網址寫這台的 backendId 與會話。
    let link = format!(
        "tapcode://session/{id}?server={}",
        backend.backend_id().await
    );
    assert_eq!(to_bark.path, format!("/bark/{KEY}"));
    assert_eq!(
        to_bark.body,
        json!({"title":notice["title"],"body":notice["body"],"group":"Tap-Code","level":"timeSensitive","url":link})
    );
    assert_eq!(to_hook.path, "/hook");
    assert_eq!(to_hook.body["source"], "tap-code");
    assert_eq!(to_hook.body["event"], "needs_you");
    assert_eq!(to_hook.body["title"], notice["title"]);
    assert_eq!(to_hook.body["body"], notice["body"]);
    assert_eq!(to_hook.body["session"]["id"], id.as_str());
    assert_eq!(to_hook.body["session"], notice["session"]);
    assert_eq!(to_hook.body["appUrl"], link.as_str());
    assert_eq!(to_hook.body["at"], notice["at"]);
    assert!(to_hook.body["time"].as_str().unwrap().ends_with('Z'));
    // 停用的那一個一則也沒收到。
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(requests.try_recv().is_err());

    // 設定頁看得到最近一次的結果。
    let channels = backend.channels().await;
    for channel in &channels[..2] {
        assert_eq!(channel["last"]["ok"], true, "{channel}");
        assert_eq!(channel["last"]["event"], "needs_you", "{channel}");
    }
    assert_eq!(channels[2]["last"], Value::Null);
    let _ = backend
        .call(
            Method::POST,
            &format!("/sessions/{id}/terminate"),
            Some(json!({})),
        )
        .await;
}

/// 額度提醒（src/quota.rs）跟系統推送一樣送到每個啟用的渠道：系統推送不看頁面在不在眼前（sw.js 每一則都顯示），
/// 渠道也一樣；內容跟通知串流同一份，沒有會話所以不帶 App 的網址。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn quota_alerts_reach_every_enabled_channel_like_the_system_push() {
    let backend = Backend::start();
    let (base, mut requests) = receiver().await;
    backend
        .add(json!({"kind":"bark","url":format!("{base}/bark/{KEY}")}))
        .await;
    backend
        .add(json!({"kind":"webhook","format":"json","url":format!("{base}/hook")}))
        .await;
    backend
        .add(json!({"kind":"webhook","format":"feishu","url":format!("{base}/feishu/0d4b0e2c")}))
        .await;
    let off = backend
        .add(json!({"kind":"webhook","format":"wecom","url":format!("{base}/wecom-off")}))
        .await;
    let (status, _) = backend
        .call(
            Method::PATCH,
            &format!("/push/channels/{}", off["id"].as_str().unwrap()),
            Some(json!({"enabled":false})),
        )
        .await;
    assert_eq!(status, 200);

    let mut stream = reqwest::Client::new()
        .get(backend.api("/push/stream"))
        .bearer_auth(&backend.token)
        .header("accept", "text/event-stream")
        .send()
        .await
        .unwrap()
        .bytes_stream();
    let mut buffer = Vec::new();
    // 一個頁面在眼前：「需要你」這類會安靜，額度提醒照樣送。
    let (mut page, _) =
        tokio_tungstenite::connect_async(format!("ws://{}/api/v1/events", backend.address))
            .await
            .unwrap();
    page.send(Message::Text(
        json!({"type":"auth","token":backend.token})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    until(&mut page, "sessions").await;
    visible(&mut page, true).await;

    // Claude Code 的 statusLine 存下的額度（每個會話一份，見 src/statusline.rs）：5 小時的額度用到 82%。
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap();
    let statusline = backend.data.path().join("statusline");
    std::fs::create_dir_all(&statusline).unwrap();
    std::fs::write(
        statusline.join("3f2b1c0d-9e8f-4a7b-8c6d-5e4f3a2b1c0d.json"),
        json!({
            "at": now.as_millis() as u64,
            "rate_limits": {"five_hour": {"used_percentage": 82, "resets_at": now.as_secs() + 2 * 3600 + 600}},
        })
        .to_string(),
    )
    .unwrap();

    // 沒有會話頁追蹤來源時，寫入也應直接喚醒額度通知。
    let notice = tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let notice = next_notice(&mut stream, &mut buffer)
                .await
                .expect("通知串流已结束");
            if notice["event"] == "quota" {
                return notice;
            }
        }
    })
    .await
    .expect("等候额度提醒超时");
    assert_eq!(
        notice["title"], "Claude Code 5 小时额度已用 82%",
        "{notice}"
    );
    assert!(
        notice["body"].as_str().unwrap().ends_with("后重置"),
        "{notice}"
    );

    // 三個啟用的渠道都收到，跟系統推送同一份；停用的沒收到。
    let mut got = Vec::new();
    while got.len() < 3 {
        let request = tokio::time::timeout(Duration::from_secs(15), requests.recv())
            .await
            .expect("等候通知渠道的请求超时")
            .unwrap();
        got.push(request);
    }
    got.sort_by(|a, b| a.path.cmp(&b.path));
    let (to_bark, to_lark, to_hook) = (&got[0], &got[1], &got[2]);
    assert_eq!(to_bark.path, format!("/bark/{KEY}"));
    assert_eq!(
        to_bark.body,
        json!({"title":notice["title"],"body":notice["body"],"group":"Tap-Code","level":"active"})
    );
    assert_eq!(to_lark.path, "/feishu/0d4b0e2c");
    assert_eq!(
        to_lark.body,
        json!({"msg_type":"text","content":{"text":format!(
            "【Tap-Code】{}\n{}",
            notice["title"].as_str().unwrap(),
            notice["body"].as_str().unwrap()
        )}})
    );
    assert_eq!(to_hook.path, "/hook");
    assert_eq!(to_hook.body["event"], "quota");
    assert_eq!(to_hook.body["title"], notice["title"]);
    assert_eq!(to_hook.body["body"], notice["body"]);
    assert_eq!(to_hook.body["session"], Value::Null);
    assert_eq!(to_hook.body["appUrl"], Value::Null);
    assert_eq!(to_hook.body["at"], notice["at"]);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(requests.try_recv().is_err(), "停用的渠道也收到了");

    // 設定頁的「最近一次发送」寫額度提醒。
    let channels = backend.channels().await;
    for channel in &channels[..3] {
        assert_eq!(channel["last"]["ok"], true, "{channel}");
        assert_eq!(channel["last"]["event"], "quota", "{channel}");
    }
    assert_eq!(channels[3]["last"], Value::Null);
}

fn sign(key: &[u8], message: &[u8]) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).unwrap();
    mac.update(message);
    STANDARD.encode(mac.finalize().into_bytes())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn each_channel_tests_with_its_own_format_and_never_logs_the_address() {
    let backend = Backend::start();
    let (base, mut requests) = receiver().await;
    let test = |id: &str| format!("/push/channels/{id}/test");
    let next = |requests: &mut UnboundedReceiver<Captured>| requests.try_recv().unwrap();

    // 釘釘（加簽）：網址多 timestamp（毫秒）與 sign，文字訊息以「【Tap-Code】」開頭。
    let ding = backend
        .add(json!({"kind":"webhook","format":"dingtalk","url":format!("{base}/robot/send?access_token=0123456789abcdef"),"secret":"SECd0b6f0c3ab8e6a2c"}))
        .await;
    assert_eq!(ding["secret"], "SECd0b6f0c3ab8e6a2c");
    let (status, result) = backend
        .call(
            Method::POST,
            &test(ding["id"].as_str().unwrap()),
            Some(json!({})),
        )
        .await;
    assert_eq!((status, &result["ok"]), (200, &json!(true)), "{result}");
    let request = next(&mut requests);
    assert_eq!(request.path, "/robot/send");
    let query: Vec<(String, String)> = url_pairs(&request.query);
    assert_eq!(query[0], ("access_token".into(), "0123456789abcdef".into()));
    let (timestamp, signature) = (&query[1].1, &query[2].1);
    assert_eq!(
        signature,
        &sign(
            b"SECd0b6f0c3ab8e6a2c",
            format!("{timestamp}\nSECd0b6f0c3ab8e6a2c").as_bytes()
        )
    );
    assert_eq!(request.body["msgtype"], "text");
    assert_eq!(
        request.body["text"]["content"],
        "【Tap-Code】Tap-Code\n测试通知：此渠道已可接收 Tap-Code 的通知"
    );

    // 飛書（簽名校驗）：內容多秒數的 timestamp 與 sign。
    let lark = backend
        .add(json!({"kind":"webhook","format":"feishu","url":format!("{base}/feishu/0d4b0e2c-1111-2222"),"secret":"hEtAa3hE5uQ0nIfp3yvLdb"}))
        .await;
    backend
        .call(
            Method::POST,
            &test(lark["id"].as_str().unwrap()),
            Some(json!({})),
        )
        .await;
    let request = next(&mut requests);
    let seconds = request.body["timestamp"].as_str().unwrap();
    assert_eq!(
        request.body["sign"],
        sign(format!("{seconds}\nhEtAa3hE5uQ0nIfp3yvLdb").as_bytes(), b"")
    );
    assert_eq!(request.body["msg_type"], "text");

    // 企業微信：文字訊息。
    let wecom = backend
        .add(json!({"kind":"webhook","format":"wecom","url":format!("{base}/wecom?key=693a91f6-7xxx")}))
        .await;
    backend
        .call(
            Method::POST,
            &test(wecom["id"].as_str().unwrap()),
            Some(json!({})),
        )
        .await;
    let request = next(&mut requests);
    assert_eq!(
        (request.path.as_str(), request.query.as_str()),
        ("/wecom", "key=693a91f6-7xxx")
    );
    assert_eq!(request.body["msgtype"], "text");

    // Bark 找不到裝置：照實寫出原因，網址裡的 key 換掉；設定頁看得到這一次的結果。
    let bad = backend
        .add(json!({"kind":"bark","url":format!("{base}/badbark/{KEY}"),"name":"旧手机"}))
        .await;
    let bad_id = bad["id"].as_str().unwrap();
    let (_, result) = backend
        .call(Method::POST, &test(bad_id), Some(json!({})))
        .await;
    assert_eq!(result["ok"], false);
    assert_eq!(result["status"], 400);
    assert_eq!(
        result["reason"],
        "HTTP 400：failed to get device token: failed to get [***] device token from database"
    );
    let listed = backend.channels().await;
    let shown = listed.iter().find(|item| item["id"] == bad_id).unwrap();
    assert_eq!(shown["last"]["ok"], false);
    assert_eq!(shown["last"]["event"], "test");
    assert_eq!(shown["last"]["reason"], result["reason"]);

    // 填錯的、不支持的照實回絕；沒有的渠道回 404。
    let (status, error) = backend
        .call(
            Method::POST,
            "/push/channels",
            Some(json!({"kind":"bark","url":""})),
        )
        .await;
    assert_eq!((status, &error["error"]), (400, &json!("请输入网址")));
    let (status, error) = backend
        .call(
            Method::POST,
            "/push/channels",
            Some(json!({"kind":"sms","url":"https://example.com"})),
        )
        .await;
    assert_eq!(
        (status, &error["error"]),
        (400, &json!("不支持此类通知渠道"))
    );
    let (status, _) = backend
        .call(
            Method::PATCH,
            "/push/channels/nope",
            Some(json!({"name":"x"})),
        )
        .await;
    assert_eq!(status, 404);
    // 改格式：沒取過名的跟著換名稱；改網址、拿掉密鑰。
    let (_, changed) = backend
        .call(
            Method::PATCH,
            &format!("/push/channels/{}", ding["id"].as_str().unwrap()),
            Some(json!({"format":"feishu","url":format!("{base}/feishu/abc"),"secret":""})),
        )
        .await;
    assert_eq!(changed["name"], "飞书群机器人");
    assert_eq!(changed["format"], "feishu");
    assert_eq!(changed["secret"], Value::Null);
    // 刪掉。
    let (status, _) = backend
        .call(Method::DELETE, &format!("/push/channels/{bad_id}"), None)
        .await;
    assert_eq!(status, 200);
    assert_eq!(backend.channels().await.len(), 3);

    // 日誌寫了失敗與渠道的名稱，不寫網址、金鑰與密鑰。
    let log = std::fs::read_to_string(backend.data.path().join("logs/tap-code.log")).unwrap();
    assert!(log.contains("通知渠道「旧手机」发送失败"), "{log}");
    for secret in [
        KEY,
        "0123456789abcdef",
        "SECd0b6f0c3ab8e6a2c",
        "hEtAa3hE5uQ0nIfp3yvLdb",
        &base,
    ] {
        assert!(!log.contains(secret), "日志里有 {secret}：{log}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bark_notifications_carry_the_public_tap_code_icon_endpoint() {
    let backend = Backend::start();
    let (base, mut requests) = receiver().await;

    // 內嵌 PNG 圖示無需登入即可由 Bark iPhone 端下載。
    let icon_resp = reqwest::Client::new()
        .get(backend.api("/icon.png"))
        .send()
        .await
        .unwrap();
    assert_eq!(icon_resp.status(), 200);
    assert_eq!(
        icon_resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok()),
        Some("image/png")
    );
    let png = icon_resp.bytes().await.unwrap();
    assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"), "应返回合法 PNG 字节");

    // 透過公開 HTTPS 反代標頭新增並測試 Bark 渠道：自動帶上 Tap-Code 圖示網址。
    let bark = backend
        .add(json!({"kind":"bark","url":format!("{base}/bark/{KEY}")}))
        .await;
    let id = bark["id"].as_str().unwrap();
    let response = reqwest::Client::new()
        .post(backend.api(&format!("/push/channels/{id}/test")))
        .bearer_auth(&backend.token)
        .header("host", "tap.example.com")
        .header("x-forwarded-proto", "https")
        .header("content-type", "application/json")
        .body("{}")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 200);
    let captured = tokio::time::timeout(Duration::from_secs(10), requests.recv())
        .await
        .expect("等候 Bark 测试通知超时")
        .unwrap();
    assert_eq!(captured.path, format!("/bark/{KEY}"));
    assert_eq!(
        captured.body["icon"],
        "https://tap.example.com/api/v1/icon.png"
    );
}

/// 照 application/x-www-form-urlencoded 解開查詢字串。
fn url_pairs(query: &str) -> Vec<(String, String)> {
    reqwest::Url::parse(&format!("http://x/?{query}"))
        .unwrap()
        .query_pairs()
        .map(|(key, value)| (key.into_owned(), value.into_owned()))
        .collect()
}
