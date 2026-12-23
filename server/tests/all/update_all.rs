//! 「全部更新」的黑盒測試：真的後端、假的 GitHub、假的部署腳本，部署與資料都在暫存資料夾。
//! 假的部署腳本照 `$PREFIX/mode` 演出成功、啟動不了而退回、失敗、中途斷電；它把後端結束掉之後由測試重新啟動，
//! 等同服務管理器的重啟。

use std::{
    collections::HashMap,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use axum::{
    extract::{Path as UrlPath, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tokio_tungstenite::tungstenite::Message;

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");
const PLATFORM: &str = if cfg!(target_arch = "aarch64") {
    "linux-arm64"
} else {
    "linux-x64"
};

/// 包裡帶的部署腳本：只做 `--name <名稱> apply <資料夾>`，每次執行在 `launches` 記一行。
const SCRIPT: &str = r#"#!/bin/bash
set -e
P=$TAP_CODE_PREFIX APP=$TAP_CODE_PREFIX/tap-code dir=$4
echo "$3" >>"$P/launches"
exec 9<>"$P/tap-code-deploy.lock"
flock -w 30 9
while [ -e "$P/hold" ]; do sleep 0.05; done
mode=$(cat "$P/mode")
version=$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$dir/release.json")
old=$(basename "$(readlink "$APP/current")")
id=$(date -u +%Y%m%dT%H%M%SZ)-$version
stop_server() { rm -f "$P/up"; kill -9 "$(cat "$P/pid")"; }
wait_up() { while [ ! -e "$P/up" ]; do sleep 0.05; done; }
case $mode in
  fail) echo "tap-code: 磁盘空间不足" >&2; exit 1 ;;
  # 還沒換版本就斷電：連印結束碼的那一層一起結束。
  cut) kill -9 $PPID; stop_server; exit 0 ;;
esac
cp -r "$dir" "$APP/releases/$id"
ln -sfn "releases/$id" "$APP/current"
case $mode in
  ok) stop_server; wait_up; rm -rf "${dir:?}" ;;
  # 換過版本之後斷電。
  power) kill -9 $PPID; stop_server ;;
  rollback)
    ln -sfn "releases/$old" "$APP/current"
    stop_server; wait_up
    echo "tap-code: 已回退到 $old" >&2
    exit 1 ;;
esac
"#;

#[derive(Default)]
struct Site {
    base: String,
    releases: Vec<Value>,
    files: HashMap<String, Vec<u8>>,
    /// 名稱以它結尾的檔案先不回應
    held: Option<String>,
}

type Shared = Arc<Mutex<Site>>;

async fn file(State(site): State<Shared>, UrlPath(name): UrlPath<String>) -> Response {
    loop {
        let held = site.lock().unwrap().held.clone();
        if held.is_none_or(|held| !name.ends_with(&held)) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let body = site.lock().unwrap().files.get(&name).cloned();
    body.map_or_else(
        || StatusCode::NOT_FOUND.into_response(),
        IntoResponse::into_response,
    )
}

fn pack(dir: &Path, top: &str) -> Vec<u8> {
    let out = Command::new("tar")
        .args(["--format=ustar", "-czf", "-", "-C"])
        .arg(dir)
        .arg(top)
        .output()
        .unwrap();
    assert!(out.status.success());
    out.stdout
}

fn write(path: PathBuf, body: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, body).unwrap();
}

/// 一份網頁版的內容；`needs` 是需要的最低執行內核版本。
fn web_files(dir: &Path, version: &str, needs: &str, level: u32) -> Value {
    write(
        dir.join("app-web/index.html"),
        &format!("<html>web {version}</html>"),
    );
    write(
        dir.join("app-web/version.json"),
        &json!({ "version": version, "build_number": "1" }).to_string(),
    );
    write(dir.join("bridge/tap-bridge.js"), "/* b */");
    write(
        dir.join("plugins/default/lang-convert/plugin.json"),
        r#"{"id":"lang-convert","name":"语言转换","version":"1.0.0","apiVersion":2,"entry":"main.js","preinstalled":true}"#,
    );
    write(dir.join("plugins/default/lang-convert/main.js"), "/* p */");
    write(
        dir.join("themes/default/ink/theme.json"),
        r#"{"id":"ink","name":"水墨"}"#,
    );
    let meta =
        json!({ "version": version, "build": "1", "minCore": needs, "clientApiLevel": level });
    write(dir.join("web-release.json"), &meta.to_string());
    meta
}

impl Site {
    fn asset(&mut self, name: String, body: Vec<u8>) -> Value {
        let id = self.files.len() + 1;
        let url = format!("{}/files/{name}", self.base);
        let size = body.len();
        self.files.insert(name.clone(), body);
        json!({ "id": id, "name": name, "size": size, "url": url, "browser_download_url": url })
    }

