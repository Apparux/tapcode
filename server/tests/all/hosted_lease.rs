//! 桌面網頁端租約（`/api/v1/system/hosted-web/lease`）的本機限制，以真的後端程序驗證：
//! 1. 經同機 HTTP 代理（`tailscale serve`、Nginx、Caddy）轉進來的請求帶著代理標頭，一律在升級前拒絕；
//! 2. 經純 TCP 轉發（`ssh -L`、socat）進來的遠端看起來是回環直連，但讀不到本機校驗檔，拿不出證明就掛不上；
//! 3. 本機桌面用戶端讀得到校驗檔，完成證明後才掛上，斷線即卸下。

use std::{
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tap_code_server::app_site::{lease_proof, LEASE_KEY_FILE, LEASE_PROTOCOL};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as WsMessage};

use crate::common::TestBackend;

pub(crate) type LeaseSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

pub(crate) async fn open_lease(addr: &str, token: &str) -> LeaseSocket {
    let mut req = format!("ws://{addr}/api/v1/system/hosted-web/lease")
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("authorization", format!("Bearer {token}").parse().unwrap());
    tokio_tungstenite::connect_async(req).await.unwrap().0
}

pub(crate) async fn recv_json(ws: &mut LeaseSocket) -> Value {
    loop {
        match tokio::time::timeout(Duration::from_secs(5), ws.next())
            .await
            .expect("等待租约回应超时")
        {
            Some(Ok(WsMessage::Text(text))) => return serde_json::from_str(text.as_str()).unwrap(),
            Some(Ok(WsMessage::Ping(_) | WsMessage::Pong(_))) => continue,
            other => panic!("租约连接意外结束：{other:?}"),
        }
    }
}

async fn send_json(ws: &mut LeaseSocket, value: Value) {
    ws.send(WsMessage::Text(value.to_string().into()))
        .await
        .unwrap();
}

fn nonce() -> String {
    (0..32)
        .map(|_| format!("{:02x}", rand::random::<u8>()))
        .collect()
}

/// 送 hello、收挑戰：回傳 (用戶端亂數, 挑戰)。
pub(crate) async fn hello(ws: &mut LeaseSocket) -> (String, Value) {
    let client_nonce = nonce();
    send_json(
        ws,
        json!({"type": "hello", "protocol": LEASE_PROTOCOL, "nonce": client_nonce}),
    )
    .await;
    let challenge = recv_json(ws).await;
    assert_eq!(challenge["type"], "challenge", "{challenge}");
    (client_nonce, challenge)
}

/// 本機桌面用戶端的做法：讀校驗檔、核對 server 證明、帶 client 證明送出掛載，回傳執行內核的回應。
pub(crate) async fn mount_as_local_client(
    addr: &str,
    token: &str,
    bundle: &Path,
) -> (LeaseSocket, Value) {
    let mut ws = open_lease(addr, token).await;
    let (client_nonce, challenge) = hello(&mut ws).await;
    let key = fs::read_to_string(challenge["keyFile"].as_str().unwrap()).unwrap();
    let server_nonce = challenge["nonce"].as_str().unwrap();
    assert_eq!(
        challenge["proof"].as_str().unwrap(),
        lease_proof(&key, "server", &client_nonce, server_nonce)
    );
    send_json(
        &mut ws,
        json!({
            "type": "mount",
            "proof": lease_proof(&key, "client", &client_nonce, server_nonce),
            "bundleDir": bundle.to_string_lossy(),
            "clientApiLevel": 1,
            "minCoreLevel": 1,
        }),
    )
    .await;
    let reply = recv_json(&mut ws).await;
    (ws, reply)
}

/// 桌面用戶端隨附的網頁包：`<parent>/web-bundle/app-web/…`。
pub(crate) fn desktop_bundle(parent: &Path, html: &str) -> PathBuf {
    let bundle = parent.join("web-bundle");
    fs::create_dir_all(bundle.join("app-web")).unwrap();
    fs::write(bundle.join("app-web/index.html"), html).unwrap();
    fs::write(bundle.join("app-web/flutter_bootstrap.js"), "/* boot */").unwrap();
    bundle
}

