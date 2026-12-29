#![cfg(unix)]

use crate::common::{until_match, TestBackend};
use futures_util::SinkExt;
use reqwest::{RequestBuilder, Response, StatusCode};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message};

fn with_json(builder: RequestBuilder, body: &Value) -> RequestBuilder {
    builder
        .header("Content-Type", "application/json")
        .body(serde_json::to_vec(body).unwrap())
}

async fn parse_json(resp: Response) -> Value {
    let bytes = resp.bytes().await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

async fn wait_session_not_running(
    client: &reqwest::Client,
    backend: &TestBackend,
    token: &str,
    sid: &str,
) {
    for _ in 0..200 {
        let list = parse_json(
            client
                .get(backend.api("/sessions"))
                .bearer_auth(token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        let still_running = list
            .as_array()
            .and_then(|arr| arr.iter().find(|item| item["id"].as_str() == Some(sid)))
            .is_some_and(|item| item["status"].as_str() == Some("running"));
        if !still_running {
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    panic!("session {sid} did not exit running state after terminate");
}

fn init_git_repo(dir: &Path) {
    for args in [
        &["init", "-q", "-b", "main"][..],
        &["config", "user.name", "test"][..],
        &["config", "user.email", "test@example.com"][..],
    ] {
        let status = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .status()
            .unwrap();
        assert!(status.success());
    }
    fs::write(dir.join("README.md"), "# demo\n").unwrap();
    for args in [
        &["add", "README.md"][..],
        &["commit", "-q", "-m", "init"][..],
    ] {
        let status = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .status()
            .unwrap();
        assert!(status.success());
    }
}

fn scan_dir_for_forbidden_needles(root: &Path, needles: &[&[u8]]) -> Vec<String> {
    let mut hits = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                stack.push(path);
            } else if meta.is_file() {
                if let Ok(bytes) = fs::read(&path) {
                    for needle in needles {
                        if !needle.is_empty()
                            && bytes.windows(needle.len()).any(|win| win == *needle)
                        {
                            hits.push(format!(
                                "{} matched {:?}",
                                path.display(),
                                String::from_utf8_lossy(needle)
                            ));
                        }
                    }
                }
            }
        }
    }
    hits
}

#[tokio::test]
async fn end_to_end_secret_env_lifecycle_zero_leakage_and_subdir_isolation() {
    let mut backend = TestBackend::start();
    let project_dir = tempfile::tempdir().unwrap();
    init_git_repo(project_dir.path());

    // 預先放置：範本檔 `.env.example`、既有未忽略環境檔 `.env.staging`（0644，含既有私密值）、以及子目錄 `sub/`。
    let existing_canary = "EXISTING_CANARY_DO_NOT_RETURN_991122";
    fs::write(
        project_dir.path().join(".env.example"),
        "EXAMPLE_KEY=demo\n",
    )
    .unwrap();
    fs::write(
        project_dir.path().join(".env.staging"),
        format!(
            "# staging\nSTAGING_URL=https://staging.example.com\nOLD_SECRET={existing_canary}\n"
        ),
    )
    .unwrap();
    fs::set_permissions(
        project_dir.path().join(".env.staging"),
        fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    fs::create_dir_all(project_dir.path().join("sub")).unwrap();

    let client = reqwest::Client::new();
    let auth = format!("Bearer {}", backend.token);

    // 1. `/info` 在 Unix 上宣告 `capabilities.secretEnv == true`。
    let info = parse_json(
        client
            .get(backend.api("/info"))
            .header("Authorization", &auth)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(info["capabilities"]["secretEnv"], json!(true));

    let proj = parse_json(
        with_json(
            client
                .post(backend.api("/projects"))
                .header("Authorization", &auth),
            &json!({
                "name": "secret-demo",
                "path": project_dir.path().to_str().unwrap(),
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let proj_id = proj["id"].as_str().unwrap();

    let sess = parse_json(
        with_json(
            client
                .post(backend.api("/sessions"))
                .header("Authorization", &auth),
            &json!({
                "projectId": proj_id,
                "agent": "shell",
                "args": [],
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let sid = sess["id"].as_str().unwrap();

    // 2. 查詢接口只回傳檔名、鍵名與 othersReadable，絕不回傳任何既有值，也不列出 `.env.example` 範本。
    let query_resp = client
        .get(backend.api(&format!("/sessions/{sid}/secret-env")))
        .header("Authorization", &auth)
        .send()
        .await
        .unwrap();
    assert_eq!(query_resp.status(), StatusCode::OK);
    assert_eq!(
        query_resp
            .headers()
            .get("cache-control")
            .and_then(|v| v.to_str().ok()),
        Some("no-store")
    );
    let query_text = query_resp.text().await.unwrap();
    assert!(!query_text.contains(existing_canary));
    let query_json: Value = serde_json::from_str(&query_text).unwrap();
    assert_eq!(query_json["available"], json!(true));
    assert_eq!(query_json["isGit"], json!(true));
    let files = query_json["files"].as_array().unwrap();
    let file_names: Vec<&str> = files.iter().map(|f| f["name"].as_str().unwrap()).collect();
    assert_eq!(file_names, vec![".env", ".env.staging"]);
    assert_eq!(files[0]["othersReadable"], json!(false));
    assert_eq!(files[1]["keys"], json!(["STAGING_URL", "OLD_SECRET"]));
    assert_eq!(files[1]["ignored"], json!(false));
    assert_eq!(files[1]["othersReadable"], json!(true));

    // 3. 測試各種失敗／格式錯誤（含損壞 JSON 本文）絕不在回應或日誌回顯私密內容、長度或雜湊。
    let rejected_canary = "REJECTED_CANARY_NEVER_ECHO_554433";
    let mut all_responses = vec![query_text];

    let bad_json_resp = client
        .post(backend.api(&format!("/sessions/{sid}/secret-env")))
        .header("Authorization", &auth)
        .header("Content-Type", "application/json")
        .body(format!(
            "{{\"file\":\".env\",\"name\":\"API_KEY\",\"expect\":\"add\",\"value\":{rejected_canary}}}"
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(bad_json_resp.status(), StatusCode::BAD_REQUEST);
    all_responses.push(bad_json_resp.text().await.unwrap());

    // 單引號、範本檔、子目錄路徑、危險系統變數、未勾選 gitignore、expect 不符。
    for bad_body in [
        json!({"file": ".env", "name": "API_KEY", "expect": "add", "value": format!("{rejected_canary}'bad"), "addToGitignore": true}),
        json!({"file": ".env.example", "name": "API_KEY", "expect": "add", "value": rejected_canary, "addToGitignore": true}),
        json!({"file": "sub/.env", "name": "API_KEY", "expect": "add", "value": rejected_canary, "addToGitignore": true}),
        json!({"file": ".env", "name": "LD_PRELOAD", "expect": "add", "value": rejected_canary, "addToGitignore": true}),
        json!({"file": ".env", "name": "API_KEY", "expect": "add", "value": rejected_canary, "addToGitignore": false}),
        json!({"file": ".env", "name": "API_KEY", "expect": "replace", "value": rejected_canary, "addToGitignore": true}),
    ] {
        let resp = with_json(
            client
                .post(backend.api(&format!("/sessions/{sid}/secret-env")))
                .header("Authorization", &auth),
            &bad_body,
        )
        .send()
        .await
        .unwrap();
        assert!(!resp.status().is_success());
        all_responses.push(resp.text().await.unwrap());
    }

    // 4. 正式寫入（新增與覆寫），使用高辨識度假金鑰。
    let saved_canary_1 = "SAVED_CANARY_ALPHA_NO_LEAK_1122334455";
    let saved_canary_2 = "SAVED_CANARY_BETA_NO_LEAK_6677889900";

    let add_resp = with_json(
        client
            .post(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "add",
            "value": format!("  {saved_canary_1}\n"),
            "addToGitignore": true,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(add_resp.status(), StatusCode::OK);
    let add_text = add_resp.text().await.unwrap();
    let add_json: Value = serde_json::from_str(&add_text).unwrap();
    assert_eq!(
        add_json,
        json!({
            "status": "added",
            "file": ".env",
            "name": "OPENAI_API_KEY",
        })
    );
    all_responses.push(add_text);

    // 新建的 `.env` 為 0600，因此再查詢時 `.env` 的 othersReadable 為 false。
    let q_after_add = parse_json(
        client
            .get(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(q_after_add["files"][0]["othersReadable"], json!(false));

    // 已存在 OPENAI_API_KEY 時若仍送 expect="add"，必須回 409 key_state_changed 且不覆寫原值。
    let stale_add_resp = with_json(
        client
            .post(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "add",
            "value": rejected_canary,
            "addToGitignore": false,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(stale_add_resp.status(), StatusCode::CONFLICT);
    let stale_add_text = stale_add_resp.text().await.unwrap();
    let stale_add_json: Value = serde_json::from_str(&stale_add_text).unwrap();
    assert_eq!(stale_add_json["code"], json!("key_state_changed"));
    all_responses.push(stale_add_text);

    let rep_resp = with_json(
        client
            .post(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "replace",
            "value": saved_canary_2,
            "addToGitignore": false,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(rep_resp.status(), StatusCode::OK);
    let rep_text = rep_resp.text().await.unwrap();
    let rep_json: Value = serde_json::from_str(&rep_text).unwrap();
    assert_eq!(
        rep_json,
        json!({
            "status": "replaced",
            "file": ".env",
            "name": "OPENAI_API_KEY",
        })
    );
    all_responses.push(rep_text);

    // 寫在專案根目錄 `.env`，而非子目錄 `sub/.env`，且 `.tap-code/tmp` 被 Git 忽略、無殘留檔。
    assert_eq!(
        fs::read_to_string(project_dir.path().join(".env")).unwrap(),
        format!("OPENAI_API_KEY={saved_canary_2}\n")
    );
    assert!(!project_dir.path().join("sub/.env").exists());
    assert!(fs::read_to_string(project_dir.path().join(".gitignore"))
        .unwrap()
        .contains("/.env"));
    assert!(project_dir.path().join(".tap-code/.gitignore").is_file());
    assert_eq!(
        fs::read_dir(project_dir.path().join(".tap-code/tmp"))
            .unwrap()
            .count(),
        0
    );

    // 讀取 `/logs` API 回應一併納入檢查。
    let logs_resp = client
        .get(backend.api("/logs"))
        .header("Authorization", &auth)
        .send()
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    all_responses.push(logs_resp);

    // 5. 結束會話後：寫入必須回 409 session_ended，查詢回 available=false。
    let term_resp = client
        .post(backend.api(&format!("/sessions/{sid}/terminate")))
        .header("Authorization", &auth)
        .send()
        .await
        .unwrap();
    assert!(term_resp.status().is_success());
    wait_session_not_running(&client, &backend, &backend.token, sid).await;

    let ended_post = with_json(
        client
            .post(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "replace",
            "value": rejected_canary,
            "addToGitignore": false,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(ended_post.status(), StatusCode::CONFLICT);
    let ended_post_text = ended_post.text().await.unwrap();
    let ended_post_json: Value = serde_json::from_str(&ended_post_text).unwrap();
    assert_eq!(ended_post_json["code"], json!("session_ended"));
    all_responses.push(ended_post_text);

    let ended_get = parse_json(
        client
            .get(backend.api(&format!("/sessions/{sid}/secret-env")))
            .header("Authorization", &auth)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(ended_get["available"], json!(false));

    backend.stop();

    let sha1 = format!("{:x}", Sha256::digest(saved_canary_1.as_bytes()));
    let sha2 = format!("{:x}", Sha256::digest(saved_canary_2.as_bytes()));
    let sha_rej = format!("{:x}", Sha256::digest(rejected_canary.as_bytes()));
    let forbidden_strings = [
        saved_canary_1,
        saved_canary_2,
        rejected_canary,
        existing_canary,
        &sha1[..16],
        &sha2[..16],
        &sha_rej[..16],
        "SAVED_CANARY_",
        "REJECTED_CANARY_",
    ];

    for resp_body in &all_responses {
        for needle in &forbidden_strings {
            assert!(
                !resp_body.contains(needle),
                "HTTP response leaked {needle}: {resp_body}"
            );
        }
    }

    let needle_bytes: Vec<&[u8]> = forbidden_strings.iter().map(|s| s.as_bytes()).collect();
    let data_hits = scan_dir_for_forbidden_needles(backend.data.path(), &needle_bytes);
    assert!(
        data_hits.is_empty(),
        "data_dir leaked secret values (logs/DB/WAL/replay): {data_hits:?}"
    );
}

#[tokio::test]
async fn enforces_input_control_rejects_relay_legacy_relay_worktree_removal_and_pool_shares() {
    let server_b = TestBackend::start();
    let server_a = TestBackend::start();
    let project_dir = tempfile::tempdir().unwrap();
    init_git_repo(project_dir.path());
    fs::write(project_dir.path().join(".gitignore"), "/.env\n").unwrap();

    let client = reqwest::Client::new();
    let token_b1 = server_b.token.clone();
    let token_b2 = server_b.create_token();

    let proj = parse_json(
        with_json(
            client
                .post(server_b.api("/projects"))
                .bearer_auth(&token_b1),
            &json!({
                "name": "ctrl-proj",
                "path": project_dir.path().to_str().unwrap(),
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let proj_id = proj["id"].as_str().unwrap();

    let sess = parse_json(
        with_json(
            client
                .post(server_b.api("/sessions"))
                .bearer_auth(&token_b1),
            &json!({
                "projectId": proj_id,
                "agent": "shell",
                "args": [],
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let sid = sess["id"].as_str().unwrap();

    // 1. 裝置 1 連上 WebSocket 串流並取得輸入權；裝置 2 嘗試寫入 `.env` 必須回 409 input_control_required。
    let ws_url = format!("ws://{}/api/v1/sessions/{sid}/stream", server_b.address);
    let mut ws_req = ws_url.into_client_request().unwrap();
    ws_req.headers_mut().insert(
        "Origin",
        format!("http://{}", server_b.address).parse().unwrap(),
    );
    let (mut ws, _) = tokio_tungstenite::connect_async(ws_req).await.unwrap();
    ws.send(Message::Text(
        json!({
            "type": "auth",
            "token": token_b1,
            "client": "Device-1",
            "page": "page-dev-1",
            "ownerKey": "owner-dev-1",
            "acquire": true,
        })
        .to_string()
        .into(),
    ))
    .await
    .unwrap();
    until_match(&mut ws, "control", |msg| msg["mine"] == json!(true)).await;

    let denied_other_dev = with_json(
        client
            .post(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(&token_b2),
        &json!({
            "file": ".env",
            "name": "STRIPE_SECRET_KEY",
            "expect": "add",
            "value": "FAKE_OTHER_DEVICE_KEY",
            "page": "page-dev-2",
            "ownerKey": "owner-dev-2",
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(denied_other_dev.status(), StatusCode::CONFLICT);
    let denied_body = parse_json(denied_other_dev).await;
    assert_eq!(denied_body["code"], json!("input_control_required"));
    assert!(!project_dir.path().join(".env").exists());

    // 握有輸入權的裝置 1 可成功寫入。
    let allowed_dev1 = with_json(
        client
            .post(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(&token_b1),
        &json!({
            "file": ".env",
            "name": "STRIPE_SECRET_KEY",
            "expect": "add",
            "value": "FAKE_DEV1_KEY_OK",
            "page": "page-dev-1",
            "ownerKey": "owner-dev-1",
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(allowed_dev1.status(), StatusCode::OK);
    let _ = ws.close(None).await;

    // 2. 多伺服器中轉（Server A -> Server B）、偽造中轉標頭、以及不帶中轉標頭的「舊版中轉裝置憑據」
    //    在 GET 與 POST 皆必須以 403 direct_connection_required 拒絕。
    let added_srv = parse_json(
        with_json(
            client
                .post(server_a.api("/servers"))
                .bearer_auth(&server_a.token),
            &json!({
                "name": "remote-b",
                "url": server_b.url(),
                "token": &token_b1,
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let srv_id = added_srv["id"].as_str().unwrap();

    let relay_canary = "RELAY_CANARY_MUST_NEVER_PASS_332211";
    let relay_get = client
        .get(server_a.api(&format!("/servers/{srv_id}/api/sessions/{sid}/secret-env")))
        .bearer_auth(&server_a.token)
        .send()
        .await
        .unwrap();
    assert_eq!(relay_get.status(), StatusCode::FORBIDDEN);

    let relay_post = with_json(
        client
            .post(server_a.api(&format!("/servers/{srv_id}/api/sessions/{sid}/secret-env")))
            .bearer_auth(&server_a.token),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "add",
            "value": relay_canary,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(relay_post.status(), StatusCode::FORBIDDEN);
    let relay_post_json = parse_json(relay_post).await;
    assert_eq!(relay_post_json["code"], json!("direct_connection_required"));

    let header_relay_post = with_json(
        client
            .post(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(&token_b1)
            .header("x-tap-code-relay", "1"),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "add",
            "value": relay_canary,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(header_relay_post.status(), StatusCode::FORBIDDEN);

    // 建立舊版中轉委託裝置憑據（名稱以「 上的 Tap-Code」結尾、請求不帶中轉標頭）：GET 與 POST 都必須拒絕。
    let legacy_device = parse_json(
        with_json(
            client.post(server_b.api("/devices")).bearer_auth(&token_b1),
            &json!({
                "name": "peer-box 上的 Tap-Code",
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let legacy_secret = legacy_device["secret"].as_str().unwrap();

    let legacy_get = client
        .get(server_b.api(&format!("/sessions/{sid}/secret-env")))
        .bearer_auth(legacy_secret)
        .send()
        .await
        .unwrap();
    assert_eq!(legacy_get.status(), StatusCode::FORBIDDEN);
    assert_eq!(
        parse_json(legacy_get).await["code"],
        json!("direct_connection_required")
    );

    let legacy_post = with_json(
        client
            .post(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(legacy_secret),
        &json!({
            "file": ".env",
            "name": "OPENAI_API_KEY",
            "expect": "add",
            "value": relay_canary,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(legacy_post.status(), StatusCode::FORBIDDEN);
    assert_eq!(
        parse_json(legacy_post).await["code"],
        json!("direct_connection_required")
    );
    assert!(!fs::read_to_string(project_dir.path().join(".env"))
        .unwrap()
        .contains(relay_canary));

    // 3. 帶工作樹記錄的會話：工作樹寫入只落入工作樹目錄；工作樹目錄不存在或已標記移除時，
    //    GET 與 POST 一律以 409 worktree_missing 拒絕，絕不退回寫入原專案根目錄。
    let wt_sess = parse_json(
        with_json(
            client
                .post(server_b.api("/sessions"))
                .bearer_auth(&token_b1),
            &json!({
                "projectId": proj_id,
                "agent": "shell",
                "args": [],
                "worktree": {
                    "name": "wt-secret-check",
                    "base": "main",
                },
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let wt_sid = wt_sess["id"].as_str().unwrap();
    let wt_path = PathBuf::from(wt_sess["worktree"]["path"].as_str().unwrap());
    assert!(wt_path.is_dir());

    let wt_ok = with_json(
        client
            .post(server_b.api(&format!("/sessions/{wt_sid}/secret-env")))
            .bearer_auth(&token_b1),
        &json!({
            "file": ".env",
            "name": "WT_ONLY_KEY",
            "expect": "add",
            "value": "FAKE_WT_ONLY_0000",
            "addToGitignore": true,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(wt_ok.status(), StatusCode::OK);
    assert!(wt_path.join(".env").is_file());
    assert!(
        !fs::read_to_string(project_dir.path().join(".env"))
            .unwrap()
            .contains("WT_ONLY_KEY"),
        "工作樹會話寫入不得落在原專案目錄"
    );

    // 3a. 執行中工作樹目錄在磁碟上消失：GET 與 POST 均回 409 worktree_missing，原專案目錄不受影響。
    let base_env_before = fs::read_to_string(project_dir.path().join(".env")).unwrap();
    fs::remove_dir_all(&wt_path).unwrap();

    let wt_missing_post = with_json(
        client
            .post(server_b.api(&format!("/sessions/{wt_sid}/secret-env")))
            .bearer_auth(&token_b1),
        &json!({
            "file": ".env",
            "name": "SHOULD_NEVER_FALLBACK",
            "expect": "add",
            "value": "FAKE_NO_FALLBACK_0000",
            "addToGitignore": false,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(wt_missing_post.status(), StatusCode::CONFLICT);
    assert_eq!(
        parse_json(wt_missing_post).await["code"],
        json!("worktree_missing")
    );
    assert_eq!(
        fs::read_to_string(project_dir.path().join(".env")).unwrap(),
        base_env_before
    );

    // 3b. 另建一個工作樹會話，結束後透過 API 正式移除工作樹（`removed_at` 已設置）：即使會話仍帶 worktree 記錄，
    //     亦必須回 409 worktree_missing，不得因 `!worktree.live()` 而退回原專案目錄。
    let wt_sess2 = parse_json(
        with_json(
            client
                .post(server_b.api("/sessions"))
                .bearer_auth(&token_b1),
            &json!({
                "projectId": proj_id,
                "agent": "shell",
                "args": [],
                "worktree": {
                    "name": "wt-removed-record",
                    "base": "main",
                },
            }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    let wt_sid2 = wt_sess2["id"].as_str().unwrap();
    let _ = client
        .post(server_b.api(&format!("/sessions/{wt_sid2}/terminate")))
        .bearer_auth(&token_b1)
        .send()
        .await
        .unwrap();
    wait_session_not_running(&client, &server_b, &token_b1, wt_sid2).await;
    let del_wt = client
        .delete(server_b.api(&format!("/sessions/{wt_sid2}/worktree")))
        .bearer_auth(&token_b1)
        .send()
        .await
        .unwrap();
    assert!(
        del_wt.status().is_success(),
        "remove worktree failed: {}",
        del_wt.text().await.unwrap()
    );

    let wt_removed_get = client
        .get(server_b.api(&format!("/sessions/{wt_sid2}/secret-env")))
        .bearer_auth(&token_b1)
        .send()
        .await
        .unwrap();
    assert_eq!(wt_removed_get.status(), StatusCode::CONFLICT);
    assert_eq!(
        parse_json(wt_removed_get).await["code"],
        json!("worktree_missing")
    );

    let wt_removed_post = with_json(
        client
            .post(server_b.api(&format!("/sessions/{wt_sid2}/secret-env")))
            .bearer_auth(&token_b1),
        &json!({
            "file": ".env",
            "name": "SHOULD_NEVER_FALLBACK_2",
            "expect": "add",
            "value": "FAKE_NO_FALLBACK_1111",
            "addToGitignore": false,
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(wt_removed_post.status(), StatusCode::CONFLICT);
    assert_eq!(
        parse_json(wt_removed_post).await["code"],
        json!("worktree_missing")
    );
    assert_eq!(
        fs::read_to_string(project_dir.path().join(".env")).unwrap(),
        base_env_before
    );

    // 4. 將該專案建立為核心池共享資料夾後，查詢回 available=false 且寫入回 403 pool_share_rejected。
    let share_resp = with_json(
        client
            .post(server_b.api("/pool/shares"))
            .bearer_auth(&token_b1),
        &json!({
            "path": project_dir.path().to_str().unwrap(),
            "name": "shared-ctrl-proj",
        }),
    )
    .send()
    .await
    .unwrap();
    assert!(
        share_resp.status().is_success(),
        "create share failed: {}",
        share_resp.text().await.unwrap()
    );

    let q_after_share = parse_json(
        client
            .get(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(&token_b1)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(q_after_share["available"], json!(false));

    let w_after_share = with_json(
        client
            .post(server_b.api(&format!("/sessions/{sid}/secret-env")))
            .bearer_auth(&token_b1),
        &json!({
            "file": ".env",
            "name": "AFTER_SHARE_KEY",
            "expect": "add",
            "value": "FAKE_SHOULD_REJECT",
            "page": "page-dev-1",
            "ownerKey": "owner-dev-1",
        }),
    )
    .send()
    .await
    .unwrap();
    assert_eq!(w_after_share.status(), StatusCode::FORBIDDEN);
    let w_json = parse_json(w_after_share).await;
    assert_eq!(w_json["code"], json!("pool_share_rejected"));

    let _ = client
        .post(server_b.api(&format!("/sessions/{sid}/terminate")))
        .bearer_auth(&token_b1)
        .send()
        .await;
    let _ = client
        .post(server_b.api(&format!("/sessions/{wt_sid}/terminate")))
        .bearer_auth(&token_b1)
        .send()
        .await;
}