    fn publish(&mut self, tag: String, assets: Vec<Value>) {
        let page = format!("{}/releases/tag/{tag}", self.base);
        self.releases.push(json!({
            "tag_name": tag, "draft": false, "prerelease": true, "html_url": page,
            "published_at": "2026-12-23T00:00:00Z", "body": "更新说明", "assets": assets,
        }));
    }

    fn bundle(&mut self, name: String, body: Vec<u8>, sum: Option<&str>) -> Vec<Value> {
        let digest = sum.map_or_else(|| format!("{:x}", Sha256::digest(&body)), str::to_string);
        let line = format!("{digest}  {name}\n").into_bytes();
        vec![
            self.asset(name.clone(), body),
            self.asset(format!("{name}.sha256"), line),
        ]
    }

    /// 執行內核的一版；`min_client` 是它要求的最低用戶端等級，`sum` 給了時是假的校驗碼。
    fn core(&mut self, version: &str, min_client: u32, sum: Option<&str>) {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("tap-code");
        let info = json!({
            "version": version, "serverTree": format!("tree-{version}"), "channel": "preview",
            "coreApiLevel": 1, "minClientLevel": min_client,
        });
        write(dir.join("release.json"), &info.to_string());
        write(dir.join("tap-code"), SCRIPT);
        write(dir.join("tap-code-server"), "#!/bin/sh\nexit 0\n");
        fs::set_permissions(
            dir.join("tap-code-server"),
            fs::Permissions::from_mode(0o755),
        )
        .unwrap();
        let mut assets = vec![self.asset(
            format!("tap-code-core-{version}-release.json"),
            info.to_string().into_bytes(),
        )];
        assets.extend(self.bundle(
            format!("tap-code-core-{version}-{PLATFORM}.tar.gz"),
            pack(temp.path(), "tap-code"),
            sum,
        ));
        self.publish(format!("core-{version}"), assets);
    }

    fn web(&mut self, version: &str, needs: &str, level: u32) {
        let temp = tempfile::tempdir().unwrap();
        let meta = web_files(&temp.path().join("tap-code-web"), version, needs, level);
        let mut assets = vec![self.asset(
            format!("Tap-Code-{version}-release.json"),
            meta.to_string().into_bytes(),
        )];
        assets.extend(self.bundle(
            format!("Tap-Code-{version}-web.tar.gz"),
            pack(temp.path(), "tap-code-web"),
            None,
        ));
        self.publish(format!("app-{version}"), assets);
    }
}

/// 一個部署（執行內核與網頁版都是 pre-0.2.1）、它的後端與假的 GitHub。
struct World {
    work: tempfile::TempDir,
    site: Shared,
    token: String,
    server: Child,
    base: String,
    client: reqwest::Client,
}

impl Drop for World {
    fn drop(&mut self) {
        let _ = self.server.kill();
        let _ = self.server.wait();
        // 還在等後端回來的腳本（測試中途失敗時）：讓它結束。
        let _ = fs::remove_file(self.work.path().join("hold"));
        let _ = fs::write(self.work.path().join("up"), "");
    }
}

fn boot(work: &Path, api: &str) -> (Child, String) {
    let mut child = Command::new(SERVER)
        .arg("--data-dir")
        .arg(work.join("data"))
        .args(["serve", "--listen", "127.0.0.1:0", "--release-dir"])
        .arg(work.join("tap-code/current"))
        .env("HOME", work)
        .env("TAP_CODE_UPDATE_API", api)
        .env("TAP_CODE_UPDATE_RUNNER", "direct")
        .env("TAP_CODE_PREFIX", work)
        .env("TAP_CODE_HOLD", "0")
        .env_remove("TAP_CODE_UPDATE_REPO")
        .env_remove("TAP_CODE_SERVICE_APP")
        .env_remove("TAP_CODE_SESSION")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let base = format!("http://{}", crate::common::listening_address(&mut child));
    fs::write(work.join("pid"), child.id().to_string()).unwrap();
    fs::write(work.join("up"), "").unwrap();
    (child, base)
}

impl World {
    async fn new(publish: impl FnOnce(&mut Site)) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let site = Arc::new(Mutex::new(Site {
            base: format!("http://{}", listener.local_addr().unwrap()),
            ..Site::default()
        }));
        publish(&mut site.lock().unwrap());
        let router = Router::new()
            .route(
                "/repos/{owner}/{repo}/releases",
                get(|State(site): State<Shared>| async move {
                    axum::Json(site.lock().unwrap().releases.clone())
                }),
            )
            .route("/files/{name}", get(file))
            .with_state(Arc::clone(&site));
        tokio::spawn(async move { axum::serve(listener, router).await });