/// 純 TCP 轉發（像 `ssh -L`、socat、`tailscale serve --tcp`）：後端看到的來源是 127.0.0.1，沒有任何代理標頭。
async fn tcp_forwarder(target: String) -> (String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let task = tokio::spawn(async move {
        while let Ok((mut inbound, _)) = listener.accept().await {
            let target = target.clone();
            tokio::spawn(async move {
                if let Ok(mut outbound) = tokio::net::TcpStream::connect(&target).await {
                    let _ = tokio::io::copy_bidirectional(&mut inbound, &mut outbound).await;
                }
            });
        }
    });
    (addr, task)
}

async fn home_status(addr: &str) -> u16 {
    reqwest::get(format!("http://{addr}/"))
        .await
        .unwrap()
        .status()
        .as_u16()
}

#[tokio::test]
async fn proxied_or_forwarded_remote_clients_cannot_mount_the_web_client() {
    let backend = TestBackend::start();
    let addr = backend.address.clone();
    let token = backend.token.clone();
    let client = reqwest::Client::new();
    let work = tempfile::tempdir().unwrap();
    let bundle = desktop_bundle(work.path(), "<html>leased</html>");
    let forged = work.path().join("secrets");
    fs::create_dir_all(&forged).unwrap();
    fs::write(forged.join("index.html"), "<html>secret</html>").unwrap();
    assert_eq!(home_status(&addr).await, 503);

    // 1. 同機 HTTP 代理轉進來：帶著代理標頭，升級之前就拒絕（即使憑據有效）。
    for (name, value) in [
        ("x-forwarded-for", "100.101.102.103"),
        ("x-forwarded-proto", "https"),
        ("forwarded", "for=100.101.102.103;proto=https"),
        ("tailscale-user-login", "someone@example.com"),
        ("x-real-ip", "203.0.113.9"),
    ] {
        let denied = client
            .get(format!("http://{addr}/api/v1/system/hosted-web/lease"))
            .bearer_auth(&token)
            .header(name, value)
            .header("connection", "upgrade")
            .header("upgrade", "websocket")
            .header("sec-websocket-version", "13")
            .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
            .send()
            .await
            .unwrap();
        assert_eq!(denied.status().as_u16(), 403, "{name}");
        let body: Value = serde_json::from_slice(&denied.bytes().await.unwrap()).unwrap();
        assert_eq!(body["code"], "loopback_direct_required");
    }

    // 2. 經純 TCP 轉發進來的遠端：連得上、拿得到挑戰，但讀不到本機校驗檔。
    let (forwarded, forward_task) = tcp_forwarder(addr.clone()).await;
    // 2a. 舊版協定不給證明直接要求掛載任意目錄 → 拒絕。
    let mut ws = open_lease(&forwarded, &token).await;
    send_json(
        &mut ws,
        json!({"type": "mount", "bundleDir": forged.to_string_lossy()}),
    )
    .await;
    let reply = recv_json(&mut ws).await;
    assert_eq!(reply["code"], "local_proof_required", "{reply}");
    drop(ws);
    // 2b. 猜一個證明 → 拒絕並斷線；首頁仍是 503，任意目錄沒有被公開。
    let mut ws = open_lease(&forwarded, &token).await;
    let (_, challenge) = hello(&mut ws).await;
    assert!(challenge["keyFile"]
        .as_str()
        .unwrap()
        .ends_with(LEASE_KEY_FILE));
    send_json(
        &mut ws,
        json!({"type": "mount", "proof": "f".repeat(64), "bundleDir": bundle.to_string_lossy()}),
    )
    .await;
    let reply = recv_json(&mut ws).await;
    assert_eq!(reply["code"], "local_proof_failed", "{reply}");
    drop(ws);
    assert_eq!(home_status(&addr).await, 503);
    assert_eq!(home_status(&forwarded).await, 503);
    forward_task.abort();

    // 3. 本機桌面用戶端：讀得到校驗檔，證明正確才掛上；斷線即卸下。
    let (ws, reply) = mount_as_local_client(&addr, &token, &bundle).await;
    assert_eq!(reply["type"], "mounted", "{reply}");
    assert_eq!(reply["active"], true, "{reply}");
    let home = reqwest::get(format!("http://{addr}/")).await.unwrap();
    assert_eq!(home.status().as_u16(), 200);
    assert_eq!(home.text().await.unwrap(), "<html>leased</html>");
    drop(ws);
    let mut reverted = false;
    for _ in 0..100 {
        if home_status(&addr).await == 503 {
            reverted = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(reverted, "关闭租约连接后应恢复 503");
}
