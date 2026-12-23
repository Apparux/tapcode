//! 終端會話在沒有 SHELL 的服務環境裡照樣具備行編輯與命令歷史：systemd 的系統服務沒設 `User=` 時不給 SHELL，以前終端落到 /bin/sh（Debian 上是 dash），鍵帽列的 ↑
//! 只印出 `^[[A`。用真的 tap-code-server（環境裡拿掉 SHELL）開一個終端會話，像輸入卡一樣送兩條命令，再像鍵帽列一樣送
//! ↑（`ESC [ A`）兩次、↓ 一次，畫面上依序叫出上一條、再上一條、回到下一條命令。

use crate::common;

use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;

type Socket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// 測試用的後端：暫時的資料目錄，環境裡沒有 SHELL（跟 systemd 的系統服務一樣）；結束時收掉後端與保管程序。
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
        let inner = common::TestBackend::start_with(|cmd, _| {
            cmd.env_remove("SHELL");
        });
        Self { inner }
    }

    async fn post(&self, path: &str, body: Value) -> Value {
        let response = reqwest::Client::new()
            .post(self.inner.api(path))
            .bearer_auth(&self.inner.token)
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
}

/// 一直讀到條件成立：JSON 交給 `done` 判斷，終端輸出（0x11、8 位元組序號、內容）接在 `output` 後面。最多等 15 秒
/// （後端一直有別的訊息時也不會卡住）。
async fn until(socket: &mut Socket, output: &mut String, done: impl Fn(&Value, &str) -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    let mut seen = Vec::new();
    // 要等的輸出可能在前一次等候時就到了。
    if done(&Value::Null, output) {
        return;
    }
    loop {
        let message = tokio::time::timeout_at(deadline, socket.next())
            .await
            .unwrap_or_else(|_| panic!("等候超时，收到：{seen:?}，终端输出：{output:?}"))
            .expect("连接已关闭")
            .unwrap();
        let value = match message {
            Message::Binary(frame) if frame.len() >= 9 && frame[0] == 0x11 => {
                output.push_str(&String::from_utf8_lossy(&frame[9..]));
                Value::Null
            }
            Message::Text(text) => serde_json::from_str(text.as_str()).unwrap(),
            _ => continue,
        };
        if !value.is_null() {
            seen.push(value.clone());
        }
        if done(&value, output) {
            return;
        }
    }
}

/// 送按鍵（鍵帽列：0x01、4 位元組的編號、內容），等後端確認已寫入。
async fn key(socket: &mut Socket, output: &mut String, id: u32, keys: &str) {
    let mut frame = vec![1];
    frame.extend_from_slice(&id.to_be_bytes());
    frame.extend_from_slice(keys.as_bytes());
    socket.send(Message::Binary(frame.into())).await.unwrap();
    until(socket, output, |value, _| {
        value["id"] == id && value["type"] == "input_ack"
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn the_up_key_recalls_the_previous_command_without_a_shell_variable() {
    // 執行測試的使用者的登入殼層要有行編輯（bash、zsh）；容器裡登入殼層是 sh 的不測。
    let login = tap_code_server::account::login_shell().unwrap_or_default();
    if !(login.ends_with("bash") || login.ends_with("zsh")) {
        eprintln!("登入殼層是 {login:?}，略過");
        return;
    }
    let backend = Backend::start();
    let workspace = tempfile::tempdir().unwrap();
    let project = backend
        .post(
            "/projects",
            json!({"name":"命令历史","path":workspace.path().to_str().unwrap()}),
        )
        .await;
    let session = backend
        .post(
            "/sessions",
            json!({"projectId": project["id"], "agent": "shell", "args": [], "cols": 80, "rows": 24}),
        )
        .await;
    let id = session["id"].as_str().unwrap().to_string();
    let (mut socket, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{id}/stream",
        backend.address
    ))
    .await
    .unwrap();
    let auth = json!({"type":"auth","token":backend.token,"after":0,"client":"测试"});
    socket
        .send(Message::Text(auth.to_string().into()))
        .await
        .unwrap();
    let mut output = String::new();
    until(&mut socket, &mut output, |value, _| {
        value["type"] == "status"
    })
    .await;
    socket
        .send(Message::Text(json!({"type":"acquire"}).to_string().into()))
        .await
        .unwrap();
    until(&mut socket, &mut output, |value, _| {
        value["type"] == "control" && value["mine"] == true
    })
    .await;

    // 輸入卡送出的兩條命令（貼上再按回車），等輸出出現（命令裡寫算式，輸出跟回顯的命令分得開）。
    for (number, word, value) in [(1, "first", 2), (2, "second", 3)] {
        let submit = json!({
            "type": "submit",
            "id": number,
            "text": format!("echo {word}-$(({value}-0))"),
            "enter": true,
        });
        socket
            .send(Message::Text(submit.to_string().into()))
            .await
            .unwrap();
        let printed = format!("{word}-{value}\r\n");
        until(&mut socket, &mut output, |_, out| out.contains(&printed)).await;
    }

    // 鍵帽列的 ↑：叫出上一條命令（不是印出 ^[[A）。
    let before = output.len();
    key(&mut socket, &mut output, 3, "\x1b[A").await;
    until(&mut socket, &mut output, |_, out| {
        out[before..].contains("echo second-$((3-0))")
    })
    .await;
    assert!(
        !output[before..].contains("^[[A"),
        "{:?}",
        &output[before..]
    );
    // 再按一次 ↑ 是更早的那一條（只重畫改了的字）、↓ 回到下一條。
    let before = output.len();
    key(&mut socket, &mut output, 4, "\x1b[A").await;
    until(&mut socket, &mut output, |_, out| {
        out[before..].contains("first")
    })
    .await;
    let before = output.len();
    key(&mut socket, &mut output, 5, "\x1b[B").await;
    until(&mut socket, &mut output, |_, out| {
        out[before..].contains("second")
    })
    .await;
    assert!(!output.contains("^[["), "{output:?}");
}