        let work = tempfile::tempdir().unwrap();
        let app = work.path().join("tap-code");
        let release = app.join("releases/20260101T000000Z-pre-0.2.1");
        write(
            release.join("release.json"),
            r#"{"version":"pre-0.2.1","serverTree":"tree-pre-0.2.1","channel":"preview"}"#,
        );
        write(release.join("tap-code"), "exit 0\n");
        write(release.join("tap-code-server"), "#!/bin/sh\n");
        std::os::unix::fs::symlink("releases/20260101T000000Z-pre-0.2.1", app.join("current"))
            .unwrap();
        web_files(
            &app.join("web-client/releases/pre-0.2.1"),
            "pre-0.2.1",
            "pre-0.0.1",
            1,
        );
        std::os::unix::fs::symlink("releases/pre-0.2.1", app.join("web-client/current")).unwrap();
        write(work.path().join("data/update-channel"), "preview\n");
        write(work.path().join("data/web-update-channel"), "preview\n");
        write(work.path().join("mode"), "ok");
        let created = Command::new(SERVER)
            .arg("--data-dir")
            .arg(work.path().join("data"))
            .args(["token", "create"])
            .output()
            .unwrap();
        let token = serde_json::from_slice::<Value>(&created.stdout).unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();
        let api = site.lock().unwrap().base.clone();
        let (server, base) = boot(work.path(), &api);
        Self {
            work,
            site,
            token,
            server,
            base,
            client: reqwest::Client::builder()
                .timeout(Duration::from_secs(20))
                .build()
                .unwrap(),
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.work.path().join(name)
    }

    fn mode(&self, mode: &str) {
        fs::write(self.path("mode"), mode).unwrap();
    }

    fn hold_file(&self, name: Option<&str>) {
        self.site.lock().unwrap().held = name.map(str::to_string);
    }

    fn restart(&mut self) {
        let _ = self.server.kill();
        let _ = self.server.wait();
        let api = self.site.lock().unwrap().base.clone();
        (self.server, self.base) = boot(self.work.path(), &api);
    }

    async fn call(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        let mut request = self
            .client
            .request(
                method.parse().unwrap(),
                format!("{}/api/v1{path}", self.base),
            )
            .bearer_auth(&self.token);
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
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }

