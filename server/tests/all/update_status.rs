#![cfg(unix)]
//! 「关于与更新」與會話欄的更新狀態（`/system/update`、`/system/update/summary`）：服務還由舊 Tap-Code.app 代管
//! （部署腳本的 run 給 TAP_CODE_SERVICE_APP）時寫 `migrate`，只換前端的更新也算要重啟、App 不跟著換
//! （部署腳本更新前先遷移到系統服務，見 scripts/tap-code.sh 的 migrate_before_apply）。

use std::fs;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use serde_json::{json, Value};

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// 一份部署（`<work>/<名稱>/current` 連到正在用的發佈版本），頻道上有一版只換前端的新版本（後端的內容指紋一樣、
/// App 的材料不同）；`app` 給了時後端照部署腳本的 run 帶上 TAP_CODE_SERVICE_APP。傳回兩個接口的回應。
async fn statuses(work: &Path, app: Option<&Path>) -> (Value, Value) {
    let deploy = work.join("tap-update-fixture");
    let data = work.join("data");
    let release = deploy.join("releases/active");
    fs::create_dir_all(release.join("web")).unwrap();
    fs::create_dir_all(&data).unwrap();
    fs::write(release.join("web/index.html"), "<!doctype html>").unwrap();
    fs::write(release.join("tap-code-server"), "fixture").unwrap();
    fs::write(release.join("tap-code"), "exit 0\n").unwrap();
    fs::write(
        release.join("release.json"),
        json!({
            "version": "0.2.0-preview.10",
            "channel": "preview",
            "webVersion": "420",
            "webTree": "web1",
            "serverVersion": "200",
            "serverTree": "server1",
            "appVersion": "30",
            "appTree": "app1",
        })
        .to_string(),
    )
    .unwrap();
    std::os::unix::fs::symlink("releases/active", deploy.join("current")).unwrap();
    fs::write(data.join("update-channel"), "preview\n").unwrap();
    let asset = |id: u64, name: &str| json!({ "id": id, "name": name, "size": 1000, "url": "https://example.invalid" });
    fs::write(
        data.join("update-check.json"),
        json!({
            "at": 1,
            "channel": "preview",
            "latest": {
                "version": "0.2.0-preview.11",
                "channel": "preview",
                "notes": "- 只换网页客户端",
                "publishedAt": null,
                "info": {
                    "version": "0.2.0-preview.11",
                    "webVersion": "421",
                    "webTree": "web2",
                    "serverVersion": "200",
                    "serverTree": "server1",
                    "appVersion": "31",
                    "appTree": "app2",
                },
                "bundle": asset(1, "tap-code-0.2.0-preview.11-linux-x64.tar.gz"),
                "checksum": asset(2, "tap-code-0.2.0-preview.11-linux-x64.tar.gz.sha256"),
                // 檢查時記下的原生用戶端（附件標籤寫著建置號的那一份）。
                "clients": [{
                    "platform": "ios",
                    "build": 421,
                    "name": "Tap-Code-ios-unsigned.ipa",
                    "size": 6000000,
                    "url": "https://example.invalid/Tap-Code-ios-unsigned.ipa",
                    "page": "https://example.invalid/releases/tag/preview",
                }],
            },
        })
        .to_string(),
    )
    .unwrap();

    let binary = env!("CARGO_BIN_EXE_tap-code-server");
    let output = Command::new(binary)
        .arg("--data-dir")
        .arg(&data)
        .args(["token", "create"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let token: Value = serde_json::from_slice(&output.stdout).unwrap();
    let token = token["token"].as_str().unwrap().to_string();
    let mut command = Command::new(binary);
    command
        .arg("--data-dir")
        .arg(&data)
        .args(["serve", "--listen", "127.0.0.1:0", "--static-dir"])
        .arg(deploy.join("current/web"))
        .env_remove("TAP_CODE_SERVICE_APP")
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(app) = app {
        command.env("TAP_CODE_SERVICE_APP", app);
    }
    let mut server = Server(command.spawn().unwrap());
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(2))
        .build()
        .unwrap();
    let base = format!("http://{}", crate::common::listening_address(&mut server.0));
    let mut ready = false;
    for _ in 0..100 {
        if client
            .get(format!("{base}/healthz"))
            .send()
            .await
            .is_ok_and(|response| response.status().is_success())
        {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    assert!(ready);
    let get = |path: &str| {
        let request = client
            .get(format!("{base}/api/v1{path}"))
            .bearer_auth(&token);
        async move {
            let response = request.send().await.unwrap();
            assert!(response.status().is_success());
            serde_json::from_slice::<Value>(&response.bytes().await.unwrap()).unwrap()
        }
    };
    (
        get("/system/update").await,
        get("/system/update/summary").await,
    )
}

#[tokio::test]
async fn an_update_of_a_deployment_still_run_by_the_old_app_says_it_migrates_first() {
    let work = tempfile::tempdir().unwrap();
    // 代管服務的舊 App：Info.plist 記著自己的版本與 macos/ 的內容指紋（跟新版本帶的不同）。
    let app = work.path().join("Tap-Code.app");
    fs::create_dir_all(app.join("Contents")).unwrap();
    fs::write(
        app.join("Contents/Info.plist"),
        "<dict>\n  <key>CFBundleShortVersionString</key>\n  <string>30</string>\n  \
         <key>TapCodeAppTree</key>\n  <string>app1</string>\n</dict>",
    )
    .unwrap();
    let (status, summary) = statuses(work.path(), Some(&app)).await;
    assert_eq!(status["migrate"], true);
    assert_eq!(status["installed"]["app"]["version"], "30");
    // 只換前端也要重啟一次（遷移換掉服務的註冊）；App 不跟著換（遷移後移到废纸篓）。
    assert_eq!(status["latest"]["newer"], true);
    assert_eq!(status["latest"]["serverChanged"], false);
    assert_eq!(status["latest"]["restart"], true);
    assert_eq!(status["latest"]["appChanged"], false);
    assert_eq!(summary["migrate"], true);
    assert_eq!(summary["latest"]["restart"], true);
}

#[tokio::test]
async fn an_update_of_a_deployment_run_by_its_own_service_does_not_migrate() {
    let work = tempfile::tempdir().unwrap();
    let (status, summary) = statuses(work.path(), None).await;
    assert_eq!(status["migrate"], false);
    assert_eq!(status["installed"]["app"], Value::Null);
    // 後端一樣：只換前端，不重啟（跟以前一樣）。
    assert_eq!(status["latest"]["restart"], false);
    assert_eq!(status["latest"]["appChanged"], false);
    assert_eq!(summary["migrate"], false);
    assert_eq!(summary["latest"]["restart"], false);
    // 兩個接口都帶原生用戶端可以下載的那一份（App 照會話欄用的摘要提示）；沒有附件的平台不寫。
    for latest in [&status["latest"], &summary["latest"]] {
        assert_eq!(latest["clients"]["ios"]["build"], 421);
        assert_eq!(
            latest["clients"]["ios"]["url"],
            "https://example.invalid/Tap-Code-ios-unsigned.ipa"
        );
        assert_eq!(latest["clients"]["macos"], Value::Null);
    }
}
