//! 退路卡片送鍵（`POST /api/v1/sessions/{id}/screen/input`）的 HTTP 整合測試：會話不在 404；沒有指定或同時指定
//! 鍵與文字、認不得的鍵、帶換行的文字 400（格式先驗，不碰終端）；少了代數 422；另一頁持有輸入權時沒帶那一頁的請求 409
//! `input_control_required`；持有輸入權的那一頁、但 CLI 不在等你 409 `screen_not_waiting`。核對指紋、代數與一次一鍵在
//! sessions.rs 的單元測試。
#![cfg(unix)]

use crate::common;

use futures_util::SinkExt;
use reqwest::Method;
use serde_json::{json, Value};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use tokio_tungstenite::tungstenite::Message;

struct Backend {
    inner: common::TestBackend,
    home: tempfile::TempDir,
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
            let bin = data_dir.join(".test-bin");
            fs::create_dir_all(&home).unwrap();
            fs::create_dir_all(&bin).unwrap();
            // 假的 agy：回應 --version，之後停著不動（不寫任何畫面）。
            let script = bin.join("agy");
            fs::write(
                &script,
                "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"1.5.26\"; exit 0; fi\nexec /bin/sh -c 'trap \"exit 0\" TERM HUP INT; while :; do sleep 1; done'\n",
            )
            .unwrap();
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
            let path_env = format!(
                "{}:{}",
                bin.display(),
                std::env::var("PATH").unwrap_or_default()
            );
            cmd.env("HOME", &home)
                .env("PATH", path_env)
                .env("TAP_CODE_HOLD", "0");
        });
        let home = tempfile::tempdir_in(inner.data_dir()).unwrap();
        Self { inner, home }
    }

    async fn call(&self, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut request = reqwest::Client::new()
            .request(method, self.inner.api(path))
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
            serde_json::from_slice(&bytes)
                .unwrap_or_else(|_| Value::String(String::from_utf8_lossy(&bytes).into_owned())),
        )
    }
}

#[tokio::test]
async fn screen_input_status_codes() {
    let backend = Backend::start();
    let project_dir = backend.home.path().join("demo");
    fs::create_dir_all(&project_dir).unwrap();
    let (code, project) = backend
        .call(
            Method::POST,
            "/projects",
            Some(json!({ "name": "demo", "path": project_dir.to_str().unwrap() })),
        )
        .await;
    assert_eq!(code, 201, "create project: {project}");
    let (code, session) = backend
        .call(
            Method::POST,
            "/sessions",
            Some(json!({ "projectId": project["id"], "agent": "agy", "args": [] })),
        )
        .await;
    assert_eq!(code, 201, "launch agy: {session}");
    let id = session["id"].as_str().unwrap().to_string();
    let path = format!("/sessions/{id}/screen/input");

    let (code, _) = backend
        .call(
            Method::POST,
            "/sessions/not-a-session/screen/input",
            Some(json!({ "fingerprint": "x", "generation": 1, "key": "esc" })),
        )
        .await;
    assert_eq!(code, 404);

    for body in [
        json!({ "fingerprint": "x", "generation": 1 }),
        json!({ "fingerprint": "x", "generation": 1, "key": "esc", "text": "y" }),
        json!({ "fingerprint": "x", "generation": 1, "key": "ctrl+c" }),
        json!({ "fingerprint": "x", "generation": 1, "text": "a\nb" }),
        json!({ "fingerprint": "x", "generation": 1, "text": "a\u{1b}[A" }),
        // 選項不能與按鍵一起送；選項要先輸入的文字同樣不得含換行。
        json!({ "fingerprint": "x", "generation": 1, "choice": 0, "key": "esc" }),
        json!({ "fingerprint": "x", "generation": 1, "choice": 0, "text": "a\nb" }),
    ] {
        let (code, reply) = backend.call(Method::POST, &path, Some(body.clone())).await;
        assert_eq!(code, 400, "{body} -> {reply}");
    }

    let (code, _) = backend
        .call(
            Method::POST,
            &path,
            Some(json!({ "fingerprint": "x", "key": "esc" })),
        )
        .await;
    assert_eq!(code, 422, "少了代數");

    // 一頁接上會話串流、取得輸入權。
    let page = "6b1f0c2a-4d3e-4f5a-9b8c-7d6e5f4a3b2c";
    let (mut socket, _) = tokio_tungstenite::connect_async(format!(
        "ws://{}/api/v1/sessions/{id}/stream",
        backend.address
    ))
    .await
    .unwrap();
    let send = |value: Value| Message::Text(value.to_string().into());
    socket
        .send(send(
            json!({ "type": "auth", "token": backend.token, "page": page, "after": 0 }),
        ))
        .await
        .unwrap();
    socket
        .send(send(json!({ "type": "acquire" })))
        .await
        .unwrap();
    // 接上時這個會話自己的串流送一次等待區域（CLI 不在等你時是 null）；會話清單只帶標記，不帶原文。
    let mut screen = None;
    common::until_json(&mut socket, "输入权", |value| {
        if value["type"] == "screen" {
            screen = Some(value.clone());
        }
        value["type"] == "control" && value["mine"] == true && screen.is_some()
    })
    .await;
    assert_eq!(screen.unwrap(), json!({ "type": "screen", "screen": null }));

    // 格式正確，但請求沒有帶持有輸入權的那一頁：不送鍵。
    let (code, reply) = backend
        .call(
            Method::POST,
            &path,
            Some(json!({ "fingerprint": "x", "generation": 1, "key": "esc" })),
        )
        .await;
    assert_eq!(code, 409, "{reply}");
    assert_eq!(reply["code"], "input_control_required");

    let window = format!("/sessions/{id}/context-window");
    let (code, reply) = backend
        .call(
            Method::PUT,
            &window,
            Some(json!({"contextWindow":500000,"applyCli":false,"page":"84443abd-8547-47c0-ad1b-113422a6e129"})),
        )
        .await;
    assert_eq!(code, 409);
    assert_eq!(reply["code"], "input_control_required");
    let (code, reply) = backend
        .call(
            Method::PUT,
            &window,
            Some(json!({"contextWindow":500000,"applyCli":false,"page":page})),
        )
        .await;
    assert_eq!(code, 200, "{reply}");
    // 持有輸入權的那一頁：通過輸入權，但 CLI 不在等你，不送。
    let (code, reply) = backend
        .call(
            Method::POST,
            &path,
            Some(json!({ "fingerprint": "x", "generation": 1, "key": "esc", "page": page })),
        )
        .await;
    assert_eq!(code, 409, "{reply}");
    assert_eq!(reply["code"], "screen_not_waiting");
    // 卡片上的選項同樣核對輸入權與等你的狀態。
    let (code, reply) = backend
        .call(
            Method::POST,
            &path,
            Some(json!({ "fingerprint": "x", "generation": 1, "choice": 0, "page": page })),
        )
        .await;
    assert_eq!(code, 409, "{reply}");
    assert_eq!(reply["code"], "screen_not_waiting");
    let _ = socket.close(None).await;

    let _ = backend
        .call(Method::POST, &format!("/sessions/{id}/terminate"), None)
        .await;
}