    async fn events(&self) -> Events {
        let url = format!("{}/api/v1/events", self.base.replacen("http", "ws", 1));
        let (mut events, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        let auth = json!({ "type": "auth", "token": self.token }).to_string();
        events.send(Message::Text(auth.into())).await.unwrap();
        events
    }

    async fn all(&self) -> Value {
        self.call("GET", "/system/update/summary", None).await.1["all"].clone()
    }

    async fn run(&self) -> Value {
        self.all().await["run"].clone()
    }

    /// 啟動；`confirmed` 沒寫的後果算沒有確認。
    async fn start(&self, id: &str, confirmed: Value) -> (u16, Value) {
        let mut all =
            json!({"restart":false,"unheldSessions":0,"migrate":false,"channelSwitch":false});
        for (key, value) in confirmed.as_object().unwrap() {
            all[key] = value.clone();
        }
        self.call(
            "POST",
            "/system/update/all",
            Some(json!({ "requestId": id, "confirmed": all })),
        )
        .await
    }

    async fn begin(&self) -> String {
        let (code, reply) = self.start("r1", json!({ "restart": true })).await;
        assert_eq!(code, 202, "{reply}");
        reply["run"]["id"].as_str().unwrap().to_string()
    }

    /// 等到 `ready`；後端被腳本結束時重新啟動（先呼叫 `down`，可以改停機期間的狀態檔）。
    async fn until(&mut self, down: impl Fn(&Path), ready: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(60);
        loop {
            if self.server.try_wait().unwrap().is_some() {
                down(self.work.path());
                self.restart();
            }
            let request = self
                .client
                .get(format!("{}/api/v1/system/update/summary", self.base))
                .bearer_auth(&self.token)
                .send();
            let mut last = Value::Null;
            if let Ok(response) = request.await {
                if let Ok(bytes) = response.bytes().await {
                    let value: Value = serde_json::from_slice(&bytes).unwrap_or_default();
                    last = value["all"]["run"].clone();
                    if ready(&last) {
                        return last;
                    }
                }
            }
            assert!(Instant::now() < deadline, "逾時：{last}");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    async fn finish(&mut self) -> Value {
        self.until(|_| {}, |run| run["step"] == "done").await
    }

    fn launches(&self) -> usize {
        fs::read_to_string(self.path("launches")).map_or(0, |text| text.lines().count())
    }

    fn core_version(&self) -> String {
        let info: Value =
            serde_json::from_slice(&fs::read(self.path("tap-code/current/release.json")).unwrap())
                .unwrap();
        info["version"].as_str().unwrap().to_string()
    }

    fn web_version(&self) -> String {
        let meta = fs::read(self.path("tap-code/web-client/current/web-release.json")).unwrap();
        serde_json::from_slice::<Value>(&meta).unwrap()["version"]
            .as_str()
            .unwrap()
            .to_string()
    }
}

type Events =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// 下一則更新摘要（連線之後先收到一份現況）。
async fn next_update(events: &mut Events) -> Value {
    let wait = async {
        while let Some(message) = events.next().await {
            if let Message::Text(text) = message.unwrap() {
                let mut value: Value = serde_json::from_str(&text).unwrap();
                if value["type"] == "update" {
                    return value["summary"].take();
                }
            }
        }
        panic!("事件連線中斷");
    };
    tokio::time::timeout(Duration::from_secs(5), wait)
        .await
        .expect("沒有收到更新摘要")
}

/// 把狀態檔裡最後的更新時間往前推。
fn age_state(work: &Path, minutes: u64) {
    let path = work.join("data/update-all.json");
    let mut run: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    run["updatedAt"] = json!(run["updatedAt"].as_u64().unwrap() - minutes * 60_000);
    fs::write(path, run.to_string()).unwrap();
}

const CORE_BUNDLE: &str = "tar.gz";

#[tokio::test]
async fn both_parts_are_updated_after_one_confirmation_across_restarts() {
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        // 正在用的執行內核配不上，要等它換過。
        site.web("pre-0.2.2", "pre-0.2.2", 1);
    })
    .await;
    let (code, info) = world.call("GET", "/info", None).await;
    assert_eq!(code, 200);
    assert_eq!(info["capabilities"]["updateAll"], true);
    // 還沒檢查過：沒有計畫，也沒有紀錄。
    assert_eq!(
        world.all().await,
        json!({ "supported": true, "plan": null, "run": null })
    );
    world.call("POST", "/system/update/check", None).await;
    world.call("POST", "/system/web-update/check", None).await;
    let plan = world.all().await["plan"].clone();
    assert_eq!(plan["core"]["from"], "pre-0.2.1");
    assert_eq!(plan["core"]["to"], "pre-0.2.2");
    assert_eq!(plan["core"]["channelSwitch"], false);
    assert_eq!(plan["web"]["to"], "pre-0.2.2");
    assert_eq!(plan["web"]["bundled"], false);
    assert!(plan["core"]["size"].as_u64().unwrap() > 0);
    assert!(plan["checkedAt"].as_u64().unwrap() > 0);
    assert_eq!(plan["restart"], true);
    assert_eq!(plan["unheldSessions"], 0);
    assert_eq!(plan["migrate"], false);

    // 沒有確認、或確認的後果比較輕：不開始，附上現在的計畫。
    let (code, reply) = world
        .call(
            "POST",
            "/system/update/all",
            Some(json!({ "requestId": "r0" })),
        )
        .await;
    assert_eq!(
        (code, &reply["code"]),
        (409, &json!("confirmation_required"))
    );
    assert_eq!(reply["plan"], plan);
    let (code, reply) = world.start("r0", json!({})).await;
    assert_eq!(
        (code, &reply["code"]),
        (409, &json!("confirmation_required"))
    );
    assert_eq!(world.run().await, Value::Null);

    // 下載到一半後端被結束：重新啟動後接著做。
    world.hold_file(Some(CORE_BUNDLE));
    let id = world.begin().await;
    world
        .until(|_| {}, |run| run["items"]["core"]["state"] == "downloading")
        .await;
    let file = world.path("data/update-all.json");
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    world.restart();
    // 接著做的期間照樣擋住手動操作，另一台裝置再按也是同一筆。
    let (_, again) = world.start("r2", json!({ "restart": true })).await;
    assert_eq!(again["run"]["id"], id.as_str());
    for (method, path, body) in [
        ("POST", "/system/update/download", None),
        ("POST", "/system/update/apply", None),
        ("POST", "/system/update/rollback", None),
        ("POST", "/system/service/restart", None),
        (
            "PUT",
            "/system/update/channel",
            Some(json!({ "channel": "stable" })),
        ),
        (
            "PUT",
            "/system/update/dev",
            Some(json!({ "enabled": false })),
        ),
        ("POST", "/system/web-update/fetch", None),
        ("POST", "/system/web-update/apply", None),
        ("POST", "/system/web-update/rollback", None),
        (
            "PUT",
            "/system/web-update/channel",
            Some(json!({ "channel": "stable" })),
        ),
        (
            "PUT",
            "/system/web-update/dev",
            Some(json!({ "enabled": false })),
        ),
    ] {
        let (code, reply) = world.call(method, path, body).await;
        assert_eq!(code, 400, "{path} {reply}");
        assert_eq!(reply["error"], "正在执行全部更新", "{path}");
    }

    // 腳本停在換版本之前：已經開始套用，不能取消。
    fs::write(world.path("hold"), "").unwrap();
    world.hold_file(None);
    let run = world.until(|_| {}, |run| run["step"] == "wait_core").await;
    assert_eq!(run["cancellable"], false);
    assert_eq!(run["items"]["core"]["state"], "applying");
    assert_eq!(run["items"]["web"]["state"], "ready");
    let (code, reply) = world
        .call(
            "POST",
            "/system/update/all/cancel",
            Some(json!({ "runId": id })),
        )
        .await;
    assert_eq!((code, &reply["code"]), (409, &json!("not_cancellable")));
    let (code, reply) = world
        .call(
            "POST",
            "/system/update/all/cancel",
            Some(json!({ "runId": "u-other" })),
        )
        .await;
    assert_eq!((code, &reply["code"]), (409, &json!("run_not_found")));
    // 腳本還在執行時後端自己重啟：接著等同一個腳本，不再啟動一個。
    world.restart();
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(world.launches(), 1);
    fs::remove_file(world.path("hold")).unwrap();

    let run = world.finish().await;
    assert_eq!(run["id"], id.as_str());
    assert_eq!(run["state"], "succeeded", "{run}");
    assert_eq!(run["items"]["core"]["state"], "succeeded");
    assert_eq!(run["items"]["web"]["state"], "succeeded");
    assert_eq!(run["items"]["web"]["to"], "pre-0.2.2");
    assert_eq!(world.launches(), 1);
    assert_eq!(world.core_version(), "pre-0.2.2");
    assert_eq!(world.web_version(), "pre-0.2.2");
    let page = world.client.get(&world.base).send().await.unwrap();
    assert_eq!(page.text().await.unwrap(), "<html>web pre-0.2.2</html>");

    // 同一個 requestId 重送：原來的結果；新的一次：沒有可以更新的。
    let (_, again) = world.start("r1", json!({})).await;
    assert_eq!(again["run"]["id"], id.as_str());
    assert_eq!(again["run"]["state"], "succeeded");
    assert_eq!(world.all().await["plan"], Value::Null);
    world.start("r3", json!({})).await;
    let run = world.finish().await;
    assert_ne!(run["id"], id.as_str());
    assert_eq!(run["state"], "up_to_date");
    assert_eq!(world.launches(), 1);
    // 做完之後手動操作恢復。
    let (code, _) = world
        .call(
            "PUT",
            "/system/update/channel",
            Some(json!({ "channel": "preview" })),
        )
        .await;
    assert_eq!(code, 200);
}

#[tokio::test]
async fn a_rolled_back_core_never_gets_the_web_client_that_needs_it() {
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.2.2", 1);
    })
    .await;
    world.mode("rollback");
    world.begin().await;
    let run = world.finish().await;
    assert_eq!(run["state"], "failed", "{run}");
    assert_eq!(run["code"], "core_rolled_back");
    assert_eq!(run["error"], "新版本未能启动，已恢复到 pre-0.2.1");
    assert_eq!(run["items"]["core"]["code"], "core_rolled_back");
    assert_eq!(run["items"]["web"]["state"], "skipped");
    assert_eq!(run["items"]["web"]["code"], "core_not_updated");
    assert_eq!(world.launches(), 1);
    assert_eq!(world.core_version(), "pre-0.2.1");
    assert_eq!(world.web_version(), "pre-0.2.1");
    // 之後手動套用也換不上它。
    let (code, _) = world.call("POST", "/system/web-update/apply", None).await;
    assert_eq!(code, 400);
    assert_eq!(world.web_version(), "pre-0.2.1");
}

