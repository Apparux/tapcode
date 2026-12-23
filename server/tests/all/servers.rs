//! 連到其他伺服器（設定的「服务器」，見 src/servers.rs）：一台後端用另一台「扫码登录新设备」的配對碼連過去，
//! 請求與 WebSocket 經它轉到那台；那台撤銷了本機這台裝置後，轉過來的是 `server_unauthorized`，不是 401
//! （頁面照 401 會登出本機）。

use crate::common;

use common::TestBackend as Backend;
use futures_util::{SinkExt, StreamExt};
use reqwest::Method;
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::Message;

async fn call(
    client: &reqwest::Client,
    method: Method,
    url: &str,
    token: &str,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = client
        .request(method, url)
        .bearer_auth(token)
        .timeout(Duration::from_secs(30));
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

/// 照原樣送出路徑，傳回狀態碼：reqwest 會先把 `%2e%2e`、`..` 照網址的規則解掉再送，測不到後端怎麼擋。
fn raw_status(address: &str, path: &str, token: &str) -> u16 {
    use std::io::{Read, Write};
    let mut stream = std::net::TcpStream::connect(address).unwrap();
    write!(
        stream,
        "GET {path} HTTP/1.1\r\nHost: {address}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
    )
    .unwrap();
    let mut head = [0u8; 12];
    stream.read_exact(&mut head).unwrap();
    std::str::from_utf8(&head[9..12]).unwrap().parse().unwrap()
}

/// 從通知串流（Server-Sent Events）讀到下一則：一則一行 `data:`，冒號開頭的是保持連線的註解。
async fn next_notice<S, B, E>(stream: &mut S, buffer: &mut Vec<u8>) -> Option<Value>
where
    S: futures_util::Stream<Item = Result<B, E>> + Unpin,
    B: AsRef<[u8]>,
{
    loop {
        while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
            let line: Vec<u8> = buffer.drain(..=end).collect();
            let line = String::from_utf8_lossy(&line);
            if let Some(data) = line.trim_end().strip_prefix("data:") {
                return serde_json::from_str(data.trim()).ok();
            }
        }
        let chunk = stream.next().await?.ok()?;
        buffer.extend_from_slice(chunk.as_ref());
    }
}

type Socket = common::WsSocket;

/// 讀到某一種且符合條件的訊息為止（整體 30 秒截止時間，見 `common::until_match`）。
async fn until_match(socket: &mut Socket, kind: &str, want: impl Fn(&Value) -> bool) -> Value {
    common::until_match(socket, kind, want).await
}

/// 讀到某一種訊息為止（事件連線的訊息都是文字：登入時沒說解得開 deflate）。
async fn until(socket: &mut Socket, kind: &str) -> Value {
    until_match(socket, kind, |_| true).await
}

/// 那台開配對（「扫码登录新设备」），本機用短碼加入；傳回本機這邊的伺服器 ID、那台的配對 ID 與認領的內容。
pub(super) async fn pair(
    client: &reqwest::Client,
    local: &Backend,
    remote: &Backend,
) -> (String, String, Value) {
    pair_at(client, local, remote, &remote.url()).await
}

