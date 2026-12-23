//! 新建資料夾接口（`POST /api/v1/browse/mkdir`）整合測試：
//! 涵蓋能力旗標 `browseCreate`、認證與 Origin 權限、建立空資料夾與操作日誌、各類錯誤狀態碼與訊息、
//! 以及經「服务器」中轉轉發（`/api/v1/servers/{id}/api/browse/mkdir`）在遠端機器建立資料夾。
#![cfg(unix)]

use reqwest::Method;
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

struct Backend {
    child: Child,
    address: String,
    token: String,
    data: tempfile::TempDir,
    home: tempfile::TempDir,
}

impl Backend {
    fn start() -> Self {
        let data = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let dir = data.path().to_str().unwrap().to_string();
        let created = Command::new(SERVER)
            .args(["--data-dir", &dir, "token", "create"])
            .output()
            .unwrap();
        let token: Value = serde_json::from_slice(&created.stdout).unwrap();
        let token = token["token"].as_str().unwrap().to_string();
        let mut child = Command::new(SERVER)
            .args(["--data-dir", &dir, "serve", "--listen", "127.0.0.1:0"])
            .env_remove("TAP_CODE_SESSION")
            .env("HOME", home.path())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let address = loop {
            let line = lines.next().expect("server exited").unwrap();
            if let Some(at) = line.find("http://127.0.0.1:") {
                break line[at + "http://".len()..].trim().to_string();
            }
        };
        std::thread::spawn(move || lines.for_each(drop));
        Self {
            child,
            address,
            token,
            data,
            home,
        }
    }

    fn url(&self) -> String {
        format!("http://{}/", self.address)
    }

    fn api(&self, path: &str) -> String {
        format!("http://{}/api/v1{path}", self.address)
    }

    fn log_contents(&self) -> String {
        fs::read_to_string(self.data.path().join("logs/tap-code.log")).unwrap_or_default()
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

async fn call(
    client: &reqwest::Client,
    method: Method,
    url: &str,
    token: Option<&str>,
    body: Option<Value>,
) -> (u16, Value) {
    let mut request = client.request(method, url);
    if let Some(token) = token {
        request = request.bearer_auth(token);
    }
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

fn wait_until(timeout: Duration, mut cond: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < timeout {
        if cond() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    cond()
}

#[tokio::test]
async fn browse_mkdir_creates_empty_folder_validates_errors_checks_auth_and_works_over_relay() {
    let local = Backend::start();
    let client = reqwest::Client::new();

    // 1) 能力旗標：`/api/v1/info` 的 `capabilities.browseCreate` 為 true。
    let (icode, info) = call(
        &client,
        Method::GET,
        &local.api("/info"),
        Some(&local.token),
        None,
    )
    .await;
    assert_eq!(icode, 200);
    assert_eq!(info["capabilities"]["browseCreate"], json!(true));

    // 2) 權限與新增專案一致：未帶憑據回 401，跨站非法 Origin 回 403。
    let home_canon = fs::canonicalize(local.home.path()).unwrap();
    let (ucode, _) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        None,
        Some(json!({ "parent": home_canon, "name": "unauth" })),
    )
    .await;
    assert_eq!(ucode, 401);

    let bad_origin = client
        .post(local.api("/browse/mkdir"))
        .bearer_auth(&local.token)
        .header("origin", "https://evil.example")
        .header("content-type", "application/json")
        .body(json!({ "parent": home_canon, "name": "cross-origin" }).to_string())
        .send()
        .await
        .unwrap();
    assert_eq!(bad_origin.status().as_u16(), 403);
    assert!(!home_canon.join("unauth").exists());
    assert!(!home_canon.join("cross-origin").exists());

    // 3) 成功建立空資料夾（201）、寫入簡體中文日誌，並可直接用於新增專案。
    let base_dir = home_canon.join("code");
    fs::create_dir(&base_dir).unwrap();
    let (mcode, mbody) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": "~/code", "name": "  demo-project  " })),
    )
    .await;
    assert_eq!(mcode, 201, "mkdir failed: {mbody}");
    let created_path = mbody["path"].as_str().unwrap();
    let expected = base_dir.join("demo-project");
    assert_eq!(created_path, expected.to_str().unwrap());
    assert!(Path::new(created_path).is_dir());
    assert!(!Path::new(created_path).join(".git").exists());
    assert!(
        wait_until(Duration::from_secs(30), || {
            local
                .log_contents()
                .contains(&format!("已新建文件夹：{created_path}"))
        }),
        "expected mkdir log, got:\n{}",
        local.log_contents()
    );

    let (pcode, pbody) = call(
        &client,
        Method::POST,
        &local.api("/projects"),
        Some(&local.token),
        Some(json!({ "name": "demo-project", "path": created_path })),
    )
    .await;
    assert_eq!(pcode, 201, "add_project failed: {pbody}");

    // 4) 錯誤狀態碼與簡體中文錯誤訊息。
    let (ecode, ebody) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": "   " })),
    )
    .await;
    assert_eq!(ecode, 400);
    assert_eq!(ebody["error"], "请输入名称");

    let (scode, sbody) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": "a/b" })),
    )
    .await;
    assert_eq!(scode, 400);
    assert_eq!(sbody["error"], "名称不能包含「/」");