#[tokio::test]
async fn a_failed_core_still_lets_a_matching_web_client_through() {
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.0.1", 1);
    })
    .await;
    world.mode("fail");
    world.begin().await;
    let run = world.finish().await;
    assert_eq!(run["state"], "partial", "{run}");
    assert_eq!(run["code"], "core_failed");
    assert_eq!(run["error"], "磁盘空间不足");
    assert_eq!(run["items"]["web"]["state"], "succeeded");
    assert_eq!(world.core_version(), "pre-0.2.1");
    assert_eq!(world.web_version(), "pre-0.2.2");

    // 再按一次只做剩下的。
    world.mode("ok");
    let (code, _) = world.start("r2", json!({ "restart": true })).await;
    assert_eq!(code, 202);
    let run = world.finish().await;
    assert_eq!(run["state"], "succeeded", "{run}");
    assert_eq!(run["items"]["web"]["code"], "up_to_date");
    assert_eq!(world.core_version(), "pre-0.2.2");
    assert_eq!(world.launches(), 2);
}

#[tokio::test]
async fn a_power_cut_before_the_switch_is_reported_and_not_retried() {
    let mut world = World::new(|site| site.core("pre-0.2.2", 1, None)).await;
    world.mode("cut");
    world.begin().await;
    let run = world.finish().await;
    assert_eq!(run["state"], "failed", "{run}");
    assert_eq!(run["code"], "interrupted");
    assert_eq!(world.launches(), 1);
    assert_eq!(world.core_version(), "pre-0.2.1");
}

