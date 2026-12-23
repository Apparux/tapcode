//! 執行內核與網頁用戶端完全解耦的黑盒程序整合測試：
//! 1. 純內核啟動時（無 `app-web/`、甚至帶舊服務單元的 `--app-dir <current>/app-web`）兩個連接埠皆啟動並回傳 503 提示頁，
//!    `/api/v1/*`、`/healthz` 與 `/manage`（410 Gone）照常運作；
//! 2. 桌面迴環 WebSocket 租約（`/api/v1/system/hosted-web/lease`，完成本機校驗後）即時掛載網頁端，斷線即刻卸載回 503；
//! 3. Linux 獨立 `WebUpdater`（`/api/v1/system/web-update*`）下載、原子切換 `web-client/current` 並於同一後端 PID 內零重啟熱生效。

use std::{
    collections::HashMap,
    fs,
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    extract::{Path as UrlPath, State as AxumState},
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Router,
};
use flate2::{write::GzEncoder, Compression};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

struct GuardedChild(Child);

impl Drop for GuardedChild {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn tar_entry(out: &mut Vec<u8>, name: &str, kind: u8, data: &[u8]) {
    let mut block = [0u8; 512];
    block[..name.len()].copy_from_slice(name.as_bytes());
    block[100..108].copy_from_slice(b"0000644\0");
    block[108..116].copy_from_slice(b"0000000\0");
    block[116..124].copy_from_slice(b"0000000\0");
    block[124..136].copy_from_slice(format!("{:011o}\0", data.len()).as_bytes());
    block[136..148].copy_from_slice(b"00000000000\0");
    block[156] = kind;
    block[257..263].copy_from_slice(b"ustar\0");
    block[263..265].copy_from_slice(b"00");
    block[148..156].copy_from_slice(b"        ");
    let sum: u32 = block.iter().map(|b| u32::from(*b)).sum();
    block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    out.extend_from_slice(&block);
    out.extend_from_slice(data);
    out.resize(out.len().div_ceil(512) * 512, 0);
}

fn make_web_bundle(version: &str, build: &str) -> (Vec<u8>, String, Vec<u8>) {
    let meta = json!({
        "version": version,
        "build": build,
        "commit": "c1",
        "webTree": "w1",
        "minCore": "pre-0.0.1",
        "minCoreLevel": 1,
        "minCoreVersion": "0.1",
        "clientApiLevel": 1,
    })
    .to_string();
    let mut tar = Vec::new();
    tar_entry(&mut tar, "tap-code-web/", b'5', b"");
    tar_entry(&mut tar, "tap-code-web/app-web/", b'5', b"");
    tar_entry(
        &mut tar,
        "tap-code-web/app-web/index.html",
        b'0',
        format!("<html>standalone-{version}</html>").as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/app-web/version.json",
        b'0',
        format!(r#"{{"version":"{version}","build_number":"{build}"}}"#).as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/bridge/tap-bridge.js",
        b'0',
        b"/* b */",
    );
    tar_entry(
        &mut tar,
        "tap-code-web/plugins/default/lang-convert/plugin.json",
        b'0',
        r#"{"id":"lang-convert","name":"语言转换","version":"1.0.0","apiVersion":2,"entry":"main.js","preinstalled":true}"#.as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/plugins/default/lang-convert/main.js",
        b'0',
        b"/* p */",
    );
    tar_entry(
        &mut tar,
        "tap-code-web/themes/default/ink/theme.json",
        b'0',
        r#"{"id":"ink","name":"水墨"}"#.as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/web-release.json",
        b'0',
        meta.as_bytes(),
    );
    tar.extend_from_slice(&[0u8; 1024]);
    let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(&tar).unwrap();
    let archive = gz.finish().unwrap();
    let sum = format!("{:x}", Sha256::digest(&archive));
    (archive, sum, meta.into_bytes())
}

#[cfg(unix)]
#[tokio::test]
async fn pure_core_process_hot_swaps_web_client_and_desktop_lease_without_restart() {
    let gh_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let gh_base = format!("http://{}", gh_listener.local_addr().unwrap());
    let (archive, sum, meta) = make_web_bundle("pre-0.2.3", "910");
    let meta_name = "Tap-Code-pre-0.2.3-release.json".to_string();
    let bundle_name = "Tap-Code-pre-0.2.3-web.tar.gz".to_string();
    let sum_name = format!("{bundle_name}.sha256");

    let mut files = HashMap::new();
    files.insert(meta_name.clone(), meta.clone());
    files.insert(bundle_name.clone(), archive.clone());
    files.insert(
        sum_name.clone(),
        format!("{sum}  {bundle_name}\n").into_bytes(),
    );
    let releases = vec![json!({
        "tag_name": "app-pre-0.2.3",
        "draft": false,
        "prerelease": true,
        "html_url": format!("{gh_base}/releases/tag/app-pre-0.2.3"),
        "published_at": "2026-12-21T12:00:00Z",
        "body": "### 更新记录 / Changelog\n\n- 独立网页端免重启生效。\n  Standalone web client applies without restart.\n",
        "assets": [
            {
                "id": 1,
                "name": meta_name,
                "size": meta.len(),
                "url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-release.json"),
                "browser_download_url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-release.json"),
            },
            {
                "id": 2,
                "name": bundle_name,
                "size": archive.len(),
                "url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-web.tar.gz"),
                "browser_download_url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-web.tar.gz"),
            },
            {
                "id": 3,
                "name": sum_name,
                "size": 96,
                "url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-web.tar.gz.sha256"),
                "browser_download_url": format!("{gh_base}/files/Tap-Code-pre-0.2.3-web.tar.gz.sha256"),
            },
        ],
    })];
    let shared = Arc::new(Mutex::new((releases, files)));
    let gh_router =
        Router::new()
            .route(
                "/repos/{owner}/{repo}/releases",
                get(
                    |AxumState(st): AxumState<
                        Arc<Mutex<(Vec<Value>, HashMap<String, Vec<u8>>)>>,
                    >| async move { axum::Json(st.lock().unwrap().0.clone()) },
                ),
            )
            .route(
                "/files/{name}",
                get(
                    |AxumState(st): AxumState<
                        Arc<Mutex<(Vec<Value>, HashMap<String, Vec<u8>>)>>,
                    >,
                     UrlPath(name): UrlPath<String>| async move {
                        match st.lock().unwrap().1.get(&name).cloned() {
                            Some(b) => b.into_response(),
                            None => StatusCode::NOT_FOUND.into_response(),
                        }
                    },
                ),
            )
            .with_state(shared);
    let gh_task = tokio::spawn(async move {
        let _ = axum::serve(gh_listener, gh_router).await;
    });

    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let app_root = work.path().join("tap-code");
    let core_rel = app_root.join("releases/core-pre-0.2.0");
    fs::create_dir_all(&core_rel).unwrap();
    fs::create_dir_all(&data).unwrap();
    fs::write(core_rel.join("tap-code-server"), "#!/bin/sh\n").unwrap();
    fs::write(
        core_rel.join("release.json"),
        r#"{"version":"pre-0.2.0","serverTree":"s1","channel":"preview"}"#,
    )
    .unwrap();
    std::os::unix::fs::symlink("releases/core-pre-0.2.0", app_root.join("current")).unwrap();

    let created = Command::new(SERVER)
        .arg("--data-dir")
        .arg(&data)
        .args(["token", "create"])
        .output()
        .unwrap();
    assert!(created.status.success());
    let token = serde_json::from_slice::<Value>(&created.stdout).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_string();

    // 刻意傳入舊 systemd 服務單元常見的 TAP_CODE_APP_DIR=<app_root>/current/app-web，
    // 驗證後端不會誤判為靜態外部目錄，且 --app-listen 即使啟動時無網頁包仍會綁定同一套動態路由。
    let mut child = Command::new(SERVER)
        .arg("--data-dir")
        .arg(&data)
        .args([
            "serve",
            "--listen",
            "127.0.0.1:0",
            "--app-listen",
            "127.0.0.1:0",
        ])
        .arg("--release-dir")
        .arg(app_root.join("current"))
        .env("TAP_CODE_APP_DIR", app_root.join("current/app-web"))
        .env("TAP_CODE_UPDATE_API", &gh_base)
        // 部署鎖照部署腳本的測試模式放在暫存資料夾（`$PREFIX/<名稱>-deploy.lock`），不碰這台機器真的部署鎖。
        .env("TAP_CODE_PREFIX", work.path())
        .env_remove("TAP_CODE_UPDATE_REPO")
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    let (mut main_addr, mut second_addr) = (None, None);
    while main_addr.is_none() || second_addr.is_none() {
        let line = lines.next().expect("server exited").unwrap();
        let Some(at) = line.find("http://") else {
            continue;
        };
        let addr = line[at + "http://".len()..]
            .split_whitespace()
            .next()
            .unwrap()
            .to_string();
        if line.starts_with("Tap-Code app listening") {
            second_addr = Some(addr);
        } else if line.starts_with("Tap-Code listening") {
            main_addr = Some(addr);
        }
    }
    std::thread::spawn(move || lines.for_each(drop));
    let _server = GuardedChild(child);
    let main_addr = main_addr.unwrap();
    let second_addr = second_addr.unwrap();

    let client = reqwest::Client::new();
    let read_json = |res: reqwest::Response| async move {
        let bytes = res.bytes().await.unwrap();
        serde_json::from_slice::<Value>(&bytes).unwrap()
    };
    let with_json = |req: reqwest::RequestBuilder, body: &Value| {
        req.header("content-type", "application/json")
            .body(body.to_string())
    };
    let health_before: Value = read_json(
        client
            .get(format!("http://{main_addr}/healthz"))
            .send()
            .await
            .unwrap(),
    )
    .await;
    let pid_before = health_before["pid"].as_u64().unwrap();

    // 兩個連接埠在尚未安裝網頁包時皆回 503 提示頁，/manage 仍回 410 Gone。
    for addr in [&main_addr, &second_addr] {
        let r = client.get(format!("http://{addr}/")).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert!(r
            .text()
            .await
            .unwrap()
            .contains(tap_code_server::app_site::unmounted_notice()));
    }
    let gone = client
        .get(format!("http://{main_addr}/manage"))
        .send()
        .await
        .unwrap();
    assert_eq!(gone.status(), StatusCode::GONE);

    // 桌面迴環租約（完成本機校驗後才掛上）：掛載期間兩個連接埠皆回 200，關閉 WebSocket 後立即恢復 503。
    let desktop_dir = crate::hosted_lease::desktop_bundle(
        &work.path().join("desktop"),
        "<html>leased-live</html>",
    );
    let (ws, reply) =
        crate::hosted_lease::mount_as_local_client(&main_addr, &token, &desktop_dir).await;
    assert_eq!(reply["type"], "mounted", "{reply}");

    for addr in [&main_addr, &second_addr] {
        let r = client.get(format!("http://{addr}/")).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        assert_eq!(r.text().await.unwrap(), "<html>leased-live</html>");
    }
    drop(ws);
    let mut back_to_503 = false;
    for _ in 0..50 {
        if client
            .get(format!("http://{main_addr}/"))
            .send()
            .await
            .unwrap()
            .status()
            == StatusCode::SERVICE_UNAVAILABLE
        {
            back_to_503 = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(back_to_503);

    // Linux WebUpdater：check -> fetch -> apply 後，不重啟後端（PID 完全相同），兩個連接埠立即提供新網頁包。
    let checked: Value = read_json(
        with_json(
            client
                .post(format!("http://{main_addr}/api/v1/system/web-update/check"))
                .bearer_auth(&token),
            &json!({ "channel": "preview" }),
        )
        .send()
        .await
        .unwrap(),
    )
    .await;
    assert_eq!(checked["available"], true);
    assert_eq!(checked["latest"]["version"], "pre-0.2.3");

    let fetch_res = client
        .post(format!("http://{main_addr}/api/v1/system/web-update/fetch"))
        .bearer_auth(&token)
        .send()
        .await
        .unwrap();
    assert_eq!(fetch_res.status(), StatusCode::OK);

    let mut ready = false;
    for _ in 0..100 {
        let st: Value = read_json(
            client
                .get(format!("http://{main_addr}/api/v1/system/web-update"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap(),
        )
        .await;
        if st["download"]["state"] == "ready" {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(ready);

    let applied: Value = read_json(
        client
            .post(format!("http://{main_addr}/api/v1/system/web-update/apply"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(applied["installed"]["version"], "pre-0.2.3");

    for addr in [&main_addr, &second_addr] {
        let r = client.get(format!("http://{addr}/")).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::OK);
        assert_eq!(r.text().await.unwrap(), "<html>standalone-pre-0.2.3</html>");
    }

    let health_after: Value = read_json(
        client
            .get(format!("http://{main_addr}/healthz"))
            .send()
            .await
            .unwrap(),
    )
    .await;
    assert_eq!(health_after["pid"].as_u64().unwrap(), pid_before);

    gh_task.abort();
}
