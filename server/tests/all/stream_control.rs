//! 輸入權被自己的舊連線佔著（stream.rs 登入訊息的 `page`、sessions.rs 的 `Runtime::attend`）：用真的 tap-code-server 開一個
//! 終端會話，頁面接上、拿到輸入權之後網路斷掉（測試這一頭的連線不關、不再讀，後端看來還連著，跟手機進電梯一樣），同一頁
//! 重新連上：一接上就拿到輸入權，舊的那一條被後端斷開，會話的「设备」不留它。別的憑據帶著同樣的識別碼、沒帶識別碼的舊頁面
//! 照以前。經「服务器」轉送的另見 tests/all/servers.rs。

use crate::common;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;

/// 一台測試用的後端：暫時的資料目錄、兩把訪問凭据（兩台裝置），結束時收掉後端與會話的保管程序。
struct Backend {
    inner: common::TestBackend,
    tokens: [String; 2],
}

impl Backend {
    fn start() -> Self {
        let inner = common::TestBackend::start();
        let second = inner.create_token();
        let tokens = [inner.token.clone(), second];
        Self { inner, tokens }
    }

    async fn post(&self, path: &str, body: Value) -> Value {
        let response = reqwest::Client::new()
            .post(self.inner.api(path))
            .bearer_auth(&self.tokens[0])
            .header("content-type", "application/json")
            .body(body.to_string())
            .send()
            .await
            .unwrap();
        assert!(
            response.status().is_success(),
            "{path}：{}",
            response.status()
        );
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap()
    }

    /// 接上會話串流：用第 `device` 把憑據，登入訊息另帶 `auth` 裡的欄位（`page`、`client`…）。
    async fn attach(&self, session: &str, device: usize, auth: Value) -> Socket {
        let (mut socket, _) = tokio_tungstenite::connect_async(format!(
            "ws://{}/api/v1/sessions/{session}/stream",
            self.inner.address
        ))
        .await
        .unwrap();
        let mut auth = auth;
        auth["type"] = json!("auth");
        auth["token"] = json!(self.tokens[device]);
        auth["after"] = json!(0);
        socket
            .send(Message::Text(auth.to_string().into()))
            .await
            .unwrap();
        socket
    }
}

type Socket = common::WsSocket;

/// 讀到符合條件的那一則 JSON 為止（輸出的二進位訊框略過），傳回這段期間收到的 JSON（整體 30 秒期限）。
async fn until(socket: &mut Socket, done: impl Fn(&Value) -> bool) -> Vec<Value> {
    common::until_json(socket, "输入权事件", done).await
}

fn is(kind: &str) -> impl Fn(&Value) -> bool + '_ {
    move |value| value["type"] == kind
}

/// 接上到收到狀態為止（回放、大小、第一則輸入權都在這之前）：傳回連線 ID 與第一則輸入權。
async fn attached(socket: &mut Socket) -> (String, Value) {
    let got = until(socket, is("status")).await;
    let id = got
        .iter()
        .find(|value| value["type"] == "attached")
        .and_then(|value| value["attachmentId"].as_str())
        .expect("没有 attached")
        .to_string();
    let control = got
        .into_iter()
        .find(|value| value["type"] == "control")
        .expect("没有 control");
    (id, control)
}

async fn text(socket: &mut Socket, value: Value) {
    socket
        .send(Message::Text(value.to_string().into()))
        .await
        .unwrap();
}

/// 送按鍵（0x01、4 位元組的編號、內容），等後端確認已寫入。
async fn typed(socket: &mut Socket, id: u32, keys: &str) {
    let mut frame = vec![1];
    frame.extend_from_slice(&id.to_be_bytes());
    frame.extend_from_slice(keys.as_bytes());
    socket.send(Message::Binary(frame.into())).await.unwrap();
    let got = until(socket, |value| {
        value["id"] == id && (value["type"] == "input_ack" || value["type"] == "error")
    })
    .await;
    assert_eq!(got.last().unwrap()["type"], "input_ack", "{got:?}");
}

/// 後端是否已斷開這條連線（收到關閉或連線結束；前面還沒讀的訊息讀掉）。
async fn closed_by_backend(socket: &mut Socket) -> bool {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        match tokio::time::timeout_at(deadline, socket.next()).await {
            Err(_) => return false,
            Ok(None | Some(Err(_)) | Some(Ok(Message::Close(_)))) => return true,
            Ok(Some(Ok(_))) => {}
        }
    }
}

