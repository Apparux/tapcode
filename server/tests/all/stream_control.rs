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

#[tokio::test]
async fn input_failure_when_controlling_does_not_misleadingly_blame_input_control() {
    let backend = Backend::start();
    let project = tempfile::tempdir().unwrap();
    let added = backend
        .post(
            "/projects",
            json!({"path": project.path(), "name": "stream-err"}),
        )
        .await;
    let session = backend
        .post(
            "/sessions",
            json!({"projectId": added["id"], "agent": "shell"}),
        )
        .await;
    let id = session["id"].as_str().unwrap();

    let mut ws = backend
        .attach(
            id,
            0,
            json!({"ownerKey": "install-1", "page": "page-1", "acquire": true}),
        )
        .await;
    let (_, control) = attached(&mut ws).await;
    assert_eq!(control["mine"], true);

    // 結束會話程序，但串流連線仍保持開啟且握著輸入權；此時送出 submit 因程序已結束而失敗，不應誤導使用者去檢查控制權。
    backend
        .post(&format!("/sessions/{id}/terminate"), json!({}))
        .await;
    until(&mut ws, |m| {
        m["type"] == "status" && m["status"] != "running"
    })
    .await;

    text(
        &mut ws,
        json!({"type": "submit", "id": 77, "text": "hello", "enter": true}),
    )
    .await;
    let got = until(&mut ws, |m| m["type"] == "error" && m["id"] == 77).await;
    let err = got
        .into_iter()
        .find(|m| m["type"] == "error" && m["id"] == 77)
        .unwrap();
    assert_eq!(err["code"], "input_failed");
    let msg = err["message"].as_str().unwrap_or_default();
    assert!(
        !msg.contains("控制权") && !msg.contains("输入权"),
        "輸入權正常而程序已結束時，錯誤訊息不應誤導為控制權問題：{msg}"
    );
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn team_messages_allow_offline_reserved_same_device_and_recover_after_backend_restart() {
    let mut backend = Backend::start();
    let workspace = tempfile::tempdir().unwrap();
    let project = backend
        .post(
            "/projects",
            json!({"name": "重启恢复组", "path": workspace.path()}),
        )
        .await;
    let team = backend
        .post(
            "/teams",
            json!({
                "projectId": project["id"],
                "name": "连接恢复组",
                "autoWorktree": false,
                "members": [
                    {"displayName": "统筹", "agent": "shell"},
                    {"displayName": "成员", "agent": "shell"},
                ],
            }),
        )
        .await;
    let team_id = team["id"].as_str().unwrap().to_string();
    let leader_placeholder = team["members"][0]["sessionId"]
        .as_str()
        .unwrap()
        .to_string();
    let woke = backend
        .post(
            &format!("/teams/{team_id}/members/{leader_placeholder}/wake"),
            json!({}),
        )
        .await;
    let leader_id = woke["sessionId"].as_str().unwrap().to_string();

    let owner_key = "mac-installation-01";
    let page_1 = "tab-page-01";
    let page_2 = "tab-page-02";

    // 1. 原裝置連上統籌會話串流並取得輸入權，接著串流斷線（輸入權保留給離線的原安裝）。
    let mut ws1 = backend
        .attach(
            &leader_id,
            0,
            json!({"ownerKey": owner_key, "page": page_1, "acquire": true}),
        )
        .await;
    let (_, control1) = attached(&mut ws1).await;
    assert_eq!(control1["mine"], true);
    drop(ws1);

    // 等後端處理完串流斷開（controller 清空、轉為離線保留）。
    let client = reqwest::Client::new();
    let send_team = |addr: &str, token: &str, body: Value| {
        let url = format!("http://{addr}/api/v1/teams/{team_id}/messages");
        let token = token.to_string();
        let client = client.clone();
        async move {
            let resp = client
                .post(url)
                .bearer_auth(token)
                .header("content-type", "application/json")
                .body(body.to_string())
                .send()
                .await
                .unwrap();
            let status = resp.status().as_u16();
            let val: Value = serde_json::from_slice(&resp.bytes().await.unwrap()).unwrap();
            (status, val)
        }
    };

    // 共用同一把 token 的另一個安裝必須被拒絕（確認串流已進入離線保留狀態）。
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let (status, body) = send_team(
            &backend.inner.address,
            &backend.tokens[0],
            json!({"text": "别台试探", "ownerKey": "other-install", "page": "other-page"}),
        )
        .await;
        if status == 409 && body["error"].as_str().unwrap_or_default().contains("保留") {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "等待離線保留狀態逾時：{status} {body}"
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    // 另一把憑據帶著相同 ownerKey 亦必須拒絕。
    let (status_other_cred, _) = send_team(
        &backend.inner.address,
        &backend.tokens[1],
        json!({"text": "他凭据试探", "ownerKey": owner_key, "page": page_2}),
    )
    .await;
    assert_eq!(status_other_cred, 409);

    // 同一台裝置、同一個安裝（即使頁面重新整理換了 page，串流尚未接回）直接經 HTTP 送出統籌訊息應放行！
    let (status_same, ok_body) = send_team(
        &backend.inner.address,
        &backend.tokens[0],
        json!({"text": "离线保留期间同一装置直接送出", "ownerKey": owner_key, "page": page_2}),
    )
    .await;
    assert_eq!(
        status_same, 200,
        "原控制裝置離線保留期間送出應放行：{ok_body}"
    );

    // 2. 執行內核重新啟動（保管程序讓統籌會話保持執行）：重啟後記憶中的輸入權清空。
    backend.inner.restart_with(|_, _| {});

    // 串流重連之前首次 HTTP 送出：回 409「尚未取得输入权」（不得誤報「另一台设备」）。
    let (status_after_restart, err_after_restart) = send_team(
        &backend.inner.address,
        &backend.tokens[0],
        json!({"text": "重启后第一条", "ownerKey": owner_key, "page": page_2}),
    )
    .await;
    assert_eq!(status_after_restart, 409);
    let err_msg = err_after_restart["error"].as_str().unwrap_or_default();
    assert!(
        err_msg.contains("尚未取得") && !err_msg.contains("另一台设备"),
        "重啟後無其他裝置時不應提示另一台設備：{err_after_restart}"
    );

    // 用戶端自動重連串流（帶 acquire: true）立即取回輸入權，重送同一則訊息立即成功。
    let mut ws2 = backend
        .attach(
            &leader_id,
            0,
            json!({"ownerKey": owner_key, "page": page_2, "acquire": true}),
        )
        .await;
    let (_, control2) = attached(&mut ws2).await;
    assert_eq!(
        control2["mine"], true,
        "重啟後重連應立即取回輸入權：{control2}"
    );

    let (status_resent, resent_body) = send_team(
        &backend.inner.address,
        &backend.tokens[0],
        json!({"text": "重启后第一条", "ownerKey": owner_key, "page": page_2}),
    )
    .await;
    assert_eq!(
        status_resent, 200,
        "重連取回輸入權後重送應成功：{resent_body}"
    );
}