#[tokio::test]
async fn a_power_cut_after_the_switch_counts_as_updated_and_the_web_client_follows() {
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.2.2", 1);
    })
    .await;
    world.mode("power");
    world.begin().await;
    let run = world.finish().await;
    assert_eq!(run["state"], "succeeded", "{run}");
    assert_eq!(world.launches(), 1);
    assert_eq!(world.core_version(), "pre-0.2.2");
    assert_eq!(world.web_version(), "pre-0.2.2");
}

#[tokio::test]
async fn long_outages_give_up_instead_of_continuing() {
    // 還沒套用時停機超過半小時：什麼都不換。
    let mut before = World::new(|site| site.core("pre-0.2.2", 1, None)).await;
    // 換過執行內核之後停機超過一天：不再補做網頁版。
    let mut after = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.2.2", 1);
    })
    .await;
    before.hold_file(Some(CORE_BUNDLE));
    before.begin().await;
    before
        .until(|_| {}, |run| run["items"]["core"]["state"] == "downloading")
        .await;
    let _ = before.server.kill();
    let _ = before.server.wait();
    age_state(before.work.path(), 31);
    before.hold_file(None);
    before.restart();
    let run = before.finish().await;
    assert_eq!(run["state"], "expired", "{run}");
    assert_eq!(run["code"], "expired");
    assert_eq!(before.launches(), 0);
    assert_eq!(before.core_version(), "pre-0.2.1");

    after.begin().await;
    let run = after
        .until(|work| age_state(work, 25 * 60), |run| run["step"] == "done")
        .await;
    assert_eq!(run["state"], "expired", "{run}");
    assert_eq!(run["items"]["core"]["state"], "succeeded");
    assert_eq!(run["items"]["web"]["code"], "expired");
    assert_eq!(after.core_version(), "pre-0.2.2");
    assert_eq!(after.web_version(), "pre-0.2.1");
}

#[tokio::test]
async fn heavier_consequences_than_confirmed_change_nothing() {
    // 啟動時還沒檢查過，檢查之後才知道要重啟。
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.0.1", 1);
    })
    .await;
    let (code, _) = world.start("r1", json!({})).await;
    assert_eq!(code, 202);
    let run = world.finish().await;
    assert_eq!(run["state"], "failed", "{run}");
    assert_eq!(run["code"], "confirmation_changed");
    for part in ["core", "web"] {
        assert_eq!(run["items"][part]["state"], "skipped", "{run}");
        assert_eq!(run["items"][part]["code"], "confirmation_changed");
    }
    assert!(!world.path("tap-code/pending").exists());

    // 確認之後才開始、會被重啟結束的會話：下載好之後停下，同樣什麼都不換。
    let project = world.path("demo");
    fs::create_dir(&project).unwrap();
    let (_, project) = world
        .call(
            "POST",
            "/projects",
            Some(json!({ "name": "测试", "path": project })),
        )
        .await;
    let shell = json!({ "projectId": project["id"], "agent": "shell", "args": ["-c", "cat"] });
    let (code, session) = world.call("POST", "/sessions", Some(shell.clone())).await;
    assert_eq!(code, 201, "{session}");
    assert_eq!(world.all().await["plan"]["unheldSessions"], 1);
    let (code, reply) = world.start("r2", json!({ "restart": true })).await;
    assert_eq!(
        (code, &reply["code"]),
        (409, &json!("confirmation_required"))
    );
    assert_eq!(reply["plan"]["unheldSessions"], 1);
    world.hold_file(Some(CORE_BUNDLE));
    let (code, _) = world
        .start("r2", json!({ "restart": true, "unheldSessions": 1 }))
        .await;
    assert_eq!(code, 202);
    world
        .until(|_| {}, |run| run["items"]["core"]["state"] == "downloading")
        .await;
    let (code, _) = world.call("POST", "/sessions", Some(shell)).await;
    assert_eq!(code, 201);
    world.hold_file(None);
    let run = world.finish().await;
    assert_eq!(run["code"], "confirmation_changed", "{run}");
    assert_eq!(run["error"], "重新启动将结束更多会话，请重新确认");
    assert_eq!(world.launches(), 0);
    assert_eq!(world.core_version(), "pre-0.2.1");
    assert_eq!(world.web_version(), "pre-0.2.1");
    // 下載好的留著，再確認一次就能接著套用。
    let (_, status) = world.call("GET", "/system/update", None).await;
    assert_eq!(status["download"]["state"], "ready");
}

