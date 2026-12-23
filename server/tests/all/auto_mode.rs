//! 用獨立後端及假的 agy 核對實際模式、明示確認、重連、帳號尚未開放與受限系統命令回傳。
//! 透過 debug 專用的限制檔覆寫隔離主機 /proc 並強制非 root，不碰正式系統規則與 parser。
#![cfg(unix)]
use crate::common::TestBackend;
use reqwest::{Client, Method};
use serde_json::{json, Value};
use std::{fs, os::unix::fs::PermissionsExt, time::Duration};

const ROUTE: &str = "/agents/agy/auto-mode";

async fn call(b: &TestBackend, method: Method, path: &str, body: Option<Value>) -> (u16, Value) {
    let mut request = Client::new()
        .request(method, b.api(path))
        .bearer_auth(&b.token);
    if let Some(body) = body {
        request = request
            .header("content-type", "application/json")
            .body(body.to_string());
    }
    let response = request.send().await.unwrap();
    (
        response.status().as_u16(),
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap(),
    )
}

#[tokio::test]
async fn auto_requires_consent_and_waits_for_confirmation_from_new_process() {
    let b = TestBackend::start_with(|cmd, data| {
        let bin = data.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let apparmor_root = data.join("apparmor-root");
        fs::create_dir_all(apparmor_root.join("apparmor.d")).unwrap();
        fs::create_dir_all(apparmor_root.join("proc")).unwrap();
        fs::write(apparmor_root.join("restrict"), "0\n").unwrap();
        fs::write(apparmor_root.join("profiles"), "").unwrap();
        let exe = bin.join("agy");
        fs::write(
            &exe,
            r#"#!/bin/sh
if [ "$1" = --version ]; then echo '1.5.26'; exit; fi
printf '%s\n' "$@" > "$HOME/$TAP_CODE_SESSION.argv"
case " $* " in
  *" --mode plan "*)
    echo 'Auto mode is not available: it needs the OS terminal sandbox and may not be rolled out to you yet'
    ;;
esac
exec /bin/cat
"#,
        )
        .unwrap();
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o755)).unwrap();
        cmd.env("HOME", data)
            .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_TEST_APPARMOR_ROOT", &apparmor_root);
    });
    let (code, info) = call(&b, Method::GET, "/info", None).await;
    assert_eq!(code, 200);
    assert_eq!(info["capabilities"]["agentAutoMode"], true);

    let (code, initial) = call(&b, Method::GET, ROUTE, None).await;
    assert_eq!(code, 200);
    assert_eq!(initial["available"], true);
    assert_eq!(initial["mode"], Value::Null);
    let exe = initial["executable"].as_str().unwrap();
    assert_eq!(
        std::path::Path::new(exe),
        b.data_dir().join("bin/agy").canonicalize().unwrap()
    );
    let denied = json!({"confirmed":false,"action":"enable","executable":exe});
    assert_eq!(call(&b, Method::POST, ROUTE, Some(denied)).await.0, 400);
    assert_eq!(
        call(
            &b,
            Method::POST,
            ROUTE,
            Some(json!({"confirmed":true,"action":"enable","executable":"/stale/agy"}))
        )
        .await
        .0,
        409
    );

    let project = b.data_dir().join("demo");
    fs::create_dir(&project).unwrap();
    let (_, p) = call(
        &b,
        Method::POST,
        "/projects",
        Some(json!({"name":"测试","path":project})),
    )
    .await;
    let launch = |mode: &str| {
        call(
            &b,
            Method::POST,
            "/sessions",
            Some(json!({"projectId":p["id"],"agent":"agy","args":["--mode",mode]})),
        )
    };
    let (code, session) = launch("manual").await;
    assert_eq!(code, 201, "{session}");
    let id = session["id"].as_str().unwrap();
    let line = |sid: &str, mode: &str| {
        let dir = b.data_dir().join("statusline");
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join(format!("{sid}.json")),
            json!({
                "at": tap_code_server::storage::now(),
                "product": "antigravity",
                "agent_state": "idle",
                "cycle_mode": mode,
                "permission_mode": mode,
                "auto_mode_available": true,
                "sandbox": { "enabled": false }
            })
            .to_string(),
        )
        .unwrap();
    };
    line(id, "manual");
    let query = format!("{ROUTE}?sessionId={id}");
    let (_, before) = call(&b, Method::GET, &query, None).await;
    assert_eq!(before["mode"], "manual");
    assert_eq!(before["available"], true);

    let restart =
        |sid: &str| json!({"action":"restart","sessionId":sid,"executable":exe,"confirmed":true});
    let (code, response) = call(&b, Method::POST, ROUTE, Some(restart(id))).await;
    assert_eq!(code, 200, "{response}");
    let successor = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            let (_, sessions) = call(&b, Method::GET, "/sessions", None).await;
            if let Some(s) = sessions
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["replaces"] == id)
            {
                let sid = s["id"].as_str().unwrap();
                let path = b.data_dir().join(format!("{sid}.argv"));
                if let Ok(args) = fs::read_to_string(path) {
                    assert!(args.contains("--mode\nauto\n"));
                    assert!(!args.contains("--mode\nmanual\n"));
                    break sid.to_owned();
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap();
    let query = format!("{ROUTE}?sessionId={successor}");
    assert_eq!(
        call(&b, Method::GET, &query, None).await.1["mode"],
        Value::Null
    );
    let (_, transcript) = call(
        &b,
        Method::GET,
        &format!("/sessions/{successor}/transcript"),
        None,
    )
    .await;
    assert_eq!(transcript["defaults"]["permissionMode"], Value::Null);
    line(&successor, "auto");
    let (_, after_line) = call(&b, Method::GET, &query, None).await;
    assert_eq!(after_line["mode"], "auto");
    assert_eq!(after_line["available"], true);

    // 真實「尚未開放」訊息於無系統限制時歸為 account，且 enable 與 restart 均回 409。
    let (_, other) = launch("plan").await;
    let sid = other["id"].as_str().unwrap();
    let query = format!("{ROUTE}?sessionId={sid}");
    tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            let (_, result) = call(&b, Method::GET, &query, None).await;
            if result["reason"] == "account" {
                assert_eq!(result["canEnable"], false);
                assert_eq!(result["restartRequired"], false);
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        call(&b, Method::POST, ROUTE, Some(restart(sid))).await.0,
        409
    );
    assert_eq!(
        call(
            &b,
            Method::POST,
            ROUTE,
            Some(json!({"action":"enable","sessionId":sid,"executable":exe,"confirmed":true}))
        )
        .await
        .0,
        409
    );
    assert_eq!(
        call(&b, Method::GET, &format!("{ROUTE}?sessionId=missing"), None)
            .await
            .0,
        404
    );
    assert_eq!(
        call(&b, Method::GET, "/agents/claude/auto-mode", None)
            .await
            .0,
        400
    );
}

#[tokio::test]
async fn restricted_host_in_isolated_mode_returns_manual_command_and_captures_startup_warning() {
    let b = TestBackend::start_with(|cmd, data| {
        let bin = data.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let apparmor_root = data.join("apparmor-root");
        fs::create_dir_all(apparmor_root.join("apparmor.d")).unwrap();
        fs::create_dir_all(apparmor_root.join("proc")).unwrap();
        fs::write(apparmor_root.join("restrict"), "1\n").unwrap();
        fs::write(apparmor_root.join("profiles"), "").unwrap();
        let exe = bin.join("agy");
        fs::write(
            &exe,
            r#"#!/bin/sh
if [ "$1" = --version ]; then echo '1.5.26'; exit; fi
echo 'warning: --mode auto is not available because the terminal sandbox is not available on this host; continuing in the default mode.'
exec /bin/cat
"#,
        )
        .unwrap();
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o755)).unwrap();
        cmd.env("HOME", data)
            .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
            .env("TAP_CODE_HOLD", "0")
            .env("TAP_CODE_TEST_APPARMOR_ROOT", &apparmor_root);
    });

    let (code, initial) = call(&b, Method::GET, ROUTE, None).await;
    assert_eq!(code, 200, "{initial}");
    assert_eq!(initial["available"], false);
    assert_eq!(initial["reason"], "system");
    assert_eq!(initial["canEnable"], true);
    assert_eq!(initial["command"], Value::Null);
    let exe = initial["executable"].as_str().unwrap();

    // 強制非 root：POST enable 只回傳可複製命令，絕不觸碰主機規則檔。
    let (code, manual) = call(
        &b,
        Method::POST,
        ROUTE,
        Some(json!({"confirmed":true,"action":"enable","executable":exe})),
    )
    .await;
    assert_eq!(code, 200, "{manual}");
    assert_eq!(manual["reason"], "system");
    assert_eq!(manual["canEnable"], true);
    let command = manual["command"].as_str().unwrap();
    assert!(command.contains("sudo install -m 0644 /dev/stdin /etc/apparmor.d/tap-antigravity"));
    assert!(command.contains("sudo /usr/sbin/apparmor_parser -r /etc/apparmor.d/tap-antigravity"));
    assert!(command.contains(exe));

    // 規則未載入前不允許直接重連開啟 Auto。
    let project = b.data_dir().join("demo");
    fs::create_dir(&project).unwrap();
    let (_, p) = call(
        &b,
        Method::POST,
        "/projects",
        Some(json!({"name":"测试","path":project})),
    )
    .await;
    let (_, session) = call(
        &b,
        Method::POST,
        "/sessions",
        Some(json!({"projectId":p["id"],"agent":"agy","args":["--mode","auto"]})),
    )
    .await;
    let sid = session["id"].as_str().unwrap();
    assert_eq!(
        call(
            &b,
            Method::POST,
            ROUTE,
            Some(json!({"confirmed":true,"action":"restart","executable":exe,"sessionId":sid}))
        )
        .await
        .0,
        409
    );
}
