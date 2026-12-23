#![cfg(unix)]

use std::fs;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test]
async fn restart_is_authenticated_and_uses_the_active_release_without_updating() {
    restarts_the_active_release("web").await;
}

/// 只帶 Flutter 網頁版（沒有 web/）的發佈版本：服務單元照舊給 `--static-dir <app>/current/web`（這個資料夾不在），
/// 後端照它的上一層找到部署的版面，也能重啟。
#[tokio::test]
async fn a_release_without_the_react_pages_can_still_restart() {
    restarts_the_active_release("app-web").await;
}

/// `pages` 是發佈版本帶的網頁客户端：web（React）或 app-web（Flutter 網頁版）。
async fn restarts_the_active_release(pages: &str) {
    let work = tempfile::tempdir().unwrap();
    let app = work.path().join("tap-restart-fixture");
    let data = work.path().join("data");
    let release = app.join("releases/active");
    fs::create_dir_all(release.join(pages)).unwrap();
    fs::write(release.join(pages).join("index.html"), "<!doctype html>").unwrap();
    fs::write(release.join("tap-code-server"), "fixture").unwrap();
    // 只記下參數，避免測試實際呼叫作業系統的服務管理器。
    fs::write(
        release.join("tap-code"),
        "printf '%s\\n' \"$@\" > restart-args.tmp && mv restart-args.tmp restart-args\n",
    )
    .unwrap();
    std::os::unix::fs::symlink("releases/active", app.join("current")).unwrap();
    let binary = env!("CARGO_BIN_EXE_tap-code-server");
    let output = Command::new(binary)
        .arg("--data-dir")
        .arg(&data)
        .args(["token", "create"])
        .output()
        .unwrap();
    assert!(output.status.success());
    let token: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let token = token["token"].as_str().unwrap();
    let mut server = Server(
        Command::new(binary)
            .arg("--data-dir")
            .arg(&data)
            .args(["serve", "--listen", "127.0.0.1:0", "--static-dir"])
            .arg(app.join("current/web"))
            .env("TAP_CODE_UPDATE_RUNNER", "direct")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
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
    let impact = format!("{base}/api/v1/system/service/impact?action=stop");
    assert_eq!(client.get(&impact).send().await.unwrap().status(), 401);
    assert_eq!(
        client
            .get(&impact)
            .bearer_auth(token)
            .send()
            .await
            .unwrap()
            .status(),
        409
    );
    // 舊中轉不帶標頭，但會持有以前的代理裝置憑據。
    let issued = client
        .post(format!("{base}/api/v1/devices"))
        .header("content-type", "application/json")
        .bearer_auth(token)
        .body(r#"{"name":"测试 上的 Tap-Code"}"#)
        .send()
        .await
        .unwrap();
    let old: serde_json::Value = serde_json::from_slice(&issued.bytes().await.unwrap()).unwrap();
    let legacy = old["secret"].as_str().unwrap();
    assert_eq!(
        client
            .get(&impact)
            .bearer_auth(legacy)
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    for path in [
        "system/service/impact?action=stop",
        "servers/one/api/servers/two/api/system/service/impact?action=stop",
    ] {
        let r = client
            .get(format!("{base}/api/v1/{path}"))
            .header("x-tap-code-relay", "1")
            .bearer_auth(token)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 403);
        let v: serde_json::Value = serde_json::from_slice(&r.bytes().await.unwrap()).unwrap();
        assert_eq!(v["code"], "direct_connection_required");
    }
    for action in ["stop", "uninstall"] {
        assert_eq!(
            client
                .post(format!("{base}/api/v1/system/service/{action}"))
                .header("Origin", "https://untrusted.invalid")
                .bearer_auth(token)
                .send()
                .await
                .unwrap()
                .status(),
            403
        );
    }
    let url = format!("{base}/api/v1/system/service/restart");
    assert_eq!(client.post(&url).send().await.unwrap().status(), 401);
    assert!(!data.join("restart-args").exists());
    let response = client.post(&url).bearer_auth(token).send().await.unwrap();
    assert!(response.status().is_success());
    let status: serde_json::Value =
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap();
    assert_eq!(status["canRestart"], true);
    assert_eq!(status["job"]["kind"], "restart");
    assert_eq!(status["job"]["running"], true);
    assert_eq!(
        client
            .post(&url)
            .bearer_auth(token)
            .send()
            .await
            .unwrap()
            .status(),
        400
    );
    for _ in 0..100 {
        if data.join("restart-args").exists() {
            assert_eq!(
                fs::read_to_string(data.join("restart-args")).unwrap(),
                "--name\ntap-restart-fixture\nrestart\n"
            );
            assert_eq!(
                fs::read_link(app.join("current")).unwrap(),
                Path::new("releases/active")
            );
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("restart command did not run");
}

/// 用暫存部署、假的 systemd-run 與假的卸載工具驗證外部工作，不連主機 systemd。
#[cfg(target_os = "linux")]
#[test]
fn lifecycle_worker_checks_scope_and_only_runs_after_release() {
    use std::os::unix::fs::{symlink, PermissionsExt};
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let app = root.join("alpha");
    let release = app.join("releases/v1");
    fs::create_dir_all(&release).unwrap();
    symlink("releases/v1", app.join("current")).unwrap();
    fs::create_dir(root.join("systemd")).unwrap();
    fs::write(root.join("systemd/alpha.service"), "").unwrap();
    fs::create_dir(root.join("bin")).unwrap();
    let runner = root.join("bin/systemd-run");
    fs::write(
        &runner,
        "#!/bin/bash\nwhile [[ $1 != -- ]]; do shift; done\nshift\nexec \"$@\"\n",
    )
    .unwrap();
    fs::set_permissions(&runner, fs::Permissions::from_mode(0o700)).unwrap();
    // 並行啟動的子程序可能短暫繼承寫入代號，先執行到不是 ETXTBSY 再交給外部工作。
    let ready_deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        match Command::new(&runner).args(["--", "/bin/true"]).status() {
            Ok(status) => {
                assert!(status.success());
                break;
            }
            Err(error)
                if error.raw_os_error() == Some(libc::ETXTBSY)
                    && std::time::Instant::now() < ready_deadline =>
            {
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(error) => panic!("無法執行測試用假 systemd-run：{error}"),
        }
    }
    fs::write(
        release.join("tap-code"),
        "[[ /proc/self/fd/9 -ef $TAP_CODE_PREFIX/alpha-deploy.lock ]] || exit 3\nflock -n 9 || exit 4\nprintf '%s\\n' \"$@\" > \"$TAP_CODE_PREFIX/args\"\n",
    )
    .unwrap();
    fs::set_permissions(release.join("tap-code"), fs::Permissions::from_mode(0o700)).unwrap();
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/tap-code.sh");
    for (i, action, instance) in [
        (1, "stop", "alpha"),
        (2, "uninstall", "alpha"),
        (3, "stop", "beta"),
    ] {
        let key = format!("{i:064x}");
        let op = app.join("service-operations").join(&key);
        fs::create_dir_all(&op).unwrap();
        fs::write(
            op.join("request"),
            format!("{key}\n{instance}\nv1\n{action}\n"),
        )
        .unwrap();
        fs::copy(&script, op.join("worker")).unwrap();
        let mut child = Server(
            Command::new("/bin/bash")
                .arg(op.join("worker"))
                .args(["--name", "alpha", "service-enqueue", &key])
                .env("TAP_CODE_PREFIX", root)
                .env_remove("LOCKED")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        );
        if instance != "alpha" {
            assert!(!child.0.wait().unwrap().success());
            continue;
        }
        for _ in 0..100 {
            if fs::read_to_string(op.join("state"))
                .unwrap_or_default()
                .trim()
                == "ready"
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(
            fs::read_to_string(op.join("state")).unwrap().trim(),
            "ready"
        );
        if action == "stop" {
            assert!(!root.join("systemctl.log").exists())
        } else {
            assert!(!root.join("args").exists())
        }
        fs::write(op.join("release"), "accepted").unwrap();
        assert!(child.0.wait().unwrap().success());
        assert_eq!(
            fs::read_to_string(op.join("state")).unwrap().trim(),
            "completed"
        );
    }
    // 只呼叫假 runner；鎖衝突、收到 abort、等不到放行都不得執行 stop。
    for (i, expected) in [(4, "busy"), (5, "cancelled"), (6, "cancelled")] {
        let key = format!("{i:064x}");
        let op = app.join("service-operations").join(&key);
        fs::create_dir_all(&op).unwrap();
        fs::write(op.join("request"), format!("{key}\nalpha\nv1\nstop\n")).unwrap();
        fs::copy(&script, op.join("worker")).unwrap();
        let lock = fs::File::open(root.join("alpha-deploy.lock")).unwrap();
        if i == 4 {
            rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive).unwrap();
        }
        if i == 5 {
            fs::write(op.join("abort"), "changed").unwrap();
        }
        let mut proc = Server(
            Command::new("/bin/bash")
                .arg(op.join("worker"))
                .args(["--name", "alpha", "service-enqueue", &key])
                .env("TAP_CODE_PREFIX", root)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let deadline = std::time::Instant::now() + Duration::from_secs(30);
        while proc.0.try_wait().unwrap().is_none() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(
            fs::read_to_string(op.join("state")).unwrap().trim(),
            expected
        );
    }
    assert_eq!(
        fs::read_to_string(root.join("systemctl.log")).unwrap(),
        "systemctl stop alpha.service\n"
    );
    assert_eq!(
        fs::read_to_string(root.join("args")).unwrap(),
        "--name\nalpha\nuninstall\n--yes\n--confirm-name\nalpha\n"
    );
}