/// 同 [`pair`]，本機用 `url` 連那台（例如經測試裡的轉發）。
pub(super) async fn pair_at(
    client: &reqwest::Client,
    local: &Backend,
    remote: &Backend,
    url: &str,
) -> (String, String, Value) {
    let (status, opened) = call(
        client,
        Method::POST,
        &remote.api("/pairings"),
        &remote.token,
        Some(json!({"by":"测试电脑"})),
    )
    .await;
    assert_eq!(status, 200, "{opened}");
    let (status, added) = call(
        client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url":url,"code":opened["short"]})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    let pairing = opened["id"].as_str().unwrap().to_string();
    let (_, claimed) = call(
        client,
        Method::GET,
        &remote.api(&format!("/pairings/{pairing}")),
        &remote.token,
        None,
    )
    .await;
    // 兩邊畫面上的核對數字一樣。
    assert_eq!(
        claimed["claim"]["check"], added["pairing"]["check"],
        "{claimed}"
    );
    let (status, approved) = call(
        client,
        Method::POST,
        &remote.api(&format!("/pairings/{pairing}/approve")),
        &remote.token,
        Some(json!({"name":claimed["claim"]["name"],"validDays":null})),
    )
    .await;
    assert_eq!(status, 200, "{approved}");
    (added["id"].as_str().unwrap().to_string(), pairing, claimed)
}

/// 等到本機領完憑據（配對結束：成功時沒有 pairing，失敗時 pairing 寫著原因）。
pub(super) async fn settled(client: &reqwest::Client, local: &Backend, id: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let (_, server) = call(
            client,
            Method::GET,
            &local.api(&format!("/servers/{id}")),
            &local.token,
            None,
        )
        .await;
        if server.get("pairing").is_none() || !server["pairing"]["error"].is_null() {
            return server;
        }
        assert!(Instant::now() < deadline, "等候领取凭据超时：{server}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn service_management_requires_a_direct_connection() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");
    let relay = format!("/servers/{id}/api");

    let (status, info) = call(
        &client,
        Method::GET,
        &local.api(&format!("{relay}/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200);
    for flag in ["coreServiceStop", "coreServiceUninstall"] {
        assert_eq!(info["capabilities"][flag], false);
    }
    for path in ["/system/update", "/system/update/summary"] {
        let (status, direct) =
            call(&client, Method::GET, &remote.api(path), &remote.token, None).await;
        let (relayed_status, relayed) = call(
            &client,
            Method::GET,
            &local.api(&format!("{relay}{path}")),
            &local.token,
            None,
        )
        .await;
        assert_eq!(status, 200, "{direct}");
        assert_eq!(relayed_status, 200, "{relayed}");
        assert_eq!(relayed["installed"], direct["installed"]);
    }

    for (url, token, writable) in [
        (remote.api("/system/memory-guard"), &remote.token, true),
        (
            local.api(&format!("{relay}/system/memory-guard")),
            &local.token,
            false,
        ),
    ] {
        let (status, state) = call(&client, Method::GET, &url, token, None).await;
        assert_eq!(status, 200, "{state}");
        assert_eq!(state["requestedMode"], "off");
        assert_eq!(state["capabilities"]["writable"], writable);
    }

    for (method, path) in [
        (Method::GET, "/system/service/impact?action=stop"),
        (Method::POST, "/system/service/stop"),
        (Method::POST, "/system/service/uninstall"),
        (Method::GET, "/%73ystem/service/impact?action=uninstall"),
        (Method::POST, "/servers/another/api/system%5Cservice%5Cstop"),
        (
            Method::GET,
            "/system/update/client-download?platform=macos&build=1",
        ),
        (Method::POST, "/system/update/check"),
        (Method::POST, "/system/update/download"),
        (Method::POST, "/system/update/apply"),
        (Method::POST, "/system/update/rollback"),
        (Method::PUT, "/system/update/channel"),
        (Method::POST, "/system/service/restart"),
        (Method::POST, "/%73ystem/service/restart"),
        (Method::POST, "/servers/another/api/system/service/restart"),
        (Method::PATCH, "/system/memory-guard"),
        (Method::PATCH, "/system/%6demory-guard"),
        (Method::PATCH, "/servers/another/api/system/memory-guard"),
    ] {
        let (status, body) = call(
            &client,
            method,
            &local.api(&format!("{relay}{path}")),
            &local.token,
            None,
        )
        .await;
        assert_eq!(status, 403, "{path}: {body}");
        assert_eq!(body["code"], "direct_connection_required", "{path}");
    }

    // 直連進入原有維運路由。這台臨時後端未經部署腳本安裝，因此不會真的重啟。
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api("/system/service/restart"),
        &remote.token,
        None,
    )
    .await;
    assert_eq!(status, 400, "{body}");
    assert!(
        body["error"].as_str().unwrap().contains("不能从这里更新"),
        "{body}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_backend_reaches_another_through_its_pairing_code() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, claimed) = pair(&client, &local, &remote).await;
    assert!(
        claimed["claim"]["name"]
            .as_str()
            .unwrap()
            .ends_with("上的 Tap-Code"),
        "{claimed}"
    );
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");
    assert_eq!(server["url"], remote.url());

    // 請求轉過去：拿到的是那台的資訊。
    let (_, theirs) = call(
        &client,
        Method::GET,
        &remote.api("/info"),
        &remote.token,
        None,
    )
    .await;
    let (status, relayed) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{relayed}");
    assert_eq!(relayed["backendId"], theirs["backendId"]);
    // 沒有本機的憑據不轉。
    let (status, _) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &"0".repeat(64),
        None,
    )
    .await;
    assert_eq!(status, 401);
    // 跳到那台 /api/v1/ 以外的路徑不轉。
    for escape in ["%2e%2e/%2e%2e/healthz", "../../healthz"] {
        let path = format!("/api/v1/servers/{id}/api/{escape}");
        assert_eq!(
            raw_status(&local.address, &path, &local.token),
            400,
            "{path}"
        );
    }
    // 清單裡寫著已連接。
    let (_, list) = call(
        &client,
        Method::GET,
        &local.api("/servers"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(list[0]["id"], id.as_str(), "{list}");
    assert_eq!(list[0]["state"], "online", "{list}");

    // 事件連線轉過去：登入本機，收到那台的會話清單。
    let (mut events, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/servers/{id}/api/events",
        local.address
    ))
    .await
    .unwrap();
    events
        .send(Message::Text(
            json!({"type":"auth","token":local.token})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    let sessions = until(&mut events, "sessions").await;
    assert_eq!(sessions["sessions"], json!([]));
    assert_eq!(
        until(&mut events, "memory-guard-incidents").await["incidents"],
        json!([])
    );
    let guard_state = until(&mut events, "memory-guard-state").await;
    assert_eq!(guard_state["state"]["capabilities"]["writable"], false);

    // 改個名稱（聽那台通知串流的連線開著時改的）：轉來的提醒照新的名稱。
    let (status, _) = call(
        &client,
        Method::PATCH,
        &local.api(&format!("/servers/{id}")),
        &local.token,
        Some(json!({"name":"测试服务器"})),
    )
    .await;
    assert_eq!(status, 200);
    // 那台的提醒轉到本機：本機連著自己的通知串流（像 Mac App 那樣），那台發一則測試通知，本機轉過來時標題
    // 寫上是哪一台、網址換成本機頁面上看那台的。本機開始聽那台要一點時間：一直請那台發，直到轉來一則。
    let response = client
        .get(local.api("/push/stream"))
        .bearer_auth(&local.token)
        .header("accept", "text/event-stream")
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 200);
    let mut notices = response.bytes_stream();
    let mut buffer = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    let notice = loop {
        assert!(Instant::now() < deadline, "等候转来的提醒超时");
        call(
            &client,
            Method::POST,
            &remote.api("/push/test"),
            &remote.token,
            Some(json!({"local":true})),
        )
        .await;
        let next = tokio::time::timeout(
            Duration::from_millis(800),
            next_notice(&mut notices, &mut buffer),
        )
        .await;
        if let Ok(Some(notice)) = next {
            if notice["tag"]
                .as_str()
                .is_some_and(|tag| tag.starts_with(&format!("{id}:")))
            {
                break notice;
            }
        }
    };
    assert_eq!(notice["title"], "测试服务器 · Tap-Code", "{notice}");
    // 網址照那台的：會話 ID 各台不會撞，本機的頁面照它打開會話欄裡那台的會話。
    assert_eq!(notice["url"], "/", "{notice}");

    // 那台撤銷本機這台裝置：轉過來的是 server_unauthorized，不是 401。
    let (_, devices) = call(
        &client,
        Method::GET,
        &remote.api("/devices"),
        &remote.token,
        None,
    )
    .await;
    let device = devices
        .as_array()
        .unwrap()
        .iter()
        .find(|device| device["name"] == claimed["claim"]["name"])
        .unwrap_or_else(|| panic!("那台的设备清单里没有本机：{devices}"))["id"]
        .as_str()
        .unwrap()
        .to_string();
    let (status, _) = call(
        &client,
        Method::DELETE,
        &remote.api(&format!("/devices/{device}")),
        &remote.token,
        None,
    )
    .await;
    assert_eq!(status, 200);
    let (status, body) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/sessions")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 502, "{body}");
    assert_eq!(body["code"], "server_unauthorized", "{body}");
    // 事件連線也是（那台每 2 秒檢查一次憑據還在不在）。
    let error = until(&mut events, "error").await;
    assert_eq!(error["code"], "server_unauthorized", "{error}");
    // 本機的憑據照樣能用。
    let (status, _) = call(
        &client,
        Method::GET,
        &local.api("/info"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200);

    // 移除之後清單是空的。
    let (status, _) = call(
        &client,
        Method::DELETE,
        &local.api(&format!("/servers/{id}")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 204);
    let (_, list) = call(
        &client,
        Method::GET,
        &local.api("/servers"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(list, json!([]));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_backend_does_not_add_itself() {
    let local = Backend::start();
    let client = reqwest::Client::new();
    let (id, _, claimed) = pair(&client, &local, &local).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["pairing"]["error"], "这是本机，无需添加", "{server}");
    // 領到的那台裝置撤銷了，「设备与登录」裡不留。
    let (_, devices) = call(
        &client,
        Method::GET,
        &local.api("/devices"),
        &local.token,
        None,
    )
    .await;
    assert!(
        !devices
            .as_array()
            .unwrap()
            .iter()
            .any(|device| device["name"] == claimed["claim"]["name"]),
        "{devices}"
    );
    // 取消之後清單是空的。
    let (status, _) = call(
        &client,
        Method::DELETE,
        &local.api(&format!("/servers/{id}/pairing")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 204);
    let (_, list) = call(
        &client,
        Method::GET,
        &local.api("/servers"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(list, json!([]));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn two_backends_connected_both_ways_do_not_echo_notices() {
    let (one, two) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    // 互連：一連二、二連一（例如 Mac 的連 Linux 的，Linux 的也連 Mac 的）。
    let (two_on_one, _, _) = pair(&client, &one, &two).await;
    let (one_on_two, _, _) = pair(&client, &two, &one).await;
    assert_eq!(settled(&client, &one, &two_on_one).await["state"], "online");
    assert_eq!(settled(&client, &two, &one_on_two).await["state"], "online");
    // 兩邊各有一個聽通知串流的（像 Mac App）。
    let open = |backend: &Backend| {
        let request = client
            .get(backend.api("/push/stream"))
            .bearer_auth(&backend.token)
            .header("accept", "text/event-stream");
        async move { request.send().await.unwrap().bytes_stream() }
    };
    let (mut on_one, mut on_two) = (open(&one).await, open(&two).await);
    let (mut one_buffer, mut two_buffer) = (Vec::new(), Vec::new());
    // 二發測試通知，直到一轉來一則。
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        assert!(Instant::now() < deadline, "等候转来的提醒超时");
        call(
            &client,
            Method::POST,
            &two.api("/push/test"),
            &two.token,
            Some(json!({"local":true})),
        )
        .await;
        let next = tokio::time::timeout(
            Duration::from_millis(800),
            next_notice(&mut on_one, &mut one_buffer),
        )
        .await;
        if let Ok(Some(notice)) = next {
            if notice["tag"]
                .as_str()
                .is_some_and(|tag| tag.starts_with(&format!("{two_on_one}:")))
            {
                assert_eq!(notice["relayed"], true, "{notice}");
                break;
            }
        }
    }
    // 再收兩秒：二收不到一轉回來的，一收到的標題只有一層名稱（沒有轉來轉去）。
    let until = Instant::now() + Duration::from_secs(2);
    while let Ok(Some(notice)) = tokio::time::timeout(
        until.saturating_duration_since(Instant::now()),
        next_notice(&mut on_two, &mut two_buffer),
    )
    .await
    {
        // 二只會收到自己的測試通知：標題沒有任何一台的名稱。
        let title = notice["title"].as_str().unwrap_or_default();
        assert!(
            notice["relayed"] != true && !title.contains(" · "),
            "二收到了转回来的提醒：{notice}"
        );
    }
    while let Ok(Some(notice)) = tokio::time::timeout(
        Duration::from_millis(300),
        next_notice(&mut on_one, &mut one_buffer),
    )
    .await
    {
        let title = notice["title"].as_str().unwrap_or_default();
        assert_eq!(title.matches(" · ").count(), 1, "转了不止一次：{notice}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_server_can_be_disconnected_and_connected_again() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");

    let (mut opened, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/servers/{id}/api/events",
        local.address
    ))
    .await
    .unwrap();
    opened
        .send(Message::Text(
            json!({"type":"auth","token":local.token})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    until(&mut opened, "sessions").await;

    // 主動斷開：清單寫已斷開，轉發與 WebSocket 都回 server_disconnected（不是 401，頁面不登出本機）。
    let (status, changed) = call(
        &client,
        Method::PUT,
        &local.api(&format!("/servers/{id}/connection")),
        &local.token,
        Some(json!({"connected":false})),
    )
    .await;
    assert_eq!(status, 200, "{changed}");
    assert_eq!(changed["state"], "disconnected", "{changed}");
    // 本機上另一個頁面斷開時，既有中轉也必須收到狀態並關閉，不等下一次重連。
    let error = until(&mut opened, "error").await;
    assert_eq!(error["code"], "server_disconnected", "{error}");
    let (_, list) = call(
        &client,
        Method::GET,
        &local.api("/servers"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(list[0]["state"], "disconnected", "{list}");
    let (status, refused) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 503, "{refused}");
    assert_eq!(refused["code"], "server_disconnected", "{refused}");
    let (mut events, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/servers/{id}/api/events",
        local.address
    ))
    .await
    .unwrap();
    events
        .send(Message::Text(
            json!({"type":"auth","token":local.token})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    let error = until(&mut events, "error").await;
    assert_eq!(error["code"], "server_disconnected", "{error}");

    // 再連上：不必重新配對，轉發照常。
    let (status, changed) = call(
        &client,
        Method::PUT,
        &local.api(&format!("/servers/{id}/connection")),
        &local.token,
        Some(json!({"connected":true})),
    )
    .await;
    assert_eq!(status, 200, "{changed}");
    assert_eq!(changed["state"], "online", "{changed}");
    let (status, info) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{info}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_server_brings_its_own_name_icon_and_system() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    // 那台給自己取了名稱與圖示：/info 照它回，連過去時當預設的名稱。
    let (status, identity) = call(
        &client,
        Method::PUT,
        &remote.api("/system/identity"),
        &remote.token,
        Some(json!({"name":" Mac 测试机 ","icon":"laptop"})),
    )
    .await;
    assert_eq!(status, 200, "{identity}");
    assert_eq!(identity, json!({"name":"Mac 测试机","icon":"laptop"}));
    let (_, info) = call(
        &client,
        Method::GET,
        &remote.api("/info"),
        &remote.token,
        None,
    )
    .await;
    assert_eq!(info["name"], "Mac 测试机", "{info}");
    assert_eq!(info["system"]["os"], std::env::consts::OS, "{info}");
    let (status, refused) = call(
        &client,
        Method::PUT,
        &remote.api("/system/identity"),
        &remote.token,
        Some(json!({"icon":"rocket"})),
    )
    .await;
    assert_eq!(status, 400, "{refused}");

    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["name"], "Mac 测试机", "{server}");
    assert_eq!(server["remoteName"], "Mac 测试机", "{server}");
    assert_eq!(server["remoteIcon"], "laptop", "{server}");
    assert_eq!(server["os"], std::env::consts::OS, "{server}");
    assert_eq!(server["arch"], std::env::consts::ARCH, "{server}");
    assert!(server["icon"].is_null(), "{server}");

    // 本機給它選圖示、改回預設；不認得的圖示不收。
    let path = local.api(&format!("/servers/{id}"));
    let (status, changed) = call(
        &client,
        Method::PATCH,
        &path,
        &local.token,
        Some(json!({"icon":"cloud"})),
    )
    .await;
    assert_eq!(status, 200, "{changed}");
    assert_eq!(changed["icon"], "cloud", "{changed}");
    assert_eq!(changed["name"], "Mac 测试机", "{changed}");
    let (_, changed) = call(
        &client,
        Method::PATCH,
        &path,
        &local.token,
        Some(json!({"icon":null})),
    )
    .await;
    assert!(changed["icon"].is_null(), "{changed}");
    let (status, _) = call(
        &client,
        Method::PATCH,
        &path,
        &local.token,
        Some(json!({"icon":"rocket"})),
    )
    .await;
    assert_eq!(status, 400);
}

/// 經本機轉到那台、開一頁 HTML 檔的標注預覽（`bridge: true`，另外帶上 `headers`），再經本機讀回那一頁（照頁面的
/// previewUrl 換成轉過去的網址）；傳回開預覽的狀態碼與網頁的內容（開不成時是回應）。
async fn relayed_page(
    client: &reqwest::Client,
    local: &Backend,
    id: &str,
    session: &str,
    headers: &[(&str, &str)],
) -> (u16, String) {
    let mut request = client
        .post(local.api(&format!("/servers/{id}/api/sessions/{session}/preview")))
        .bearer_auth(&local.token)
        .header("content-type", "application/json")
        .body(json!({"path":"page.html","bridge":true}).to_string());
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    let response = request.send().await.unwrap();
    let status = response.status().as_u16();
    let bytes = response.bytes().await.unwrap();
    if status != 200 {
        return (status, String::from_utf8_lossy(&bytes).into_owned());
    }
    let created: Value = serde_json::from_slice(&bytes).unwrap();
    let rest = created["url"]
        .as_str()
        .and_then(|url| url.strip_prefix("/api/v1/"))
        .unwrap_or_else(|| panic!("预览网址不对：{created}"));
    let page = client
        .get(local.api(&format!("/servers/{id}/api/{rest}")))
        .send()
        .await
        .unwrap();
    (status, page.text().await.unwrap())
}

/// 照原樣送一個 HTTP/1.1 的 GET（`head` 是請求列後面的標頭，可以自己給 Host），讀到連線結束；傳回狀態碼、標頭與內容。
async fn raw_request(address: &str, path: &str, head: &str) -> (u16, String, String) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    stream
        .write_all(format!("GET {path} HTTP/1.1\r\n{head}Connection: close\r\n\r\n").as_bytes())
        .await
        .unwrap();
    let mut raw = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut raw))
        .await
        .expect("等候回应超时")
        .unwrap();
    let raw = String::from_utf8_lossy(&raw).into_owned();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
    let status = head
        .split(' ')
        .nth(1)
        .and_then(|code| code.parse().ok())
        .unwrap_or(0);
    (status, head.to_string(), body.to_string())
}

/// 假的開發伺服器：每個請求都回同一頁 HTML（標注腳本加在它的 `<head>` 後面）；傳回它聽的連接埠。
async fn fake_dev_server(page: &'static str) -> u16 {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut request = Vec::new();
                let mut chunk = [0u8; 1024];
                while !request.windows(4).any(|window| window == b"\r\n\r\n") {
                    match stream.read(&mut chunk).await {
                        Ok(0) | Err(_) => return,
                        Ok(read) => request.extend_from_slice(&chunk[..read]),
                    }
                }
                let reply = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{page}",
                    page.len()
                );
                let _ = stream.write_all(reply.as_bytes()).await;
            });
        }
    });
    port
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn annotations_through_another_server_talk_to_the_page_that_opened_them() {
    // 經「服务器」打開那台會話的 HTML 檔標注與開發伺服器預覽的標注：頁面的 Origin 是本機的，不帶過去（那台的
    // 來源檢查只收它自己的），本機驗證過之後寫在 x-tap-code-origin，那台的標注腳本照它只跟本機的頁面說話。
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");

    // 那台的專案裡有一頁網頁；開一個馬上結束的終端會話（預覽照會話找專案目錄）。
    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    std::fs::write(
        workspace.path().join("page.html"),
        "<!doctype html><html><head><title>周报</title></head><p>本周进展</p></html>",
    )
    .unwrap();
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"标注","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = call(
        &client,
        Method::POST,
        &remote.api("/sessions"),
        &remote.token,
        Some(json!({"projectId":project["id"],"agent":"shell","args":["-c","true"]})),
    )
    .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_string();

    // 本機的頁面（網頁端、Flutter 網頁版由瀏覽器帶 Origin，原生 App 自己帶）經本機打開：那台的網頁只跟它說話。
    let page = format!("http://{}", local.address);
    let parent = format!("data-tap-parent=\"{page}\"");
    let (status, body) = relayed_page(&client, &local, &id, &session, &[("origin", &page)]).await;
    assert_eq!(status, 200, "{body}");
    assert!(body.contains(&parent), "{body}");
    assert!(body.contains("<p>本周进展</p>"), "{body}");
    // 本機不允許的來源：本機就擋下，不轉過去。
    let (status, body) = relayed_page(
        &client,
        &local,
        &id,
        &session,
        &[("origin", "https://other.example")],
    )
    .await;
    assert_eq!(status, 403, "{body}");
    // 頁面自己帶的 x-tap-code-origin 不轉：沒有 Origin 時那台看不出是誰打開的，不加標注腳本。
    let (status, body) = relayed_page(
        &client,
        &local,
        &id,
        &session,
        &[("x-tap-code-origin", "https://other.example")],
    )
    .await;
    assert_eq!(status, 200, "{body}");
    assert!(!body.contains("data-tap-parent"), "{body}");
    // 兩個都帶的照本機驗證過的 Origin。
    let (_, body) = relayed_page(
        &client,
        &local,
        &id,
        &session,
        &[
            ("origin", &page),
            ("x-tap-code-origin", "https://other.example"),
        ],
    )
    .await;
    assert!(body.contains(&parent), "{body}");
    assert!(!body.contains("other.example"), "{body}");
    // 那台不認得的憑據帶著那個標頭也開不了預覽。
    let refused = client
        .post(remote.api(&format!("/sessions/{session}/preview")))
        .bearer_auth("0".repeat(64))
        .header("content-type", "application/json")
        .header("x-tap-code-origin", "https://other.example")
        .body(json!({"path":"page.html","bridge":true}).to_string())
        .send()
        .await
        .unwrap();
    assert_eq!(refused.status(), 401);

    // 開發伺服器預覽的標注：以前那台看不到 Origin，開不了（「这个网址不能开预览」）。照頁面那樣經本機換票，再照
    // iframe 載入預覽（假的開發伺服器）：那台加上的標注腳本也只跟本機的頁面說話。
    let port = fake_dev_server(
        "<!doctype html><html><head><title>dev</title></head><p>开发服务器</p></html>",
    )
    .await;
    let open = |origin: Option<&str>| {
        let mut request = client
            .post(local.api(&format!("/servers/{id}/api/ports/{port}/open")))
            .bearer_auth(&local.token)
            .header("content-type", "application/json")
            .body(json!({"path":"/","bridge":true}).to_string());
        if let Some(origin) = origin {
            request = request.header("origin", origin);
        }
        request.send()
    };
    let response = open(None).await.unwrap();
    assert_eq!(response.status(), 400, "没有页面的来源时照旧不开");
    let response = open(Some(&page)).await.unwrap();
    assert_eq!(response.status(), 200);
    let opened: Value = serde_json::from_slice(&response.bytes().await.unwrap()).unwrap();
    let url = opened["url"].as_str().unwrap().to_string();
    let host = format!(
        "p{port}.localhost:{}",
        remote.address.rsplit(':').next().unwrap()
    );
    let enter = url
        .strip_prefix(&format!("http://{host}"))
        .unwrap_or_else(|| panic!("预览网址不对：{url}"));
    let (status, head, _) = raw_request(
        &remote.address,
        enter,
        &format!("Host: {host}\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\n"),
    )
    .await;
    assert_eq!(status, 200, "{head}");
    let cookie = head
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("set-cookie")
                .then(|| value.trim().split(';').next().unwrap().to_string())
        })
        .unwrap_or_else(|| panic!("没有 cookie：{head}"));
    let (status, head, body) = raw_request(
        &remote.address,
        "/",
        &format!("Host: {host}\r\nCookie: {cookie}\r\nSec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\n"),
    )
    .await;
    assert_eq!(status, 200, "{head}\n{body}");
    assert!(body.contains(&parent), "{body}");
    assert!(body.contains("<p>开发服务器</p>"), "{body}");
}

/// 經本機轉到那台的會話串流（頁面那樣用本機的憑據登入），登入訊息另帶 `page` 與 `client`。
async fn relayed_stream(
    local: &Backend,
    id: &str,
    session: &str,
    token: &str,
    page: &str,
) -> Socket {
    let (mut socket, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/servers/{id}/api/sessions/{session}/stream",
        local.address
    ))
    .await
    .unwrap();
    socket
        .send(Message::Text(
            json!({"type":"auth","token":token,"after":0,"client":"手机","page":page,"ownerKey":"same-installation-key"})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    socket
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_same_page_takes_its_input_back_through_another_server() {
    // 經「服务器」打開那台的會話：登入識別碼由中轉依本機憑據區隔，網路斷掉之後同一頁經本機重新連上，那台照
    // `page` 認出同一頁（那台記到的憑據都是本機後端的），把輸入權交給新的連線、斷開舊的；舊的那一條轉送跟著關掉。
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");
    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"输入权","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = call(
        &client,
        Method::POST,
        &remote.api("/sessions"),
        &remote.token,
        Some(json!({"projectId":project["id"],"agent":"shell","args":["-c","cat"]})),
    )
    .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_string();
    let page = "5d0b7c3e-1a2f-4e6d-9c8b-7a6f5e4d3c2b";

    let mut first = relayed_stream(&local, &id, &session, &local.token, page).await;
    let first_id = until(&mut first, "attached").await["attachmentId"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(until(&mut first, "control").await["mine"], false);
    first
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    assert_eq!(until(&mut first, "control").await["mine"], true);

    // 網路斷掉：這一頭的連線不關、不再讀。同一頁重新連上，不送 acquire：接上那一刻就是這一條的。
    let mut second = relayed_stream(&local, &id, &session, &local.token, page).await;
    let second_id = until(&mut second, "attached").await["attachmentId"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(first_id, second_id);
    let control = until(&mut second, "control").await;
    assert_eq!(control["mine"], true, "{control}");
    // 那台的「设备」只有新的這一條，照登入訊息寫是什麼（client 也原樣轉過去）。
    let devices = until(&mut second, "devices").await;
    let items = devices["items"].as_array().unwrap();
    assert_eq!(items.len(), 1, "{devices}");
    assert_eq!(items[0]["id"], second_id.as_str(), "{devices}");
    assert_eq!(items[0]["client"], "手机", "{devices}");
    assert_eq!(items[0]["controlling"], true, "{devices}");
    // 舊的那一條：那台斷開它，本機的轉送跟著關掉。
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let closed = loop {
        match tokio::time::timeout_at(deadline, first.next()).await {
            Err(_) => break false,
            Ok(None | Some(Err(_)) | Some(Ok(Message::Close(_)))) => break true,
            Ok(Some(Ok(_))) => {}
        }
    };
    assert!(closed, "旧的连接没有被断开");
    let (status, issued) = call(
        &client,
        Method::POST,
        &local.api("/tokens"),
        &local.token,
        Some(json!({"label":"同名页面的其他凭据"})),
    )
    .await;
    assert_eq!(status, 201);
    let token = issued["token"].as_str().unwrap();
    let mut other = relayed_stream(&local, &id, &session, token, page).await;
    let control = until(&mut other, "control").await;
    assert_eq!(control["mine"], false);
    assert_eq!(control["occupied"], true);
    drop(second);
    control_until(&mut other, |control| control["reserved"] == true).await;
    other
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    let denied = until(&mut other, "control").await;
    assert_eq!(denied["mine"], false);
    assert_eq!(denied["reserved"], true);
    let mut cold = relayed_stream(&local, &id, &session, &local.token, "new-page").await;
    assert_eq!(until(&mut cold, "control").await["mine"], true);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn add_and_reconnect_server_with_access_token() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let remote_url = format!("http://{}", remote.address);

    // 無效憑據直接拒絕，不寫入資料庫。
    let (status, bad) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url": &remote_url, "token": "not-a-valid-token"})),
    )
    .await;
    assert_eq!(status, 400, "{bad}");
    assert!(
        bad["error"].as_str().unwrap_or("").contains("访问凭据无效"),
        "{bad}"
    );

    // 禁止將本機加為遠端伺服器。
    let (status, self_err) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url": format!("http://{}", local.address), "token": &local.token})),
    )
    .await;
    assert_eq!(status, 400, "{self_err}");
    assert!(
        self_err["error"]
            .as_str()
            .unwrap_or("")
            .contains("这是本机"),
        "{self_err}"
    );

    // 使用目標伺服器產生的訪問憑據直接完成連線，不需要配對碼。
    let (status, added) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url": &remote_url, "token": &remote.token})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    assert_eq!(added["state"], "online", "{added}");
    assert!(added.get("pairing").is_none() || added["pairing"].is_null());
    let id = added["id"].as_str().unwrap().to_string();

    // 中轉請求可直接透過這把訪問憑據存取目標伺服器。
    let (status, info) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{info}");
    // 訪問憑據換成了那台另發的獨立裝置（見 servers/device.rs）：那台的裝置清單多一台。
    let devices = |client: &reqwest::Client| {
        let (client, api, token) = (client.clone(), remote.api("/devices"), remote.token.clone());
        async move {
            let (status, list) = call(&client, Method::GET, &api, &token, None).await;
            assert_eq!(status, 200, "{list}");
            list.as_array().unwrap().clone()
        }
    };
    let first = devices(&client).await;
    assert_eq!(first.len(), 1, "{first:?}");

    // 重複新增同一台伺服器會被拒絕。
    let (status, dup) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url": &remote_url, "token": &remote.token})),
    )
    .await;
    assert_eq!(status, 400, "{dup}");
    assert!(
        dup["error"]
            .as_str()
            .unwrap_or("")
            .contains("已添加该服务器"),
        "{dup}"
    );

    // 在遠端另建新憑據並用新憑據重新連接，原名稱與 ID 保持不變。
    let (status, issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label": "中转续期"})),
    )
    .await;
    assert_eq!(status, 201, "{issued}");
    let next_token = issued["token"].as_str().unwrap();
    let (status, reconnected) = call(
        &client,
        Method::POST,
        &local.api(&format!("/servers/{id}/reconnect")),
        &local.token,
        Some(json!({"token": next_token})),
    )
    .await;
    assert_eq!(status, 200, "{reconnected}");
    assert_eq!(reconnected["id"], id.as_str(), "{reconnected}");
    assert_eq!(reconnected["state"], "online", "{reconnected}");

    let (status, info2) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{info2}");
    // 重新連接撤銷原本那台裝置，換成新的一台。
    let second = devices(&client).await;
    assert_eq!(second.len(), 1, "{second:?}");
    assert_ne!(second[0]["id"], first[0]["id"]);
}

/// 直接連到那台的會話串流（直連的 Mac App 那樣），登入訊息帶 `page`、`ownerKey` 與 `client`。
// 只給假 CLI 是 /bin/sh 腳本的測試用（Windows 沒有）。
#[cfg(unix)]
async fn direct_stream(remote: &Backend, session: &str, page: &str, owner: &str) -> Socket {
    let (mut socket, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{session}/stream",
        remote.address
    ))
    .await
    .unwrap();
    socket
        .send(Message::Text(
            json!({"type":"auth","token":remote.token,"after":0,"client":"Mac 应用","page":page,"ownerKey":owner})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    socket
}

/// 讀到符合條件的那一則輸入權為止（接上、申請、接管各送一則，中間可能夾著別的）。
async fn control_until(socket: &mut Socket, want: impl Fn(&Value) -> bool) -> Value {
    until_match(socket, "control", want).await
}

// 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn direct_and_relayed_pages_share_input_control_and_devices() {
    // 情境：手機經 Linux 伺服器（本機這台）中轉到 Mac 上的執行內核（那台），Mac App 直連那台。兩頁在那台是兩個
    // 獨立的連線：「设备」各寫各的（經中轉的寫原裝置名稱與經哪台中轉）；輸入權移轉時兩頁都收到，沒握著的那頁經終端
    // WebSocket、待發送佇列（HTTP）都送不進 CLI，經中轉的請求照中轉帶的原裝置識別核對。
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, claimed) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");

    // 那台用假的 Claude Code（待發送佇列只給看得出忙閒的 CLI）。
    let tools = tempfile::tempdir().unwrap();
    remote.watch_dir(tools.path());
    let cli = tools.path().join("fake-claude");
    std::fs::write(
        &cli,
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 2.1.152; exit 0; fi\nexec cat > /dev/null\n",
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (status, set) = call(
        &client,
        Method::PUT,
        &remote.api("/agents/claude"),
        &remote.token,
        Some(json!({"executable": cli.to_str().unwrap()})),
    )
    .await;
    assert!(status < 300, "{status} {set}");
    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"中转输入权","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = call(
        &client,
        Method::POST,
        &remote.api("/sessions"),
        &remote.token,
        Some(json!({"projectId":project["id"],"agent":"claude"})),
    )
    .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_string();
    let queue_direct = remote.api(&format!("/sessions/{session}/queue"));
    let queue_relayed = local.api(&format!("/servers/{id}/api/sessions/{session}/queue"));

    // Mac 直連、先拿到輸入權。
    let mut mac = direct_stream(&remote, &session, "mac-page", "mac-owner").await;
    let mac_id = until(&mut mac, "attached").await["attachmentId"]
        .as_str()
        .unwrap()
        .to_string();
    mac.send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut mac, |control| control["mine"] == true).await;

    // 手機經本機打開同一個會話：輸入權在 Mac。
    let page = "6e1c8d4f-2b3a-4f5e-8d7c-1b2a3c4d5e6f";
    let mut phone = relayed_stream(&local, &id, &session, &local.token, page).await;
    let phone_id = until(&mut phone, "attached").await["attachmentId"]
        .as_str()
        .unwrap()
        .to_string();
    let control = control_until(&mut phone, |_| true).await;
    assert_eq!(control["mine"], false, "{control}");
    assert_eq!(control["occupied"], true, "{control}");

    // 「设备」：兩台，經中轉的那台寫本機這邊的名稱與經哪台中轉，台數照原裝置分開。
    let devices = until_match(&mut phone, "devices", |devices| {
        devices["items"].as_array().unwrap().len() == 2
    })
    .await;
    let items = devices["items"].as_array().unwrap();
    let item = |id: &str| items.iter().find(|item| item["id"] == id).unwrap().clone();
    let (mac_item, phone_item) = (item(&mac_id), item(&phone_id));
    assert!(mac_item.get("via").is_none(), "{devices}");
    assert_eq!(mac_item["controlling"], true, "{devices}");
    assert_eq!(phone_item["via"], claimed["claim"]["name"], "{devices}");
    assert_eq!(phone_item["client"], "手机", "{devices}");
    assert_ne!(phone_item["name"], phone_item["via"], "{devices}");
    assert_ne!(phone_item["device"], mac_item["device"], "{devices}");
    assert!(
        phone_item["device"].as_str().unwrap().contains(':'),
        "{devices}"
    );

    // Mac 握著：Mac 排得進待發送佇列，經中轉的手機排不進。
    let (status, body) = call(
        &client,
        Method::POST,
        &queue_direct,
        &remote.token,
        Some(json!({"text":"Mac 排的","page":"mac-page","ownerKey":"mac-owner"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    let (status, body) = call(
        &client,
        Method::POST,
        &queue_relayed,
        &local.token,
        Some(json!({"text":"手机抢着排的","page":page,"ownerKey":"same-installation-key"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    // 手機接管：兩頁都收到，Mac 那頁是「別台在用」。
    phone
        .send(Message::Text(json!({"type":"takeover"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut phone, |control| control["mine"] == true).await;
    let control = control_until(&mut mac, |control| control["mine"] == false).await;
    assert_eq!(control["occupied"], true, "{control}");

    // Mac 經終端 WebSocket 送不進去。
    mac.send(Message::Text(
        json!({"type":"submit","id":1,"text":"Mac 抢着打的","enter":true})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    let error = until(&mut mac, "error").await;
    assert_eq!(error["code"], "not_controller", "{error}");
    // 待發送佇列也排不進：帶頁面識別碼的照頁面核對，更新前的用戶端（沒帶）照裝置核對。
    for body in [
        json!({"text":"Mac 抢着排的","page":"mac-page","ownerKey":"mac-owner"}),
        json!({"text":"旧版 Mac 抢着排的"}),
    ] {
        let (status, reply) = call(
            &client,
            Method::POST,
            &queue_direct,
            &remote.token,
            Some(body),
        )
        .await;
        assert_eq!(status, 409, "{reply}");
        assert_eq!(reply["code"], "input_control_required", "{reply}");
    }
    // 經中轉的手機排得進：帶識別碼的（中轉換成和串流一樣的範圍），沒帶的照中轉帶的原裝置識別。
    for body in [
        json!({"text":"手机排的","page":page,"ownerKey":"same-installation-key"}),
        json!({"text":"旧版手机排的"}),
    ] {
        let (status, reply) = call(
            &client,
            Method::POST,
            &queue_relayed,
            &local.token,
            Some(body),
        )
        .await;
        assert_eq!(status, 200, "{reply}");
    }
    // 經同一台中轉的另一台裝置（本機另一把憑據）不是握著的那一台。
    let (status, issued) = call(
        &client,
        Method::POST,
        &local.api("/tokens"),
        &local.token,
        Some(json!({"label":"经同一台中转的另一台"})),
    )
    .await;
    assert_eq!(status, 201, "{issued}");
    let (status, reply) = call(
        &client,
        Method::POST,
        &queue_relayed,
        issued["token"].as_str().unwrap(),
        Some(json!({"text":"另一台抢着排的"})),
    )
    .await;
    assert_eq!(status, 409, "{reply}");

    // 排進去的只有握著輸入權的那兩次（Mac 一則、手機兩則）。
    let (_, sessions) = call(
        &client,
        Method::GET,
        &remote.api("/sessions"),
        &remote.token,
        None,
    )
    .await;
    let queued: Vec<String> = sessions
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["id"] == session.as_str())
        .unwrap()["queue"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["text"].as_str().unwrap().to_string())
        .collect();
    assert!(
        queued.iter().all(|text| !text.contains("抢着")),
        "{queued:?}"
    );
    let _ = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{session}/terminate")),
        &remote.token,
        Some(json!({})),
    )
    .await;
}

/// 帶自訂標頭與原始內容的 HTTP 呼叫（測試偽造標頭、空內容與非 JSON Content-Type）。
// 只給假 CLI 是 /bin/sh 腳本的測試用（Windows 沒有）。
#[cfg(unix)]
async fn raw_http(
    client: &reqwest::Client,
    method: Method,
    url: &str,
    token: &str,
    headers: &[(&str, &str)],
    body: Option<&str>,
) -> (u16, String) {
    let mut request = client
        .request(method, url)
        .bearer_auth(token)
        .timeout(Duration::from_secs(30));
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    if let Some(body) = body {
        request = request.body(body.to_string());
    }
    let response = request.send().await.unwrap();
    let status = response.status().as_u16();
    (status, response.text().await.unwrap_or_default())
}

// 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn queue_mutations_trust_forgery_and_reservation_enforce_input_control() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    settled(&client, &local, &id).await;

    let tools = tempfile::tempdir().unwrap();
    remote.watch_dir(tools.path());
    let cli = tools.path().join("fake-claude");
    std::fs::write(
        &cli,
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 2.1.152; exit 0; fi\nexec cat > /dev/null\n",
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (status, set) = call(
        &client,
        Method::PUT,
        &remote.api("/agents/claude"),
        &remote.token,
        Some(json!({"executable": cli.to_str().unwrap()})),
    )
    .await;
    assert!(status < 300, "{status} {set}");
    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"队列与信任权限","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = call(
        &client,
        Method::POST,
        &remote.api("/sessions"),
        &remote.token,
        Some(json!({"projectId":project["id"],"agent":"claude"})),
    )
    .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_string();
    let q_direct = remote.api(&format!("/sessions/{session}/queue"));
    let q_relayed = local.api(&format!("/servers/{id}/api/sessions/{session}/queue"));
    let json_type = ("content-type", "application/json");

    // 1. 手機經中轉取得輸入權。
    let page = "7f2c8d4f-2b3a-4f5e-8d7c-1b2a3c4d5e70";
    let mut phone = relayed_stream(&local, &id, &session, &local.token, page).await;
    until(&mut phone, "attached").await;
    phone
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut phone, |control| control["mine"] == true).await;

    // 2. 直連的 Mac 頁登入時自帶 `relay` 欄位：目標伺服器不應採信（無 via、名稱不被改寫）。
    let (mut mac, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{session}/stream",
        remote.address
    ))
    .await
    .unwrap();
    mac.send(Message::Text(
        json!({
            "type": "auth",
            "token": remote.token,
            "after": 0,
            "client": "Mac 应用",
            "page": "mac-page",
            "ownerKey": "mac-owner",
            "relay": {"device": "forgedphonekey", "name": "假冒的 iPhone"}
        })
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    let mac_id = until(&mut mac, "attached").await["attachmentId"]
        .as_str()
        .unwrap()
        .to_string();
    let devices = until_match(&mut mac, "devices", |devices| {
        devices["items"].as_array().unwrap().len() == 2
    })
    .await;
    let items = devices["items"].as_array().unwrap();
    let mac_item = items
        .iter()
        .find(|item| item["id"] == mac_id.as_str())
        .unwrap();
    let phone_item = items
        .iter()
        .find(|item| item["id"] != mac_id.as_str())
        .unwrap();
    assert!(
        mac_item.get("via").is_none(),
        "直連頁不得偽造 via：{mac_item}"
    );
    assert_ne!(mac_item["name"], "假冒的 iPhone", "{mac_item}");
    assert!(
        !mac_item["device"].as_str().unwrap().contains(':'),
        "直連頁不得偽造中轉裝置識別：{mac_item}"
    );
    let phone_key = phone_item["device"]
        .as_str()
        .unwrap()
        .split(':')
        .nth(1)
        .unwrap()
        .to_string();

    // 3. 偽造原裝置標頭：直連帶標頭回 409；經中轉的另一把憑據帶標頭亦被中轉剝除回 409。
    let (status, body) = raw_http(
        &client,
        Method::POST,
        &q_direct,
        &remote.token,
        &[
            json_type,
            ("x-tap-code-relay", "1"),
            ("x-tap-code-relay-device", &phone_key),
        ],
        Some(r#"{"text":"直连伪造标头"}"#),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, issued) = call(
        &client,
        Method::POST,
        &local.api("/tokens"),
        &local.token,
        Some(json!({"label":"另一台"})),
    )
    .await;
    assert_eq!(status, 201, "{issued}");
    let other_token = issued["token"].as_str().unwrap().to_string();
    let (status, body) = raw_http(
        &client,
        Method::POST,
        &q_relayed,
        &other_token,
        &[json_type, ("x-tap-code-relay-device", &phone_key)],
        Some(r#"{"text":"经中转伪造标头"}"#),
    )
    .await;
    assert_eq!(status, 409, "{body}");

    // 4. 手機排入一則後：非持有者 PUT 修改、DELETE 刪除、POST send／retry、POST trust／trust-hooks 一律回 409。
    let (status, created) = call(
        &client,
        Method::POST,
        &q_relayed,
        &local.token,
        Some(json!({"text":"手机原本排的"})),
    )
    .await;
    assert_eq!(status, 200, "{created}");
    let item_id = created["id"].as_str().unwrap().to_string();

    let (status, body) = call(
        &client,
        Method::PUT,
        &format!("{q_direct}/{item_id}"),
        &remote.token,
        Some(json!({"text":"Mac 恶意篡改"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    let (status, body) = raw_http(
        &client,
        Method::DELETE,
        &format!("{q_direct}/{item_id}"),
        &remote.token,
        &[],
        None,
    )
    .await;
    assert_eq!(status, 409, "{body}");
    assert!(body.contains("input_control_required"), "{body}");

    let (status, body) = raw_http(
        &client,
        Method::POST,
        &format!("{q_direct}/{item_id}/send"),
        &remote.token,
        &[json_type],
        Some("{}"),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, body) = raw_http(
        &client,
        Method::POST,
        &format!("{q_direct}/{item_id}/retry"),
        &remote.token,
        &[],
        None,
    )
    .await;
    assert_eq!(status, 409, "{body}");

    for path in ["trust", "trust-hooks"] {
        let (status, body) = raw_http(
            &client,
            Method::POST,
            &remote.api(&format!("/sessions/{session}/{path}")),
            &remote.token,
            &[json_type],
            Some("{}"),
        )
        .await;
        assert_eq!(status, 409, "{path}: {body}");
        assert!(body.contains("input_control_required"), "{path}: {body}");
    }

    // 確認佇列文字未被非持有者修改或刪除。
    let (_, sessions) = call(
        &client,
        Method::GET,
        &remote.api("/sessions"),
        &remote.token,
        None,
    )
    .await;
    let queue_items = sessions
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == session.as_str())
        .unwrap()["queue"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(queue_items.len(), 1, "{queue_items:?}");
    assert_eq!(queue_items[0]["text"], "手机原本排的");

    // 5. 經中轉持有者：PUT 修改 200；retry 帶 JSON 空內容或表單型別不回 400／415；trust 通過輸入權檢查（非 409）；DELETE 200。
    let (status, body) = call(
        &client,
        Method::PUT,
        &format!("{q_relayed}/{item_id}"),
        &local.token,
        Some(json!({"text":"手机自己改的"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");

    for (headers, payload) in [
        (vec![json_type], Some("")),
        (
            vec![("content-type", "application/x-www-form-urlencoded")],
            Some(""),
        ),
    ] {
        let (status, body) = raw_http(
            &client,
            Method::POST,
            &format!("{q_relayed}/{item_id}/retry"),
            &local.token,
            &headers,
            payload,
        )
        .await;
        // 該則目前狀態是 queued（非 failed），會進入佇列狀態檢查回 409，不應回 400 解析失敗或 415。
        assert_ne!(status, 400, "空內容不應報 JSON 解析錯：{body}");
        assert_ne!(status, 415, "非 JSON 型別不應回 415：{body}");
        assert!(!body.contains("input_control_required"), "{body}");
    }

    for path in ["trust", "trust-hooks"] {
        let (status, body) = raw_http(
            &client,
            Method::POST,
            &local.api(&format!("/servers/{id}/api/sessions/{session}/{path}")),
            &local.token,
            &[],
            None,
        )
        .await;
        // 通過輸入權核對，因為假 CLI 沒有啟動信任畫面而回 400，不是 409。
        assert_eq!(status, 400, "{path}: {body}");
    }

    let (status, body) = raw_http(
        &client,
        Method::DELETE,
        &format!("{q_relayed}/{item_id}"),
        &local.token,
        &[],
        None,
    )
    .await;
    assert_eq!(status, 200, "{body}");

    // 6. 同頁經中轉重連與離線保留：重連後排入 200；離線保留給原手機時 Mac 與另一台 409、原手機 200。
    let mut phone2 = relayed_stream(&local, &id, &session, &local.token, page).await;
    until(&mut phone2, "attached").await;
    control_until(&mut phone2, |control| control["mine"] == true).await;
    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &local.token,
        Some(json!({"text":"重连后排的"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    drop(phone);

    phone2.close(None).await.unwrap();
    drop(phone2);
    control_until(&mut mac, |control| control["reserved"] == true).await;

    let (status, body) = call(
        &client,
        Method::POST,
        &q_direct,
        &remote.token,
        Some(json!({"text":"保留时 Mac"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &other_token,
        Some(json!({"text":"保留时另一台"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &local.token,
        Some(json!({"text":"保留时原手机"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");

    // 7. Mac 接管後成為直連持有者：PUT 修改與 DELETE 刪除皆 200。
    let item2 = body["id"].as_str().unwrap().to_string();
    mac.send(Message::Text(json!({"type":"takeover"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut mac, |control| control["mine"] == true).await;
    let (status, body) = call(
        &client,
        Method::PUT,
        &format!("{q_direct}/{item2}"),
        &remote.token,
        Some(json!({"text":"Mac 接管后修改"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    let (status, body) = raw_http(
        &client,
        Method::DELETE,
        &format!("{q_direct}/{item2}"),
        &remote.token,
        &[],
        None,
    )
    .await;
    assert_eq!(status, 200, "{body}");

    let _ = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{session}/terminate")),
        &remote.token,
        Some(json!({})),
    )
    .await;
}

// 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn token_relayed_server_separates_devices_and_enforces_input_control() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let remote_url = format!("http://{}", remote.address);

    // 用訪問憑據（非配對裝置憑據）把 B 加入 A 的「服务器」。
    let (status, added) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        &local.token,
        Some(json!({"url": &remote_url, "token": &remote.token})),
    )
    .await;
    assert_eq!(status, 200, "{added}");
    assert_eq!(added["state"], "online", "{added}");
    let id = added["id"].as_str().unwrap().to_string();

    let tools = tempfile::tempdir().unwrap();
    remote.watch_dir(tools.path());
    let cli = tools.path().join("fake-claude-token-relay");
    std::fs::write(
        &cli,
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 2.1.152; exit 0; fi\nexec cat > /dev/null\n",
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (status, set) = call(
        &client,
        Method::PUT,
        &remote.api("/agents/claude"),
        &remote.token,
        Some(json!({"executable": cli.to_str().unwrap()})),
    )
    .await;
    assert!(status < 300, "{status} {set}");
    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"访问凭据中转","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");
    let (status, session) = call(
        &client,
        Method::POST,
        &remote.api("/sessions"),
        &remote.token,
        Some(json!({"projectId":project["id"],"agent":"claude"})),
    )
    .await;
    assert_eq!(status, 201, "{session}");
    let session = session["id"].as_str().unwrap().to_string();

    // 在中轉 A 發另一把憑據代表另一台裝置。
    let (status, issued) = call(
        &client,
        Method::POST,
        &local.api("/tokens"),
        &local.token,
        Some(json!({"label":"平板"})),
    )
    .await;
    assert_eq!(status, 201, "{issued}");
    let other_token = issued["token"].as_str().unwrap().to_string();

    // 直連 Mac 與經訪問憑據中轉的手機連上同一個會話，手機接管輸入權。
    let mut mac = direct_stream(&remote, &session, "token-relay-mac", "token-relay-mac-own").await;
    until(&mut mac, "attached").await;
    mac.send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut mac, |control| control["mine"] == true).await;

    let mut phone = relayed_stream(&local, &id, &session, &local.token, "token-relay-phone").await;
    until(&mut phone, "attached").await;
    phone
        .send(Message::Text(json!({"type":"takeover"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut phone, |control| control["mine"] == true).await;

    // Mac 端的「设备」清單中，手機應帶原裝置識別（device 含冒號）與 via，而非退回成憑據名稱。
    let devices_frame = until_match(&mut mac, "devices", |frame| {
        let items = frame["items"].as_array().unwrap();
        items.len() == 2
            && items.iter().any(|item| {
                item["controlling"] == true
                    && item["device"].as_str().is_some_and(|d| d.contains(':'))
            })
    })
    .await;
    let devices = devices_frame["items"].as_array().unwrap().clone();
    let relayed_item = devices
        .iter()
        .find(|item| item["controlling"] == true)
        .expect("應看到經訪問憑據中轉且持有輸入權的手機");
    assert!(
        relayed_item["device"]
            .as_str()
            .is_some_and(|d| d.contains(':')),
        "應分開原裝置識別：{relayed_item}"
    );
    assert!(
        relayed_item["via"].as_str().is_some_and(|v| !v.is_empty()),
        "應帶中轉伺服器名稱 via：{relayed_item}"
    );

    let q_direct = remote.api(&format!("/sessions/{session}/queue"));
    let q_relayed = local.api(&format!("/servers/{id}/api/sessions/{session}/queue"));

    // 手機握著輸入權時：同一中轉 A 的另一台 409、直連 Mac 409、原手機 200。
    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &other_token,
        Some(json!({"text":"平板越权排入"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    let (status, body) = call(
        &client,
        Method::POST,
        &q_direct,
        &remote.token,
        Some(json!({"text":"Mac 越权排入"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &local.token,
        Some(json!({"text":"手机自己排入"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");

    // 手機離線保留期間：同一中轉 A 的另一台 409、直連 Mac 409、原手機 200。
    phone.close(None).await.unwrap();
    drop(phone);
    control_until(&mut mac, |control| control["reserved"] == true).await;

    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &other_token,
        Some(json!({"text":"保留时平板"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, body) = call(
        &client,
        Method::POST,
        &q_direct,
        &remote.token,
        Some(json!({"text":"保留时 Mac"})),
    )
    .await;
    assert_eq!(status, 409, "{body}");
    let (status, body) = call(
        &client,
        Method::POST,
        &q_relayed,
        &local.token,
        Some(json!({"text":"保留时原手机"})),
    )
    .await;
    assert_eq!(status, 200, "{body}");

    let _ = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{session}/terminate")),
        &remote.token,
        Some(json!({})),
    )
    .await;
}

// 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn team_leader_can_trust_member_startup_even_when_member_is_held_or_reserved() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (server_id, _, _) = pair(&client, &local, &remote).await;
    settled(&client, &local, &server_id).await;

    // 假 Claude：啟動時視目錄下標記檔印出資料夾信任畫面，收到回車後清掉畫面；一般情況保持存活。
    let tools = tempfile::tempdir().unwrap();
    remote.watch_dir(tools.path());
    let cli = tools.path().join("fake-claude-trust");
    std::fs::write(
        &cli,
        r#"#!/bin/sh
if [ "$1" = --version ]; then echo 2.1.308; exit 0; fi
if [ -f "$PWD/.show-trust" ]; then
  rm -f "$PWD/.show-trust"
  printf 'Accessing workspace: %s\r\n❯ Yes, I trust this folder\r\n  No, exit\r\nEnter to confirm · Esc to cancel\r\n' "$PWD"
  IFS= read -r _
  printf 'Claude Code ready\r\n❯ '
fi
exec cat > /dev/null
"#,
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (status, set) = call(
        &client,
        Method::PUT,
        &remote.api("/agents/claude"),
        &remote.token,
        Some(json!({"executable": cli.to_str().unwrap()})),
    )
    .await;
    assert!(status < 300, "{status} {set}");

    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"统筹信任成员","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");

    // 建立團隊（統籌＋1 成員），先叫醒統籌，再放置信任標記叫醒成員使成員停在信任畫面。
    let (status, team) = call(
        &client,
        Method::POST,
        &remote.api("/teams"),
        &remote.token,
        Some(json!({
            "projectId": project["id"],
            "name": "信任权限团队",
            "autoWorktree": false,
            "notifyLeader": false,
            "idleSleepMinutes": 0,
            "members": [
                {"displayName": "统筹", "agent": "claude", "role": "leader", "useWorktree": false},
                {"displayName": "后端", "agent": "claude", "useWorktree": false}
            ]
        })),
    )
    .await;
    assert!(status == 200 || status == 201, "{status} {team}");
    let team_id = team["id"]
        .as_str()
        .or_else(|| team["team"]["id"].as_str())
        .unwrap()
        .to_string();
    let members = team["members"].as_array().unwrap();
    let leader_placeholder = members.iter().find(|m| m["role"] == "leader").unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let member_placeholder = members.iter().find(|m| m["role"] != "leader").unwrap()["sessionId"]
        .as_str()
        .unwrap()
        .to_string();

    let (status, woke_leader) = call(
        &client,
        Method::POST,
        &remote.api(&format!(
            "/teams/{team_id}/members/{leader_placeholder}/wake"
        )),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200, "{woke_leader}");
    let leader_id = woke_leader["sessionId"].as_str().unwrap().to_string();

    std::fs::write(workspace.path().join(".show-trust"), "1").unwrap();
    let (status, woke_member) = call(
        &client,
        Method::POST,
        &remote.api(&format!(
            "/teams/{team_id}/members/{member_placeholder}/wake"
        )),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200, "{woke_member}");
    let member_id = woke_member["sessionId"].as_str().unwrap().to_string();

    // 等到後端辨識出成員停在資料夾信任畫面。
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    loop {
        let (_, sessions) = call(
            &client,
            Method::GET,
            &remote.api("/sessions"),
            &remote.token,
            None,
        )
        .await;
        let prompt = sessions
            .as_array()
            .and_then(|arr| arr.iter().find(|s| s["id"] == member_id.as_str()))
            .and_then(|s| s["cli"]["prompt"].as_str());
        if prompt == Some("trust") {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "等待成員進入信任畫面逾時：{sessions}"
        );
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }

    // 準備兩把額外憑據：一把代表打開統籌頁的裝置、一把代表未握輸入權的第三台裝置。
    let (_, leader_issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label":"统筹页设备"})),
    )
    .await;
    let leader_token = leader_issued["token"].as_str().unwrap().to_string();
    let (_, stranger_issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label":"非统筹别台"})),
    )
    .await;
    let stranger_token = stranger_issued["token"].as_str().unwrap().to_string();

    // 情境 A（成員會話被 Mac 握著輸入權）：
    let mut mac_member =
        direct_stream(&remote, &member_id, "mac-member-page", "mac-member-own").await;
    until(&mut mac_member, "attached").await;
    mac_member
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut mac_member, |control| control["mine"] == true).await;

    // 另一台裝置在統籌頁拿到統籌會話的輸入權。
    let leader_page = "leader-page-0001";
    let leader_owner = "leader-owner-0001";
    let (mut leader_ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{leader_id}/stream",
        remote.address
    ))
    .await
    .unwrap();
    leader_ws
        .send(Message::Text(
            json!({
                "type": "auth",
                "token": leader_token,
                "cols": 100,
                "rows": 30,
                "page": leader_page,
                "ownerKey": leader_owner,
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    until(&mut leader_ws, "attached").await;
    leader_ws
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut leader_ws, |control| control["mine"] == true).await;

    // 非統籌的別台（不帶憑據或帶假憑據）呼叫成員 /trust 與 /trust-hooks 一律回 409。
    for path in ["trust", "trust-hooks"] {
        for payload in [
            json!({}),
            json!({"page": "fake-page", "ownerKey": "fake-owner"}),
        ] {
            let (status, body) = call(
                &client,
                Method::POST,
                &remote.api(&format!("/sessions/{member_id}/{path}")),
                &stranger_token,
                Some(payload),
            )
            .await;
            assert_eq!(status, 409, "{path}: {body}");
            assert_eq!(body["code"], "input_control_required", "{path}: {body}");
        }
    }

    // 握著統籌輸入權的統籌頁按 /trust-hooks（目前畫面是資料夾信任非 hooks，應通過核對回 400 而非 409）。
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust-hooks")),
        &leader_token,
        Some(json!({"page": leader_page, "ownerKey": leader_owner})),
    )
    .await;
    assert_eq!(status, 400, "應通過統籌輸入權核對：{body}");

    // 經中轉打開統籌頁並拿到統籌輸入權：經中轉呼叫成員 /trust 應由中轉改寫 page/ownerKey 並通過核對回 200！
    let relay_leader_page = "relay-leader-page-0001";
    let relay_leader_owner = "relay-leader-owner-0001";
    let (mut relayed_leader_ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/servers/{server_id}/api/sessions/{leader_id}/stream",
        local.address
    ))
    .await
    .unwrap();
    relayed_leader_ws
        .send(Message::Text(
            json!({
                "type": "auth",
                "token": local.token,
                "cols": 100,
                "rows": 30,
                "page": relay_leader_page,
                "ownerKey": relay_leader_owner,
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    until(&mut relayed_leader_ws, "attached").await;
    relayed_leader_ws
        .send(Message::Text(json!({"type":"takeover"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut relayed_leader_ws, |control| control["mine"] == true).await;

    // 原本直連統籌頁已失去統籌輸入權，此時再呼叫應回 409。
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &leader_token,
        Some(json!({"page": leader_page, "ownerKey": leader_owner})),
    )
    .await;
    assert_eq!(status, 409, "失去統籌輸入權後應被擋：{body}");

    // 經中轉握著統籌輸入權的統籌頁按 /trust：成功送出信任並回 200！
    let (status, body) = call(
        &client,
        Method::POST,
        &local.api(&format!(
            "/servers/{server_id}/api/sessions/{member_id}/trust"
        )),
        &local.token,
        Some(json!({"page": relay_leader_page, "ownerKey": relay_leader_owner})),
    )
    .await;
    assert_eq!(status, 200, "經中轉統籌頁按信任應成功：{body}");

    // 情境 B（成員會話被 Mac 關閉後保留給 Mac）：先連上旁觀端以輪詢確認確實進入 reserved 狀態，不用固定 sleep。
    let (mut observer_member, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{member_id}/stream",
        remote.address
    ))
    .await
    .unwrap();
    observer_member
        .send(Message::Text(
            json!({
                "type": "auth",
                "token": stranger_token,
                "cols": 100,
                "rows": 30,
                "page": "observer-member-page",
                "ownerKey": "observer-member-own",
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    until(&mut observer_member, "attached").await;
    mac_member.close(None).await.unwrap();
    drop(mac_member);
    control_until(&mut observer_member, |control| control["reserved"] == true).await;

    // 非統籌別台仍回 409。
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &stranger_token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 409, "保留給 Mac 時非統籌別台應回 409：{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    // 握著統籌輸入權的統籌頁仍可通過輸入權核對（此時信任畫面已確認完成，故回 400 而非 409）。
    let (status, body) = call(
        &client,
        Method::POST,
        &local.api(&format!(
            "/servers/{server_id}/api/sessions/{member_id}/trust"
        )),
        &local.token,
        Some(json!({"page": relay_leader_page, "ownerKey": relay_leader_owner})),
    )
    .await;
    assert_eq!(
        status, 400,
        "成員保留給 Mac 時統籌頁仍應通過輸入權核對：{body}"
    );

    // 情境 C（統籌無人握著輸入權時，未帶統籌憑據的第三台不得繞過成員保留權）：
    relayed_leader_ws.close(None).await.unwrap();
    drop(relayed_leader_ws);
    control_until(&mut leader_ws, |control| control["reserved"] == true).await;
    leader_ws.close(None).await.unwrap();
    drop(leader_ws);
    observer_member.close(None).await.unwrap();
    drop(observer_member);

    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &stranger_token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 409, "統籌無人持權時第三台不得繞過：{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    for sid in [member_id, leader_id] {
        let _ = call(
            &client,
            Method::POST,
            &remote.api(&format!("/sessions/{sid}/terminate")),
            &remote.token,
            Some(json!({})),
        )
        .await;
    }
}

// 假的 CLI 是 /bin/sh 腳本（Windows 沒有）。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn acting_leader_can_trust_member_startup_while_off_duty_and_frozen_are_rejected() {
    let remote = Backend::start();
    let client = reqwest::Client::new();

    let tools = tempfile::tempdir().unwrap();
    remote.watch_dir(tools.path());
    let cli = tools.path().join("fake-claude-acting-trust");
    std::fs::write(
        &cli,
        r#"#!/bin/sh
if [ "$1" = --version ]; then echo 2.1.308; exit 0; fi
if [ -f "$PWD/.show-trust" ]; then
  rm -f "$PWD/.show-trust"
  printf 'Accessing workspace: %s\r\n❯ Yes, I trust this folder\r\n  No, exit\r\nEnter to confirm · Esc to cancel\r\n' "$PWD"
  IFS= read -r _
  printf 'Claude Code ready\r\n❯ '
fi
exec cat > /dev/null
"#,
    )
    .unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let (status, set) = call(
        &client,
        Method::PUT,
        &remote.api("/agents/claude"),
        &remote.token,
        Some(json!({"executable": cli.to_str().unwrap()})),
    )
    .await;
    assert!(status < 300, "{status} {set}");

    let workspace = tempfile::tempdir().unwrap();
    remote.watch_dir(workspace.path());
    let (status, project) = call(
        &client,
        Method::POST,
        &remote.api("/projects"),
        &remote.token,
        Some(json!({"name":"代理统筹信任","path":workspace.path().to_str().unwrap()})),
    )
    .await;
    assert_eq!(status, 201, "{project}");

    let (status, team) = call(
        &client,
        Method::POST,
        &remote.api("/teams"),
        &remote.token,
        Some(json!({
            "projectId": project["id"],
            "name": "代理统筹团队",
            "autoWorktree": false,
            "notifyLeader": false,
            "idleSleepMinutes": 0,
            "members": [
                {"displayName": "原统筹", "agent": "claude", "role": "leader", "useWorktree": false},
                {"displayName": "后端", "agent": "claude", "useWorktree": false},
                {"displayName": "临时统筹", "agent": "claude", "useWorktree": false}
            ]
        })),
    )
    .await;
    assert!(status == 200 || status == 201, "{status} {team}");
    let team_id = team["id"]
        .as_str()
        .or_else(|| team["team"]["id"].as_str())
        .unwrap()
        .to_string();
    let members = team["members"].as_array().unwrap();
    let primary_placeholder = members[0]["sessionId"].as_str().unwrap().to_string();
    let member_placeholder = members[1]["sessionId"].as_str().unwrap().to_string();
    let deputy_placeholder = members[2]["sessionId"].as_str().unwrap().to_string();

    let (status, woke_primary) = call(
        &client,
        Method::POST,
        &remote.api(&format!(
            "/teams/{team_id}/members/{primary_placeholder}/wake"
        )),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200, "{woke_primary}");
    let primary_id = woke_primary["sessionId"].as_str().unwrap().to_string();

    let (status, woke_deputy) = call(
        &client,
        Method::POST,
        &remote.api(&format!(
            "/teams/{team_id}/members/{deputy_placeholder}/wake"
        )),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200, "{woke_deputy}");
    let deputy_id = woke_deputy["sessionId"].as_str().unwrap().to_string();

    std::fs::write(workspace.path().join(".show-trust"), "1").unwrap();
    let (status, woke_member) = call(
        &client,
        Method::POST,
        &remote.api(&format!(
            "/teams/{team_id}/members/{member_placeholder}/wake"
        )),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200, "{woke_member}");
    let member_id = woke_member["sessionId"].as_str().unwrap().to_string();

    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    loop {
        let (_, sessions) = call(
            &client,
            Method::GET,
            &remote.api("/sessions"),
            &remote.token,
            None,
        )
        .await;
        let prompt = sessions
            .as_array()
            .and_then(|arr| arr.iter().find(|s| s["id"] == member_id.as_str()))
            .and_then(|s| s["cli"]["prompt"].as_str());
        if prompt == Some("trust") {
            break;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "等待成員進入信任畫面逾時：{sessions}"
        );
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }

    // 寫入代理統籌當值任期（phase = 'active', effective_holder_id = deputy_id）。
    let db = rusqlite::Connection::open(remote.data_dir().join("tap-code.sqlite3")).unwrap();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    db.execute(
        "UPDATE team_members SET role = 'acting_leader' WHERE team_id = ?1 AND session_id = ?2",
        rusqlite::params![team_id, deputy_id],
    )
    .unwrap();
    let now_ms = tap_code_server::storage::now() as i64;
    db.execute(
        "INSERT INTO team_leader_terms (term_id, team_id, primary_session_id, deputy_session_id, phase, effective_holder_id, epoch, start_request_id, created_at, started_at)
         VALUES (?1, ?1, ?2, ?3, 'active', ?3, 1, 'start', ?4, ?4)",
        rusqlite::params![team_id, primary_id, deputy_id, now_ms],
    )
    .unwrap();

    let (_, primary_issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label":"原统筹设备"})),
    )
    .await;
    let primary_token = primary_issued["token"].as_str().unwrap().to_string();
    let (_, deputy_issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label":"代理统筹设备"})),
    )
    .await;
    let deputy_token = deputy_issued["token"].as_str().unwrap().to_string();
    let (_, stranger_issued) = call(
        &client,
        Method::POST,
        &remote.api("/tokens"),
        &remote.token,
        Some(json!({"label":"非当值别台"})),
    )
    .await;
    let stranger_token = stranger_issued["token"].as_str().unwrap().to_string();

    // 成員會話被 Mac（remote.token）握著；原統籌由 primary_token 握著；代理統籌由 deputy_token 握著。
    let mut mac_member =
        direct_stream(&remote, &member_id, "mac-acting-member", "mac-acting-own").await;
    until(&mut mac_member, "attached").await;
    mac_member
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut mac_member, |control| control["mine"] == true).await;

    let (mut primary_ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{primary_id}/stream",
        remote.address
    ))
    .await
    .unwrap();
    primary_ws
        .send(Message::Text(
            json!({
                "type": "auth",
                "token": primary_token,
                "cols": 100,
                "rows": 30,
                "page": "primary-page-1",
                "ownerKey": "primary-owner-1",
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    until(&mut primary_ws, "attached").await;
    primary_ws
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut primary_ws, |control| control["mine"] == true).await;

    let (mut deputy_ws, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{deputy_id}/stream",
        remote.address
    ))
    .await
    .unwrap();
    deputy_ws
        .send(Message::Text(
            json!({
                "type": "auth",
                "token": deputy_token,
                "cols": 100,
                "rows": 30,
                "page": "deputy-page-1",
                "ownerKey": "deputy-owner-1",
            })
            .to_string()
            .into(),
        ))
        .await
        .unwrap();
    until(&mut deputy_ws, "attached").await;
    deputy_ws
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    control_until(&mut deputy_ws, |control| control["mine"] == true).await;

    // 1. 原統籌已不當值，帶原統籌輸入權憑證按信任 → 409；非當值第三台 → 409。
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &primary_token,
        Some(json!({"page": "primary-page-1", "ownerKey": "primary-owner-1"})),
    )
    .await;
    assert_eq!(status, 409, "不當值的原統籌應回 409：{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &stranger_token,
        Some(json!({"page": "stranger-page", "ownerKey": "stranger-owner"})),
    )
    .await;
    assert_eq!(status, 409, "非當值第三台應回 409：{body}");
    assert_eq!(body["code"], "input_control_required", "{body}");

    // 2. 模擬休假生效後原統籌會話被收掉（cleanup_one），交接凍結（returning）時代理統籌也被拒。
    primary_ws.close(None).await.unwrap();
    drop(primary_ws);
    let (status, _) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{primary_id}/terminate")),
        &remote.token,
        Some(json!({})),
    )
    .await;
    assert_eq!(status, 200);
    let end_deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    loop {
        let (_, sessions) = call(
            &client,
            Method::GET,
            &remote.api("/sessions"),
            &remote.token,
            None,
        )
        .await;
        let ended = sessions
            .as_array()
            .and_then(|arr| arr.iter().find(|s| s["id"] == primary_id.as_str()))
            .and_then(|s| s["status"].as_str())
            != Some("running");
        if ended {
            break;
        }
        assert!(
            std::time::Instant::now() < end_deadline,
            "等待原統籌會話結束逾時"
        );
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }

    db.execute(
        "UPDATE team_leader_terms SET phase = 'returning', effective_holder_id = NULL WHERE term_id = ?1",
        rusqlite::params![team_id],
    )
    .unwrap();
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust-hooks")),
        &deputy_token,
        Some(json!({"page": "deputy-page-1", "ownerKey": "deputy-owner-1"})),
    )
    .await;
    assert_eq!(status, 409, "交接凍結期間無當值統籌應回 409：{body}");

    // 3. 回到代理統籌當值（active）：即使原統籌已結束且成員被 Mac 握著，代理統籌頁按 /trust-hooks 通過核對（400 非 409），按 /trust 成功回 200！
    db.execute(
        "UPDATE team_leader_terms SET phase = 'active', effective_holder_id = ?2 WHERE term_id = ?1",
        rusqlite::params![team_id, deputy_id],
    )
    .unwrap();
    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust-hooks")),
        &deputy_token,
        Some(json!({"page": "deputy-page-1", "ownerKey": "deputy-owner-1"})),
    )
    .await;
    assert_eq!(status, 400, "代理統籌當值應通過輸入權核對：{body}");

    let (status, body) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/sessions/{member_id}/trust")),
        &deputy_token,
        Some(json!({"page": "deputy-page-1", "ownerKey": "deputy-owner-1"})),
    )
    .await;
    assert_eq!(status, 200, "代理統籌當值按 /trust 應成功：{body}");

    for sid in [member_id, deputy_id] {
        let _ = call(
            &client,
            Method::POST,
            &remote.api(&format!("/sessions/{sid}/terminate")),
            &remote.token,
            Some(json!({})),
        )
        .await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn relay_admin_toggle_unlocks_single_hop_maintenance_while_keeping_lifecycle_direct_only() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let server = settled(&client, &local, &id).await;
    assert_eq!(server["state"], "online", "{server}");
    assert_eq!(server["relayAdmin"], false, "{server}");
    let relay = format!("/servers/{id}/api");

    // 1. 經中轉不得開啟或關閉目標伺服器的 relay-admin 開關。
    let (status, body) = call(
        &client,
        Method::PUT,
        &local.api(&format!("{relay}/system/relay-admin")),
        &local.token,
        Some(json!({"enabled": true})),
    )
    .await;
    assert_eq!(status, 403, "{body}");
    assert_eq!(body["code"], "direct_connection_required");

    // 2. 直連目標開啟 relay-admin。
    let (status, body) = call(
        &client,
        Method::PUT,
        &remote.api("/system/relay-admin"),
        &remote.token,
        Some(json!({"enabled": true})),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["enabled"], true);

    // 3. 尚未手動重刷 /info 時，單跳維運請求也會按需重新核對 /info 並放行（此臨時後端非部署腳本啟動，故進入業務層回 400 而非 403）。
    let (status, body) = call(
        &client,
        Method::POST,
        &local.api(&format!("{relay}/system/service/restart")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 400, "{body}");
    assert!(
        body["error"].as_str().unwrap().contains("不能从这里更新"),
        "{body}"
    );

    // 4. 經中轉讀取 memory-guard 變為 writable=true，且多跳與 stop/uninstall/client-download 仍嚴格拒絕 403。
    let (status, guard_state) = call(
        &client,
        Method::GET,
        &local.api(&format!("{relay}/system/memory-guard")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{guard_state}");
    assert_eq!(guard_state["capabilities"]["writable"], true);

    for (method, path) in [
        (Method::GET, "/system/service/impact?action=stop"),
        (Method::POST, "/system/service/stop"),
        (Method::POST, "/system/service/uninstall"),
        (
            Method::GET,
            "/system/update/client-download?platform=macos&build=1",
        ),
        (Method::PUT, "/system/relay-admin"),
        (Method::POST, "/servers/another/api/system/service/restart"),
        (Method::PATCH, "/servers/another/api/system/memory-guard"),
    ] {
        let payload = if method == Method::PUT {
            Some(json!({"enabled": false}))
        } else {
            None
        };
        let (status, body) = call(
            &client,
            method,
            &local.api(&format!("{relay}{path}")),
            &local.token,
            payload,
        )
        .await;
        assert_eq!(status, 403, "{path}: {body}");
        assert_eq!(body["code"], "direct_connection_required", "{path}");
    }

    // 5. 目標端直連關閉 relay-admin，並經中轉重讀 /info 同步後，再次回到 403。
    let (status, _) = call(
        &client,
        Method::PUT,
        &remote.api("/system/relay-admin"),
        &remote.token,
        Some(json!({"enabled": false})),
    )
    .await;
    assert_eq!(status, 200);
    let (status, info) = call(
        &client,
        Method::GET,
        &local.api(&format!("{relay}/info")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200);
    assert_eq!(info["capabilities"]["relayAdmin"], false);

    // 確保背景同步寫回後再呼叫 restart，雙端皆拒絕 403。
    let (status, body) = call(
        &client,
        Method::POST,
        &local.api(&format!("{relay}/system/service/restart")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 403, "{body}");
    assert_eq!(body["code"], "direct_connection_required");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tailscale_peers_endpoint_is_direct_only() {
    let (local, remote) = (Backend::start(), Backend::start());
    let client = reqwest::Client::new();
    let (id, _, _) = pair(&client, &local, &remote).await;
    let _ = settled(&client, &local, &id).await;

    // 直連本機可呼叫（無 tailscale 或未執行時亦結構化回傳 200 + state + peers 陣列）。
    let (status, direct) = call(
        &client,
        Method::GET,
        &local.api("/servers/tailscale-peers"),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 200, "{direct}");
    assert!(direct["state"].is_string(), "{direct}");
    assert!(direct["peers"].is_array(), "{direct}");

    // 經中轉不得列舉遠端機器的 Tailscale 節點清單。
    let (status, relayed_body) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{id}/api/servers/tailscale-peers")),
        &local.token,
        None,
    )
    .await;
    assert_eq!(status, 403, "{relayed_body}");
    assert_eq!(relayed_body["code"], "direct_connection_required");
}