/// 最新的「设备」：（連線 ID、是不是正在輸入）。
async fn devices(
    socket: &mut Socket,
    done: impl Fn(&[(String, bool)]) -> bool,
) -> Vec<(String, bool)> {
    loop {
        let got = until(socket, is("devices")).await;
        let items: Vec<(String, bool)> = got.last().unwrap()["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| {
                (
                    item["id"].as_str().unwrap().to_string(),
                    item["controlling"] == true,
                )
            })
            .collect();
        if done(&items) {
            return items;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn the_same_page_back_from_a_dropped_network_takes_its_input_back() {
    let backend = Backend::start();
    let workspace = tempfile::tempdir().unwrap();
    let project = backend
        .post(
            "/projects",
            json!({"name":"输入权","path":workspace.path().to_str().unwrap()}),
        )
        .await;
    let session = backend
        .post(
            "/sessions",
            json!({
                "projectId": project["id"],
                "agent": "shell",
                "args": ["-c", "while IFS= read -r line; do printf 'got:%s\\n' \"$line\"; done"],
            }),
        )
        .await;
    let id = session["id"].as_str().unwrap().to_string();
    let page = "0f8c1d2e-3b4a-4c5d-8e6f-7a8b9c0d1e2f";

    // 另一台裝置在旁邊看（看「设备」清單），手機上那一頁接上、拿到輸入權。
    let mut watcher = backend.attach(&id, 1, json!({"client":"旁观"})).await;
    let (watcher_id, _) = attached(&mut watcher).await;
    let mut first = backend
        .attach(&id, 0, json!({"page":page,"client":"手机"}))
        .await;
    let (first_id, control) = attached(&mut first).await;
    assert_eq!(control["mine"], false, "{control}");
    text(&mut first, json!({"type":"acquire"})).await;
    until(&mut first, |value| {
        value["type"] == "control" && value["mine"] == true
    })
    .await;
    typed(&mut first, 1, "one\r").await;

    // 網路斷掉：這一頭的連線不關、不再讀（後端看來還連著）。同一頁重新連上，不送 acquire：一接上就是這一條的。
    let mut second = backend
        .attach(&id, 0, json!({"page":page,"client":"手机"}))
        .await;
    let (second_id, control) = attached(&mut second).await;
    assert_ne!(second_id, first_id);
    assert_eq!(control["mine"], true, "{control}");
    assert_eq!(control["occupied"], true, "{control}");
    typed(&mut second, 1, "two\r").await;
    // 舊的那一條被後端斷開；「设备」裡只剩新的這一條（正在輸入）與旁觀的那一台。
    assert!(closed_by_backend(&mut first).await, "旧的连接没有被断开");
    let seen = devices(&mut watcher, |items| {
        items.iter().any(|(item, _)| *item == second_id)
    })
    .await;
    assert_eq!(
        seen,
        [(watcher_id.clone(), false), (second_id.clone(), true)]
    );

    // 別台裝置（另一把憑據）帶著同樣的識別碼：不算同一頁，拿不到輸入權，也不會斷開這一頁的連線。
    let mut stranger = backend.attach(&id, 1, json!({"page":page})).await;
    let (stranger_id, control) = attached(&mut stranger).await;
    assert_eq!(control["mine"], false, "{control}");
    assert_eq!(control["occupied"], true, "{control}");
    typed(&mut second, 2, "three\r").await;
    let seen = devices(&mut watcher, |items| {
        items.iter().any(|(item, _)| *item == stranger_id)
    })
    .await;
    assert!(seen.contains(&(second_id.clone(), true)), "{seen:?}");

    // 沒帶識別碼的舊頁面照以前：接管之後網路斷掉，重新連上的拿不到輸入權（要按「切换到这台」），舊的那一條仍在。
    let mut old = backend.attach(&id, 0, json!({})).await;
    let (old_id, _) = attached(&mut old).await;
    text(&mut old, json!({"type":"takeover"})).await;
    until(&mut old, |value| {
        value["type"] == "control" && value["mine"] == true
    })
    .await;
    let mut again = backend.attach(&id, 0, json!({})).await;
    let (again_id, control) = attached(&mut again).await;
    assert_eq!(control["mine"], false, "{control}");
    assert_eq!(control["occupied"], true, "{control}");
    text(&mut again, json!({"type":"acquire"})).await;
    typed(&mut old, 1, "four\r").await;
    let seen = devices(&mut watcher, |items| {
        items.iter().any(|(item, _)| *item == again_id)
    })
    .await;
    assert!(seen.contains(&(old_id.clone(), true)), "{seen:?}");
    assert!(seen.contains(&(again_id.clone(), false)), "{seen:?}");
    // 帶識別碼的頁面也換不掉沒帶的那一條。
    let mut tagged = backend.attach(&id, 0, json!({"page":"tab-2"})).await;
    let (_, control) = attached(&mut tagged).await;
    assert_eq!(control["mine"], false, "{control}");
    typed(&mut old, 2, "five\r").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn last_device_keeps_control_offline_until_takeover_or_explicit_disconnect() {
    let backend = Backend::start();
    let dir = tempfile::tempdir().unwrap();
    let project = backend
        .post("/projects", json!({"name":"控制装置","path":dir.path()}))
        .await;
    let session = backend
        .post(
            "/sessions",
            json!({"projectId":project["id"],"agent":"shell","args":["-c","cat"]}),
        )
        .await;
    let id = session["id"].as_str().unwrap();
    let phone = json!({"ownerKey":"phone-installation","page":"main"});
    let other = json!({"ownerKey":"laptop-installation","page":"main"});
    // 手機與電腦共用 token；相同的 page 不能把不同安裝誤判為同一個頁面。
    let mut a = backend.attach(id, 0, phone.clone()).await;
    let (a_id, _) = attached(&mut a).await;
    text(&mut a, json!({"type":"acquire"})).await;
    until(&mut a, |m| m["type"] == "control" && m["mine"] == true).await;
    let mut b = backend.attach(id, 0, other.clone()).await;
    let (_, active) = attached(&mut b).await;
    assert_eq!(active["mine"], false);
    assert_eq!(active["reserved"], false);
    let mut tab = backend
        .attach(
            id,
            0,
            json!({"ownerKey":"phone-installation","page":"other-tab"}),
        )
        .await;
    assert_eq!(attached(&mut tab).await.1["mine"], false);
    typed(&mut a, 1, "before\n").await;
    drop(a);
    until(&mut b, |m| {
        m["type"] == "control" && m["reserved"] == true && m["occupied"] == true
    })
    .await;
    let seen = devices(&mut b, |items| items.iter().all(|(id, _)| *id != a_id)).await;
    assert!(!seen.iter().any(|(_, owner)| *owner));
    text(&mut b, json!({"type":"acquire"})).await;
    let got = until(&mut b, is("control")).await;
    assert_eq!(got.last().unwrap()["reserved"], true);
    // 相同安裝識別碼配另一把憑據也不能取回權限。
    let mut outsider = backend.attach(id, 1, phone.clone()).await;
    assert_eq!(attached(&mut outsider).await.1["reserved"], true);
    // 沒有登入識別碼的回放串流不會改變控制權。
    let mut replay = backend.attach(id, 0, json!({})).await;
    assert_eq!(attached(&mut replay).await.1["reserved"], true);
    // 冷啟動的串流可以換 page；原控制端離線時，認裝置即可接回。
    let mut returned = backend
        .attach(
            id,
            0,
            json!({"ownerKey":"phone-installation","page":"new-page"}),
        )
        .await;
    assert_eq!(attached(&mut returned).await.1["mine"], true);
    typed(&mut returned, 1, "back\n").await;
    drop(returned);
    until(&mut b, |m| m["type"] == "control" && m["reserved"] == true).await;
    text(&mut b, json!({"type":"takeover"})).await;
    until(&mut b, |m| m["type"] == "control" && m["mine"] == true).await;
    drop(b);
    until(&mut tab, |m| {
        m["type"] == "control" && m["reserved"] == true
    })
    .await;
    let mut stale = backend.attach(id, 0, phone).await;
    assert_eq!(attached(&mut stale).await.1["mine"], false);
    let mut c = backend.attach(id, 0, other.clone()).await;
    let (c_id, state) = attached(&mut c).await;
    assert_eq!(state["mine"], true);
    text(&mut stale, json!({"type":"kick","id":c_id})).await;
    until(&mut c, |m| m["code"] == "kicked").await;
    let mut kicked = backend.attach(id, 0, other).await;
    let (_, control) = attached(&mut kicked).await;
    assert_eq!(control["reserved"], false);
    assert_eq!(control["mine"], false);
    text(&mut kicked, json!({"type":"acquire"})).await;
    let mut denied = vec![1, 0, 0, 0, 1];
    denied.extend(b"denied\n");
    kicked.send(Message::Binary(denied.into())).await.unwrap();
    until(&mut kicked, |m| m["code"] == "not_controller").await;
    text(&mut kicked, json!({"type":"takeover"})).await;
    until(&mut kicked, |m| m["type"] == "control" && m["mine"] == true).await;
    typed(&mut kicked, 2, "explicit\n").await;
}