#[tokio::test]
async fn versions_changed_elsewhere_meanwhile_are_not_downgraded() {
    let mut world = World::new(|site| {
        site.core("pre-0.2.2", 1, None);
        site.web("pre-0.2.2", "pre-0.0.1", 1);
    })
    .await;
    world.hold_file(Some(CORE_BUNDLE));
    world.begin().await;
    world
        .until(|_| {}, |run| run["items"]["core"]["state"] == "downloading")
        .await;
    // 命令列在下載期間換上了更新的兩份。
    let app = world.path("tap-code");
    let release = app.join("releases/20270101T000000Z-pre-0.2.5");
    write(
        release.join("release.json"),
        r#"{"version":"pre-0.2.5","serverTree":"tree-pre-0.2.1","channel":"preview"}"#,
    );
    write(release.join("tap-code"), "exit 0\n");
    write(release.join("tap-code-server"), "#!/bin/sh\n");
    web_files(
        &app.join("web-client/releases/pre-0.2.5"),
        "pre-0.2.5",
        "pre-0.0.1",
        1,
    );
    for (link, target) in [
        ("current", "releases/20270101T000000Z-pre-0.2.5"),
        ("web-client/current", "releases/pre-0.2.5"),
    ] {
        fs::remove_file(app.join(link)).unwrap();
        std::os::unix::fs::symlink(target, app.join(link)).unwrap();
    }
    world.hold_file(None);
    let run = world.finish().await;
    assert_eq!(run["state"], "up_to_date", "{run}");
    assert_eq!(run["items"]["core"]["code"], "up_to_date");
    assert_eq!(run["items"]["web"]["code"], "up_to_date");
    assert_eq!(world.launches(), 0);
    assert_eq!(world.core_version(), "pre-0.2.5");
    assert_eq!(world.web_version(), "pre-0.2.5");
}

#[tokio::test]
async fn broken_downloads_only_stop_what_depends_on_them() {
    // 校驗碼不符的執行內核不換；不依賴它的網頁版照常換上。
    let mut corrupt = World::new(|site| {
        site.core("pre-0.2.2", 1, Some(&"a".repeat(64)));
        site.web("pre-0.2.2", "pre-0.0.1", 1);
    })
    .await;
    // 新的執行內核不再支援正在用的網頁版，而新的網頁版下載不到：兩個都不換。
    let mut needed = World::new(|site| {
        site.core("pre-0.2.2", 2, None);
        site.web("pre-0.2.2", "pre-0.2.2", 2);
        site.files.remove("Tap-Code-pre-0.2.2-web.tar.gz");
    })
    .await;
    corrupt.begin().await;
    let run = corrupt.finish().await;
    assert_eq!(run["state"], "partial", "{run}");
    assert_eq!(run["code"], "verify_failed");
    assert_eq!(run["items"]["web"]["state"], "succeeded");
    assert_eq!(corrupt.launches(), 0);
    assert_eq!(corrupt.web_version(), "pre-0.2.2");

    needed.begin().await;
    let run = needed.finish().await;
    assert_eq!(run["state"], "failed", "{run}");
    assert_eq!(run["items"]["core"]["code"], "web_required");
    assert_eq!(run["items"]["web"]["code"], "download_failed");
    assert_eq!(needed.launches(), 0);
    assert_eq!(needed.core_version(), "pre-0.2.1");
}

