//! 用訪問凭据添加的伺服器自動換成獨立裝置：添加時換、舊條目用到共享時換，
//! 對方不支援時照舊用訪問凭据。只使用本測試臨時資料目錄產生的憑據。
use crate::{common::TestBackend, pool_read::Lab};
use reqwest::Method;
use serde_json::{json, Value};
use std::{
    fs,
    path::Path,
    process::Command,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    time::Duration,
};
use tap_code_server::{servers::Server, storage::Store};
use tokio::time::Instant;

const WAIT: Duration = Duration::from_secs(30);

async fn call(
    client: &reqwest::Client,
    method: Method,
    url: String,
    token: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = client.request(method, url).bearer_auth(token);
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

/// B 存著的那一台（資料庫裡的 JSON）。
fn stored(b: &TestBackend, id: &str) -> Server {
    Store::open(b.data_dir())
        .unwrap()
        .servers()
        .unwrap()
        .iter()
        .filter_map(|data| serde_json::from_str::<Server>(data).ok())
        .find(|server| server.id == id)
        .unwrap()
}

fn secret(b: &TestBackend, id: &str) -> String {
    Store::open(b.data_dir())
        .unwrap()
        .server_secret(id)
        .unwrap()
        .unwrap()
}

async fn devices(client: &reqwest::Client, a: &TestBackend) -> Vec<Value> {
    let (status, list) = call(client, Method::GET, a.api("/devices"), &a.token, None).await;
    assert_eq!(status, 200, "{list}");
    list.as_array().unwrap().clone()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn access_token_becomes_an_independent_device_that_can_clone() {
    // Lab 本身已核對：B 存的憑據在 A 是裝置憑據，B 已自動登記，A 共享給 B 後 B 列得出來。
    let lab = Lab::by_token(true).await;
    assert_ne!(lab.secret, lab.a.token, "不应再保存访问凭据");
    assert_eq!(
        stored(&lab.b, &lab.server).device.as_deref(),
        Some(lab.device.as_str())
    );
    // A 的「设备与登录」多一台，與配對碼加的一樣：名稱「… 上的 Tap-Code」、Core 的 User-Agent、另一個 token。
    let (status, list) = lab.a_call(Method::GET, "/devices", None).await;
    assert_eq!(status, 200, "{list}");
    let list = list.as_array().unwrap();
    assert_eq!(list.len(), 1, "{list:?}");
    assert_eq!(list[0]["id"], lab.device.as_str());
    assert!(
        list[0]["name"]
            .as_str()
            .is_some_and(|name| name.ends_with(" 上的 Tap-Code")),
        "{list:?}"
    );
    assert!(
        list[0]["agent"]
            .as_str()
            .is_some_and(|agent| agent.starts_with("Tap-Code/")),
        "{list:?}"
    );
    assert_eq!(list[0]["tokenId"], lab.token.as_str());
    let original = Store::open(lab.a.data_dir())
        .unwrap()
        .authenticate(&lab.a.token)
        .unwrap();
    assert_ne!(original.token_id, lab.token, "应是另建的 token");

    let listing = lab.browse().await;
    assert_eq!(listing["shares"][0]["id"], lab.share.as_str(), "{listing}");
    let (status, replica) = lab
        .b_call(
            Method::POST,
            "/pool/replicas",
            Some(json!({"serverId":lab.server,"folderId":lab.share})),
        )
        .await;
    assert_eq!(status, 201, "{replica}");
    let (status, row) = lab
        .b_call(
            Method::POST,
            &format!("/pool/replicas/{}/clone", replica["id"].as_str().unwrap()),
            None,
        )
        .await;
    assert_eq!(status, 200, "{row}");
    assert_eq!(row["state"], "ready");
    let path = Path::new(replica["path"].as_str().unwrap());
    assert_eq!(fs::read(path.join("hello.txt")).unwrap(), b"v1\n");
    lab.clean_groups().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn old_token_entry_becomes_a_device_when_shares_are_first_listed() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    fs::create_dir(&home).unwrap();
    let config = |cmd: &mut Command, _: &Path| {
        cmd.env("TAP_CODE_POOL", "1")
            .env("TAP_CODE_HOLD", "0")
            .env("HOME", &home)
            .env("XDG_CONFIG_HOME", &home)
            .env("GIT_CONFIG_GLOBAL", "/dev/null");
    };
    let a = TestBackend::start_watching_with(&[root.path()], |cmd, _| {
        Lab::configure_a(cmd, root.path());
    });
    let mut b = TestBackend::start_watching_with(&[root.path()], config);
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    // 舊版本用訪問凭据加的條目：device 是空的，存的是訪問凭据。
    b.stop();
    let id = uuid::Uuid::new_v4().to_string();
    let entry = Server {
        id: id.clone(),
        name: "旧条目".into(),
        url: a.url(),
        host: None,
        version: None,
        backend_id: Some(Store::open(a.data_dir()).unwrap().backend_id().unwrap()),
        device: None,
        created_at: 1,
        disconnected: false,
        icon: None,
        os: None,
        arch: None,
        remote_name: None,
        remote_icon: None,
        kernel_pool: None,
        kernel_pool_reverse: None,
        relay_admin: None,
    };
    Store::open(b.data_dir())
        .unwrap()
        .put_server(&id, &serde_json::to_string(&entry).unwrap(), &a.token)
        .unwrap();
    b.restart_with(config);

    let (status, listing) = call(
        &client,
        Method::GET,
        b.api(&format!("/pool/servers/{id}/available")),
        &b.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{listing}");
    assert_eq!(listing["shares"], json!([]));
    let converted = stored(&b, &id);
    let device = converted.device.clone().expect("应已换成设备");
    assert_eq!(converted.name, "旧条目");
    let credential = Store::open(a.data_dir())
        .unwrap()
        .authenticate(&secret(&b, &id))
        .unwrap();
    assert!(credential.device);
    assert_eq!(credential.id, device);
    // 登記的背景工作與這次查詢同時想換：同一台只換一次。
    assert_eq!(devices(&client, &a).await.len(), 1);

    // 換好後登記照原流程補上：A 看得到 B，共享給它，B 列得出來。
    let backend = Store::open(b.data_dir()).unwrap().backend_id().unwrap();
    let end = Instant::now() + WAIT;
    loop {
        let (_, peers) = call(&client, Method::GET, a.api("/pool/peers"), &a.token, None).await;
        if peers["peers"].as_array().is_some_and(|peers| {
            peers
                .iter()
                .any(|peer| peer["backendId"] == backend.as_str() && peer["deviceValid"] == true)
        }) {
            break;
        }
        assert!(Instant::now() < end, "换成设备后未自动登记：{peers}");
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    let folder = root.path().join("source");
    fs::create_dir(&folder).unwrap();
    fs::write(folder.join("hello.txt"), "v1\n").unwrap();
    let (status, created) = call(
        &client,
        Method::POST,
        a.api("/pool/shares"),
        &a.token,
        Some(json!({"path":folder,"peers":[backend]})),
    )
    .await;
    assert_eq!(status, 200, "{created}");
    let (status, listing) = call(
        &client,
        Method::GET,
        b.api(&format!("/pool/servers/{id}/available")),
        &b.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{listing}");
    assert_eq!(listing["shares"][0]["id"], created["id"], "{listing}");
    assert_eq!(devices(&client, &a).await.len(), 1);
}

/// 不支援配對的舊執行內核：`/info`、訪問凭据清單與會話清單照常，配對接口都是 404。記下配對接口被叫了幾次。
async fn old_core(token: &'static str) -> (String, Arc<AtomicUsize>) {
    use axum::{
        http::{header, HeaderMap, StatusCode, Uri},
        response::IntoResponse,
        routing::get,
        Json, Router,
    };
    let pairings = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&pairings);
    let authorized = move |headers: &HeaderMap| {
        headers
            .get(header::AUTHORIZATION)
            .and_then(|value| value.to_str().ok())
            == Some(format!("Bearer {token}").as_str())
    };
    let info = move |headers: HeaderMap| async move {
        if !authorized(&headers) {
            return (StatusCode::UNAUTHORIZED, Json(json!({"error":"未登录"}))).into_response();
        }
        Json(json!({
            "backendId": "old-core-backend",
            "version": "0.1.0",
            "host": "old-core",
            "capabilities": {"kernelPool": true},
        }))
        .into_response()
    };
    let tokens = move |headers: HeaderMap| async move {
        if !authorized(&headers) {
            return (StatusCode::UNAUTHORIZED, Json(json!({"error":"未登录"}))).into_response();
        }
        Json(json!([{"id":"old-token","current":true,"expiresAt":null}])).into_response()
    };
    let app = Router::new()
        .route("/api/v1/info", get(info))
        .route("/api/v1/tokens", get(tokens))
        .route("/api/v1/sessions", get(|| async { Json(json!([])) }))
        .fallback(move |uri: Uri| {
            let counted = Arc::clone(&counted);
            async move {
                if uri.path().starts_with("/api/v1/pair") {
                    counted.fetch_add(1, Ordering::SeqCst);
                }
                (StatusCode::NOT_FOUND, Json(json!({"error":"未找到"})))
            }
        });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (format!("http://{address}/"), pairings)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn access_token_stays_when_the_other_side_cannot_pair() {
    const TOKEN: &str = "old-core-access-token";
    let (url, pairings) = old_core(TOKEN).await;
    let b = TestBackend::start_with(|cmd, _| {
        cmd.env("TAP_CODE_POOL", "1").env("TAP_CODE_HOLD", "0");
    });
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    // 添加本身不失敗：照舊存訪問凭据。
    let (status, added) = call(
        &client,
        Method::POST,
        b.api("/servers"),
        &b.token,
        Some(json!({"url":url,"token":TOKEN})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    assert_eq!(added["state"], "online", "{added}");
    let id = added["id"].as_str().unwrap().to_owned();
    assert_eq!(stored(&b, &id).device, None);
    assert_eq!(secret(&b, &id), TOKEN);
    let log = fs::read_to_string(b.data_dir().join("logs/tap-code.log")).unwrap();
    assert!(log.contains("未能将服务器"), "{log}");
    assert!(!log.contains(TOKEN), "日志不能包含凭据");
    assert_eq!(pairings.load(Ordering::SeqCst), 1);

    // 用到共享時照舊回 device_required，寫明對方版本太舊；剛失敗過、對方版本沒變時不再去開配對。
    for _ in 0..2 {
        let (status, refused) = call(
            &client,
            Method::GET,
            b.api(&format!("/pool/servers/{id}/available")),
            &b.token,
            None,
        )
        .await;
        assert_eq!(status, 403, "{refused}");
        assert_eq!(refused["code"], "device_required", "{refused}");
        let message = refused["error"].as_str().unwrap();
        assert!(
            message.contains("版本过旧") && message.contains("配对码"),
            "{message}"
        );
    }
    assert_eq!(pairings.load(Ordering::SeqCst), 1);
    assert_eq!(stored(&b, &id).device, None);
}

/// 在 A 建一把有期限的訪問凭据，傳回它的值與到期時間（毫秒）。
async fn limited_token(client: &reqwest::Client, a: &TestBackend, days: u32) -> (String, u64) {
    let (status, issued) = call(
        client,
        Method::POST,
        a.api("/tokens"),
        &a.token,
        Some(json!({"label":format!("{days} 天"),"validDays":days})),
    )
    .await;
    assert_eq!(status, 201, "{issued}");
    (
        issued["token"].as_str().unwrap().to_owned(),
        issued["expiresAt"].as_u64().unwrap(),
    )
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_device_never_outlives_a_limited_access_token() {
    let (a, b) = (TestBackend::start(), TestBackend::start());
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    let (token, expires) = limited_token(&client, &a, 7).await;
    let (status, added) = call(
        &client,
        Method::POST,
        b.api("/servers"),
        &b.token,
        Some(json!({"url":a.url(),"token":token})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    let id = added["id"].as_str().unwrap();
    let device = stored(&b, id).device.expect("应已换成设备");
    let list = devices(&client, &a).await;
    let issued = list
        .iter()
        .find(|item| item["id"] == device.as_str())
        .unwrap();
    // 換到的裝置掛在核准時另建的 token 底下：它有到期時間，且不晚於原本的訪問凭据（向下取整天，6 天）。
    let (status, tokens) = call(&client, Method::GET, a.api("/tokens"), &a.token, None).await;
    assert_eq!(status, 200, "{tokens}");
    let own = tokens
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["id"] == issued["tokenId"])
        .unwrap();
    let until = own["expiresAt"].as_u64().expect("应有到期时间");
    assert!(until <= expires, "{until} > {expires}");
    assert!(
        until + 2 * 24 * 60 * 60 * 1000 >= expires,
        "{until} {expires}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_access_token_expiring_within_a_day_is_not_exchanged() {
    let (a, b) = (TestBackend::start(), TestBackend::start());
    let client = reqwest::Client::builder().timeout(WAIT).build().unwrap();
    // 1 天的剛建好，剩下不到一整天。
    let (token, _) = limited_token(&client, &a, 1).await;
    let (status, added) = call(
        &client,
        Method::POST,
        b.api("/servers"),
        &b.token,
        Some(json!({"url":a.url(),"token":token})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    let id = added["id"].as_str().unwrap().to_owned();
    assert_eq!(stored(&b, &id).device, None);
    assert_eq!(secret(&b, &id), token);
    assert!(devices(&client, &a).await.is_empty(), "不应在 A 开出设备");
    let log = fs::read_to_string(b.data_dir().join("logs/tap-code.log")).unwrap();
    assert!(log.contains("访问凭据将在一天内过期"), "{log}");
    assert!(!log.contains(&token), "日志不能包含凭据");
    let (status, refused) = call(
        &client,
        Method::GET,
        b.api(&format!("/pool/servers/{id}/available")),
        &b.token,
        None,
    )
    .await;
    assert_eq!(status, 403, "{refused}");
    assert_eq!(refused["code"], "device_required", "{refused}");
    let message = refused["error"].as_str().unwrap();
    assert!(
        message.contains("访问凭据将在一天内过期") && message.contains("配对码"),
        "{message}"
    );
    assert_eq!(stored(&b, &id).device, None);
}