    let (dcode, dbody) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": ".." })),
    )
    .await;
    assert_eq!(dcode, 400);
    assert_eq!(dbody["error"], "名称无效");

    let (dot_code, dot_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": ".hidden-dir" })),
    )
    .await;
    assert_eq!(dot_code, 400);
    assert_eq!(dot_body["error"], "名称不能以「.」开头");

    let (ctrl_code, ctrl_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": "bad\u{001b}esc" })),
    )
    .await;
    assert_eq!(ctrl_code, 400);
    assert_eq!(ctrl_body["error"], "名称不能包含控制字符");

    // 上層目錄名稱以空白結尾（旁邊同時有不帶空白的同名目錄）時，不修剪 parent，建立在帶空白的上層內。
    let plain_sibling = base_dir.join("space-test");
    let space_sibling = base_dir.join("space-test ");
    fs::create_dir(&plain_sibling).unwrap();
    fs::create_dir(&space_sibling).unwrap();
    let (sp_code, sp_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": space_sibling, "name": "nested" })),
    )
    .await;
    assert_eq!(sp_code, 201, "mkdir in trailing-space parent: {sp_body}");
    assert_eq!(
        sp_body["path"],
        space_sibling.join("nested").to_str().unwrap()
    );
    assert!(space_sibling.join("nested").is_dir());
    assert!(!plain_sibling.join("nested").exists());

    let (dup_code, dup_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": "demo-project" })),
    )
    .await;
    assert_eq!(dup_code, 400);
    assert_eq!(dup_body["error"], "已存在同名文件夹");

    let file_path = base_dir.join("README.md");
    fs::write(&file_path, "hello").unwrap();
    let (fdup_code, fdup_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir, "name": "README.md" })),
    )
    .await;
    assert_eq!(fdup_code, 400);
    assert_eq!(fdup_body["error"], "已存在同名文件");
    assert_eq!(fs::read_to_string(&file_path).unwrap(), "hello");

    let (pfile_code, pfile_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": file_path, "name": "child" })),
    )
    .await;
    assert_eq!(pfile_code, 400);
    assert_eq!(pfile_body["error"], "上级路径不是文件夹");

    let loop_link = base_dir.join("loop-parent");
    std::os::unix::fs::symlink(&loop_link, &loop_link).unwrap();
    let (loop_code, loop_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": loop_link, "name": "child" })),
    )
    .await;
    assert_eq!(loop_code, 400);
    assert_eq!(loop_body["error"], "上级路径存在循环链接");

    let (nf_code, nf_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({ "parent": base_dir.join("no-such-dir"), "name": "child" })),
    )
    .await;
    assert_eq!(nf_code, 404);
    assert_eq!(nf_body["error"], "上级目录不存在");

    let (bad_json_code, bad_json_body) = call(
        &client,
        Method::POST,
        &local.api("/browse/mkdir"),
        Some(&local.token),
        Some(json!({})),
    )
    .await;
    assert_eq!(bad_json_code, 400);
    assert_eq!(bad_json_body["error"], "请求格式有误");

    // 5) 經「服务器」中轉轉發到遠端機器時照常可用。
    let remote = Backend::start();
    let (_, opened) = call(
        &client,
        Method::POST,
        &remote.api("/pairings"),
        Some(&remote.token),
        Some(json!({ "by": "测试主机" })),
    )
    .await;
    let (_, added) = call(
        &client,
        Method::POST,
        &local.api("/servers"),
        Some(&local.token),
        Some(json!({ "url": remote.url(), "code": opened["short"] })),
    )
    .await;
    let pairing_id = opened["id"].as_str().unwrap();
    let (_, claimed) = call(
        &client,
        Method::GET,
        &remote.api(&format!("/pairings/{pairing_id}")),
        Some(&remote.token),
        None,
    )
    .await;
    let (acode, _) = call(
        &client,
        Method::POST,
        &remote.api(&format!("/pairings/{pairing_id}/approve")),
        Some(&remote.token),
        Some(json!({ "name": claimed["claim"]["name"], "validDays": null })),
    )
    .await;
    assert_eq!(acode, 200);
    let remote_id = added["id"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let (_, srv) = call(
            &client,
            Method::GET,
            &local.api(&format!("/servers/{remote_id}")),
            Some(&local.token),
            None,
        )
        .await;
        if srv.get("pairing").is_none() {
            break;
        }
        assert!(Instant::now() < deadline, "relay pairing timed out: {srv}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    let (ricode, rinfo) = call(
        &client,
        Method::GET,
        &local.api(&format!("/servers/{remote_id}/api/info")),
        Some(&local.token),
        None,
    )
    .await;
    assert_eq!(ricode, 200);
    assert_eq!(rinfo["capabilities"]["browseCreate"], json!(true));

    let remote_home = fs::canonicalize(remote.home.path()).unwrap();
    let (rmcode, rmbody) = call(
        &client,
        Method::POST,
        &local.api(&format!("/servers/{remote_id}/api/browse/mkdir")),
        Some(&local.token),
        Some(json!({ "parent": remote_home, "name": "relayed-folder" })),
    )
    .await;
    assert_eq!(rmcode, 201, "relayed mkdir failed: {rmbody}");
    let relayed_expected = remote_home.join("relayed-folder");
    assert_eq!(rmbody["path"], relayed_expected.to_str().unwrap());
    assert!(relayed_expected.is_dir());
    assert!(wait_until(Duration::from_secs(30), || {
        remote
            .log_contents()
            .contains(&format!("已新建文件夹：{}", relayed_expected.display()))
    }));
}