#[tokio::test]
async fn a_download_can_be_cancelled_and_picked_up_by_hand() {
    let mut world = World::new(|site| site.core("pre-0.2.2", 1, None)).await;
    world.hold_file(Some(CORE_BUNDLE));
    let id = world.begin().await;
    let run = world
        .until(|_| {}, |run| run["items"]["core"]["state"] == "downloading")
        .await;
    assert_eq!(run["cancellable"], true);
    let (code, reply) = world
        .call(
            "POST",
            "/system/update/all/cancel",
            Some(json!({ "runId": id })),
        )
        .await;
    assert_eq!(code, 200, "{reply}");
    assert_eq!(reply["run"]["state"], "cancelled");
    assert_eq!(reply["run"]["items"]["core"]["code"], "cancelled");
    world.hold_file(None);
    assert_eq!(world.launches(), 0);
    let (code, _) = world.call("POST", "/system/update/download", None).await;
    assert_eq!(code, 200);
    // 手動下載還在進行、或做完了：前者擋住，後者可以開始。
    let mut ready = false;
    for _ in 0..200 {
        let (_, status) = world.call("GET", "/system/update", None).await;
        ready = status["download"]["state"] == "ready";
        if ready {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(ready);
}

#[tokio::test]
async fn manual_downloads_keep_it_from_starting() {
    let world = World::new(|site| site.core("pre-0.2.2", 1, None)).await;
    world.call("POST", "/system/update/check", None).await;
    world.hold_file(Some(CORE_BUNDLE));
    let (code, _) = world.call("POST", "/system/update/download", None).await;
    assert_eq!(code, 200);
    let (code, reply) = world.start("r1", json!({ "restart": true })).await;
    assert_eq!((code, &reply["code"]), (409, &json!("update_busy")));
    assert_eq!(world.run().await, Value::Null);
}

#[tokio::test]
async fn a_newer_web_client_alone_does_not_restart() {
    let mut world = World::new(|site| site.web("pre-0.2.2", "pre-0.0.1", 1)).await;
    let pid = world.server.id();
    let (code, _) = world.start("r1", json!({})).await;
    assert_eq!(code, 202);
    let run = world.finish().await;
    assert_eq!(run["state"], "succeeded", "{run}");
    assert_eq!(run["items"]["core"]["code"], "up_to_date");
    assert_eq!(world.web_version(), "pre-0.2.2");
    assert_eq!(world.server.id(), pid);
    assert_eq!(world.launches(), 0);
}

#[tokio::test]
async fn a_finished_web_check_is_pushed_without_a_core_update() {
    let world = World::new(|_| {}).await;
    let mut events = world.events().await;
    let before = next_update(&mut events).await;
    assert_eq!(before["all"]["plan"], Value::Null, "{before}");

    world.site.lock().unwrap().web("pre-0.2.2", "pre-0.0.1", 1);
    let (code, _) = world.call("POST", "/system/web-update/check", None).await;
    assert_eq!(code, 200);
    let after = next_update(&mut events).await;
    assert_eq!(after["all"]["plan"]["web"]["to"], "pre-0.2.2", "{after}");
    assert_eq!(after["all"]["plan"]["core"], Value::Null, "{after}");
}

#[tokio::test]
async fn only_direct_connections_can_start_and_a_damaged_record_is_ignored() {
    let mut world = World::new(|_| {}).await;
    // 中轉：開了遠端管理也不行，只能看進度。
    let (code, _) = world
        .call(
            "PUT",
            "/system/relay-admin",
            Some(json!({ "enabled": true })),
        )
        .await;
    assert_eq!(code, 200);
    for path in ["/system/update/all", "/system/update/all/cancel"] {
        let url = format!("{}/api/v1{path}", world.base);
        let relayed = world
            .client
            .post(&url)
            .bearer_auth(&world.token)
            .header("x-tap-code-relay", "1")
            .body(json!({ "requestId": "r1", "runId": "u" }).to_string())
            .send()
            .await
            .unwrap();
        assert_eq!(relayed.status(), 403);
        let reply: Value = serde_json::from_slice(&relayed.bytes().await.unwrap()).unwrap();
        assert_eq!(reply["code"], "direct_connection_required");
        assert_eq!(world.client.post(&url).send().await.unwrap().status(), 401);
    }
    let summary = world
        .client
        .get(format!("{}/api/v1/system/update/summary", world.base))
        .bearer_auth(&world.token)
        .header("x-tap-code-relay", "1")
        .send()
        .await
        .unwrap();
    let summary: Value = serde_json::from_slice(&summary.bytes().await.unwrap()).unwrap();
    assert_eq!(summary["all"]["supported"], false);
    assert_eq!(summary["all"]["reason"], "direct_connection_required");

    // 狀態檔壞了或格式不認得：當成沒有紀錄，照樣可以更新。
    for text in ["{", r#"{"format":99,"state":"running"}"#] {
        fs::write(world.path("data/update-all.json"), text).unwrap();
        world.restart();
        assert_eq!(world.run().await, Value::Null);
    }
    let (code, _) = world.start("r1", json!({})).await;
    assert_eq!(code, 202);
    assert_eq!(world.finish().await["state"], "up_to_date");
}
