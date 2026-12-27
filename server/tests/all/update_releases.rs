//! 照 Release 清單找新版：用假的 GitHub 跑命令列的
//! `tap-code-server update check`（部署腳本的 tap-code update 用的同一段），看切換發佈格式前後找到哪一版。
//! - 切換之前只有舊格式：照以前從滾動的 preview Release 挑。
//! - 切換之後：橋接版（舊格式）換到新格式；裝的是新格式時不取凍結的舊格式，不會新舊來回換版。
//! - 網頁版單獨更新（第 4.2、4.3 節）：`update check` 印出用戶端這條線的網頁版、比正在提供的新不新、被不被擋；
//!   `update fetch` 下載、核對、解開在 pending/web-<版本>/，不安全或校驗碼不符的整份拒絕。

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use axum::{
    extract::{Path as UrlPath, Query, State},
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use serde_json::{json, Value};

const REPO: &str = "acme/tap";

/// 這一份後端要裝的平台（跟 server/src/update.rs 的 PLATFORM 一樣算）。
fn platform() -> &'static str {
    if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
        "windows-x64"
    } else if cfg!(all(target_os = "windows", target_arch = "aarch64")) {
        "windows-arm64"
    } else if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        "macos-arm64"
    } else if cfg!(target_os = "macos") {
        "macos-x64"
    } else if cfg!(target_arch = "aarch64") {
        "linux-arm64"
    } else {
        "linux-x64"
    }
}

fn ext(platform: &str) -> &'static str {
    if platform.starts_with("windows-") {
        "zip"
    } else {
        "tar.gz"
    }
}

/// 假的 GitHub 現在的樣子：清單的每一頁、直接讀的 preview Release、可以下載的檔、網頁 releases/latest 轉到哪裡。
#[derive(Default)]
struct Fake {
    base: String,
    pages: Vec<Vec<Value>>,
    preview: Option<Value>,
    files: HashMap<String, Vec<u8>>,
    /// 網頁的 releases/latest 轉到的位址（從 base 起算的路徑）
    latest: Option<String>,
    /// 清單回「配額用完」：403（x-ratelimit-remaining: 0）或 429
    limited: Option<StatusCode>,
    /// 收到的請求（路徑與查詢字串）
    hits: Vec<String>,
}

type Shared = Arc<Mutex<Fake>>;

impl Fake {
    fn asset(&mut self, name: &str, body: Vec<u8>, label: Option<String>) -> Value {
        let id = self.files.len() + 1;
        let url = format!("{}/files/{name}", self.base);
        let size = body.len();
        self.files.insert(name.to_string(), body);
        json!({
            "id": id,
            "name": name,
            "size": size,
            "label": label.unwrap_or_default(),
            "url": url,
            "browser_download_url": url,
        })
    }

    fn release(&self, tag: &str, prerelease: bool, assets: Vec<Value>) -> Value {
        json!({
            "tag_name": tag,
            "draft": false,
            "prerelease": prerelease,
            "html_url": format!("{}/{REPO}/releases/tag/{tag}", self.base),
            "body": format!("## {tag}"),
            "published_at": "2026-12-18T08:00:00Z",
            "assets": assets,
        })
    }

    fn sum(name: &str) -> Vec<u8> {
        format!("{}  {name}\n", "a".repeat(64)).into_bytes()
    }

    /// 版本資訊與這些平台的包、校驗碼（`prefix` 是 `tap-code-core-` 或舊格式的 `tap-code-`）。
    fn bundles(&mut self, prefix: &str, version: &str, platforms: &[&str]) -> Vec<Value> {
        let info = json!({ "version": version, "serverTree": "s1", "webTree": "w1" });
        let mut assets = vec![self.asset(
            &format!("{prefix}{version}-release.json"),
            info.to_string().into_bytes(),
            None,
        )];
        for platform in platforms {
            let name = format!("{prefix}{version}-{platform}.{}", ext(platform));
            assets.push(self.asset(&name, b"bundle".to_vec(), None));
            assets.push(self.asset(&format!("{name}.sha256"), Self::sum(&name), None));
        }
        assets
    }

    /// 執行內核的一版（新格式）。
    fn core(&mut self, version: &str, platforms: &[&str]) -> Value {
        let assets = self.bundles("tap-code-core-", version, platforms);
        self.release(&format!("core-{version}"), version.contains('-'), assets)
    }

    /// 用戶端的一版（新格式）：iOS 與 Android 的 App，標籤寫著內部建置號。
    fn app(&mut self, version: &str, build: u64) -> Value {
        let mut assets = vec![self.asset(
            &format!("Tap-Code-{version}-release.json"),
            json!({ "version": version, "build": build })
                .to_string()
                .into_bytes(),
            None,
        )];
        for file in ["ios-unsigned.ipa", "android-arm64.apk"] {
            let name = format!("Tap-Code-{version}-{file}");
            assets.push(self.asset(
                &name,
                b"app".to_vec(),
                Some(format!("{name} (build {build})")),
            ));
            assets.push(self.asset(&format!("{name}.sha256"), Self::sum(&name), None));
        }
        self.release(&format!("app-{version}"), version.contains('-'), assets)
    }

    /// 用戶端只帶網頁版的一版：版本資訊（建置號、minCore）、網頁版的包（`archive`）與它的校驗碼（`sum` 給了就用它）。
    fn web(
        &mut self,
        version: &str,
        build: u64,
        min_core: &str,
        archive: Vec<u8>,
        sum: Option<String>,
    ) -> Value {
        let name = format!("Tap-Code-{version}-web.tar.gz");
        let digest = sum.unwrap_or_else(|| sha256(&archive));
        let assets = vec![
            self.asset(
                &format!("Tap-Code-{version}-release.json"),
                json!({ "version": version, "build": build, "minCore": min_core, "platforms": ["web"] })
                    .to_string()
                    .into_bytes(),
                None,
            ),
            self.asset(&name, archive, None),
            self.asset(
                &format!("{name}.sha256"),
                format!("{digest}  {name}\n").into_bytes(),
                None,
            ),
        ];
        self.release(&format!("app-{version}"), version.contains('-'), assets)
    }

    /// 切換之前滾動的 preview Release：舊格式的包、固定別名與固定檔名的 App。
    fn legacy_preview(&mut self, version: &str, build: u64) -> Value {
        let platform = platform();
        let mut assets = self.bundles("tap-code-", version, &[platform]);
        let alias = format!("tap-code-{platform}.{}", ext(platform));
        assets.push(self.asset(&alias, b"bundle".to_vec(), None));
        for name in ["Tap-Code-ios-unsigned.ipa", "Tap-Code-android-arm64.apk"] {
            assets.push(self.asset(
                name,
                b"app".to_vec(),
                Some(format!("{name} (build {build})")),
            ));
        }
        self.release("preview", true, assets)
    }
}

async fn list(
    State(fake): State<Shared>,
    Query(query): Query<HashMap<String, String>>,
) -> Response {
    let mut fake = fake.lock().unwrap();
    let page = query
        .get("page")
        .and_then(|page| page.parse::<usize>().ok())
        .unwrap_or(1);
    let per_page = query.get("per_page").cloned().unwrap_or_default();
    fake.hits
        .push(format!("list page={page} per_page={per_page}"));
    match fake.limited {
        Some(StatusCode::TOO_MANY_REQUESTS) => {
            return (
                StatusCode::TOO_MANY_REQUESTS,
                [("retry-after", "60")],
                "slow down",
            )
                .into_response();
        }
        Some(status) => {
            return (
                status,
                [("x-ratelimit-remaining", "0")],
                "API rate limit exceeded",
            )
                .into_response();
        }
        None => {}
    }
    let items = fake.pages.get(page - 1).cloned().unwrap_or_default();
    axum::Json(Value::Array(items)).into_response()
}

async fn tagged_preview(State(fake): State<Shared>) -> Response {
    let mut fake = fake.lock().unwrap();
    fake.hits.push("tags/preview".into());
    match fake.preview.clone() {
        Some(release) => axum::Json(release).into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

async fn api_latest(State(fake): State<Shared>) -> Response {
    fake.lock().unwrap().hits.push("api latest".into());
    StatusCode::NOT_FOUND.into_response()
}

async fn file(State(fake): State<Shared>, UrlPath(name): UrlPath<String>) -> Response {
    let mut fake = fake.lock().unwrap();
    fake.hits.push(format!("file {name}"));
    match fake.files.get(&name) {
        Some(body) => body.clone().into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

async fn web_latest(State(fake): State<Shared>) -> Response {
    let mut fake = fake.lock().unwrap();
    fake.hits.push("web latest".into());
    let location = fake
        .latest
        .clone()
        .unwrap_or_else(|| format!("/{REPO}/releases"));
    (
        StatusCode::FOUND,
        [(header::LOCATION, format!("{}{location}", fake.base))],
    )
        .into_response()
}

async fn web_download(
    State(fake): State<Shared>,
    UrlPath((_, _, tag, name)): UrlPath<(String, String, String, String)>,
) -> Response {
    let mut fake = fake.lock().unwrap();
    fake.hits.push(format!("web download {tag}/{name}"));
    match fake.files.get(&name) {
        Some(body) => body.clone().into_response(),
        None => StatusCode::NOT_FOUND.into_response(),
    }
}

async fn fake_github() -> Shared {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let fake: Shared = Arc::new(Mutex::new(Fake {
        base: format!("http://{}", listener.local_addr().unwrap()),
        ..Default::default()
    }));
    let app = Router::new()
        .route(&format!("/repos/{REPO}/releases"), get(list))
        .route(
            &format!("/repos/{REPO}/releases/tags/preview"),
            get(tagged_preview),
        )
        .route(&format!("/repos/{REPO}/releases/latest"), get(api_latest))
        .route("/files/{name}", get(file))
        .route(&format!("/{REPO}/releases/latest"), get(web_latest))
        .route(
            "/{owner}/{repo}/releases/download/{tag}/{name}",
            get(web_download),
        )
        .with_state(Arc::clone(&fake));
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    fake
}

/// 命令列的結果：成功時是印出的 `鍵=值`，失敗時是錯誤訊息。
async fn check(
    fake: &Shared,
    work: &Path,
    installed: &str,
    channel: &str,
) -> Result<HashMap<String, String>, String> {
    let current = json!({ "version": installed, "serverTree": "s0" });
    run(fake, work, &current, channel, "check").await
}

/// 照正在用的那一份的版本資訊（`current`）跑 `update check` 或 `update fetch`。
async fn run(
    fake: &Shared,
    work: &Path,
    current: &Value,
    channel: &str,
    command: &str,
) -> Result<HashMap<String, String>, String> {
    let app = work.join("app");
    std::fs::create_dir_all(app.join("current")).unwrap();
    std::fs::write(app.join("current/release.json"), current.to_string()).unwrap();
    let base = fake.lock().unwrap().base.clone();
    let output = tokio::process::Command::new(env!("CARGO_BIN_EXE_tap-code-server"))
        .arg("--data-dir")
        .arg(work.join("data"))
        .args(["update", command, "--app"])
        .arg(&app)
        .args(["--channel", channel])
        .env("TAP_CODE_UPDATE_API", &base)
        .env("TAP_CODE_UPDATE_WEB", &base)
        .env("TAP_CODE_UPDATE_REPO", REPO)
        .env_remove("TAP_CODE_GITHUB_TOKEN")
        .env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .output()
        .await
        .unwrap();
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).into_owned());
    }
    Ok(String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.to_string(), value.to_string()))
        .collect())
}

fn hits(fake: &Shared) -> Vec<String> {
    std::mem::take(&mut fake.lock().unwrap().hits)
}

fn count(hits: &[String], prefix: &str) -> usize {
    hits.iter().filter(|hit| hit.starts_with(prefix)).count()
}

const ALL: [&str; 3] = ["linux-x64", "macos-arm64", "windows-x64"];

#[tokio::test]
async fn before_the_switch_the_rolling_preview_is_read_as_before() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let preview = state.legacy_preview("0.1.0-preview.530", 769);
        state.pages = vec![vec![preview]];
    }
    let found = check(&fake, work.path(), "0.1.0-preview.529", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "0.1.0-preview.530");
    assert_eq!(found["newer"], "yes");
    assert_eq!(found["client_ios"], "769");
    assert_eq!(found["client_android"], "769");
    // 只讀一次清單（一頁就讀完了），preview 在清單裡、不另外讀；API 的 releases/latest 不再讀。
    let seen = hits(&fake);
    assert_eq!(count(&seen, "list page=1 per_page=100"), 1, "{seen:?}");
    assert_eq!(count(&seen, "list"), 1, "{seen:?}");
    assert_eq!(count(&seen, "tags/preview"), 0, "{seen:?}");
    assert_eq!(count(&seen, "api latest"), 0, "{seen:?}");
    // 沒有登入：版本資訊用網頁的下載網址拿（跟 API 的附件網址是同一個檔）。
    assert_eq!(
        count(&seen, "file tap-code-0.1.0-preview.530-release.json"),
        1,
        "{seen:?}"
    );
    // 已是最新：不提示。
    let found = check(&fake, work.path(), "0.1.0-preview.530", "preview")
        .await
        .unwrap();
    assert_eq!(found["newer"], "no");
    // 正式頻道以前只看 releases/latest（vX.Y.Z），滾動的預覽版不看：沒有正式版。
    let found = check(&fake, work.path(), "0.1.0-preview.530", "stable")
        .await
        .unwrap();
    assert_eq!(found["latest"], "");
    assert_eq!(found["newer"], "no");
}

#[tokio::test]
async fn after_the_switch_the_bridge_moves_on_and_never_comes_back() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    let here = platform();
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("pre-0.0.1", &ALL);
        let app = state.app("pre-0.0.1", 770);
        let frozen = state.legacy_preview("0.1.0-preview.530", 769);
        state.pages = vec![vec![core, app, frozen]];
    }
    // 橋接版（舊格式）：新格式一律比較新，號碼看起來變小也換過去。
    let found = check(&fake, work.path(), "0.1.0-preview.530", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.1");
    assert_eq!(found["newer"], "yes");
    assert_eq!(found["client_ios"], "770");
    // 換到新格式之後：凍結的舊格式不取，也不提示。
    let found = check(&fake, work.path(), "pre-0.0.1", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.1");
    assert_eq!(found["newer"], "no");
    // 本機建置跟同一個 cc 的預覽版算同一版。
    let found = check(&fake, work.path(), "pre-0.0.1-local.2", "preview")
        .await
        .unwrap();
    assert_eq!(found["newer"], "no");
    // 裝的是新格式：凍結的 preview 不在清單裡也不另外去讀。
    let seen = hits(&fake);
    assert_eq!(count(&seen, "tags/preview"), 0, "{seen:?}");

    // 下一版發出，但這個平台的包還沒到（晚到的平台）：先用有自己附件的那一版。
    {
        let mut state = fake.lock().unwrap();
        let others: Vec<&str> = ALL
            .iter()
            .copied()
            .filter(|platform| *platform != here)
            .collect();
        let late = state.core("pre-0.0.3", &others);
        let next = state.core("pre-0.0.2", &ALL);
        let mut page = vec![late, next];
        page.extend(state.pages[0].clone());
        state.pages = vec![page];
    }
    let found = check(&fake, work.path(), "pre-0.0.1", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.2");
    assert_eq!(found["newer"], "yes");
    let found = check(&fake, work.path(), "pre-0.0.2", "preview")
        .await
        .unwrap();
    assert_eq!(found["newer"], "no");
    // 還在橋接版的：一樣換到新格式最新、有自己附件的一版。
    let found = check(&fake, work.path(), "0.1.0-preview.530", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.2");
}

#[tokio::test]
async fn older_pages_are_read_only_while_something_is_missing() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        // 第一頁滿了，只有用戶端：執行內核在第二頁。
        let mut first = Vec::new();
        for cc in (2..=101).rev() {
            first.push(state.app(&format!("pre-0.0.{cc}"), 700 + cc));
        }
        let core = state.core("pre-0.0.4", &ALL);
        state.pages = vec![first, vec![core]];
    }
    let found = check(&fake, work.path(), "pre-0.0.3", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.4");
    assert_eq!(found["client_ios"], "801");
    let seen = hits(&fake);
    assert_eq!(count(&seen, "list page=1"), 1, "{seen:?}");
    assert_eq!(count(&seen, "list page=2"), 1, "{seen:?}");
    // 第二頁沒滿：後面沒有了，不讀第三頁。
    assert_eq!(count(&seen, "list page=3"), 0, "{seen:?}");

    // 三頁都滿、都沒有執行內核：最多讀三頁，沒有就是沒有（裝的是新格式，不去讀舊的 preview）。
    {
        let mut state = fake.lock().unwrap();
        let mut pages = Vec::new();
        for page in 0..4u64 {
            let mut items = Vec::new();
            for index in 0..100u64 {
                let cc = 1000 - page * 100 - index;
                items.push(state.app(&format!("pre-0.0.{cc}"), cc));
            }
            pages.push(items);
        }
        state.pages = pages;
    }
    let found = check(&fake, work.path(), "pre-0.0.3", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "");
    let seen = hits(&fake);
    assert_eq!(count(&seen, "list"), 3, "{seen:?}");
    assert_eq!(count(&seen, "tags/preview"), 0, "{seen:?}");
}

#[tokio::test]
async fn a_rolling_preview_beyond_the_pages_is_read_directly_before_the_switch() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let preview = state.legacy_preview("0.1.0-preview.530", 769);
        state.preview = Some(preview);
        state.pages = vec![vec![]];
    }
    // 裝的是舊格式：清單裡沒有 preview，照以前直接讀 releases/tags/preview。
    let found = check(&fake, work.path(), "0.1.0-preview.529", "preview")
        .await
        .unwrap();
    assert_eq!(found["latest"], "0.1.0-preview.530");
    assert_eq!(found["newer"], "yes");
    let seen = hits(&fake);
    assert_eq!(count(&seen, "tags/preview"), 1, "{seen:?}");
}

#[tokio::test]
async fn a_used_up_quota_is_reported_and_stable_follows_the_web_redirect() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("0.1", &ALL);
        state.pages = vec![vec![core]];
        state.limited = Some(StatusCode::FORBIDDEN);
    }
    // 預覽頻道要經 API：配額用完就照說。
    let error = check(&fake, work.path(), "pre-0.0.9", "preview")
        .await
        .unwrap_err();
    assert!(
        error.contains("GitHub 的检查次数已用完，一小时后再试"),
        "{error}"
    );
    // 短時間內問得太多（429）也一樣。
    fake.lock().unwrap().limited = Some(StatusCode::TOO_MANY_REQUESTS);
    let error = check(&fake, work.path(), "pre-0.0.9", "preview")
        .await
        .unwrap_err();
    assert!(
        error.contains("GitHub 的检查次数已用完，一小时后再试"),
        "{error}"
    );
    let seen = hits(&fake);
    assert_eq!(count(&seen, "web latest"), 0, "{seen:?}");

    // 正式頻道：還沒有正式版時網頁轉到 /releases，照樣回配額用完。
    let error = check(&fake, work.path(), "pre-0.0.9", "stable")
        .await
        .unwrap_err();
    assert!(error.contains("GitHub 的检查次数已用完"), "{error}");
    // 有正式版：照網頁的轉址找到 core-0.1，從 releases/download 下載版本資訊與校驗碼，不經 API。
    fake.lock().unwrap().latest = Some(format!("/{REPO}/releases/tag/core-0.1"));
    let found = check(&fake, work.path(), "pre-0.0.9", "stable")
        .await
        .unwrap();
    assert_eq!(found["latest"], "0.1");
    assert_eq!(found["newer"], "yes");
    let seen = hits(&fake);
    let bundle = format!("tap-code-core-0.1-{}.{}", platform(), ext(platform()));
    assert_eq!(
        count(
            &seen,
            "web download core-0.1/tap-code-core-0.1-release.json"
        ),
        1,
        "{seen:?}"
    );
    assert_eq!(
        count(&seen, &format!("web download core-0.1/{bundle}.sha256")),
        1,
        "{seen:?}"
    );
    // 轉到的不是執行內核的正式版（例如用戶端的）：不算。
    fake.lock().unwrap().latest = Some(format!("/{REPO}/releases/tag/app-0.1"));
    assert!(check(&fake, work.path(), "pre-0.0.9", "stable")
        .await
        .is_err());
    // 配額沒用完時照清單找，不讀網頁的轉址。
    fake.lock().unwrap().limited = None;
    hits(&fake);
    let found = check(&fake, work.path(), "pre-0.0.9", "stable")
        .await
        .unwrap();
    assert_eq!(found["latest"], "0.1");
    assert_eq!(count(&hits(&fake), "web latest"), 0);
}

fn sha256(bytes: &[u8]) -> String {
    use sha2::Digest;
    format!("{:x}", sha2::Sha256::digest(bytes))
}

/// tar 的一項：名稱、種類（`b'0'` 檔、`b'5'` 資料夾、`b'2'` 符號連結）、連到哪裡與內容。
fn tar_entry(out: &mut Vec<u8>, name: &str, kind: u8, link: &str, data: &[u8]) {
    let mut block = [0u8; 512];
    block[..name.len()].copy_from_slice(name.as_bytes());
    block[100..108].copy_from_slice(b"0000644\0");
    block[108..116].copy_from_slice(b"0000000\0");
    block[116..124].copy_from_slice(b"0000000\0");
    block[124..136].copy_from_slice(format!("{:011o}\0", data.len()).as_bytes());
    block[136..148].copy_from_slice(b"00000000000\0");
    block[156] = kind;
    block[157..157 + link.len()].copy_from_slice(link.as_bytes());
    block[257..263].copy_from_slice(b"ustar\0");
    block[263..265].copy_from_slice(b"00");
    block[148..156].copy_from_slice(b"        ");
    let sum: u32 = block.iter().map(|byte| u32::from(*byte)).sum();
    block[148..156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
    out.extend_from_slice(&block);
    out.extend_from_slice(data);
    out.resize(out.len().div_ceil(512) * 512, 0);
}

/// 網頁版的包（tar.gz）：版本、建置號、minCore；`extra` 是再加的幾項（名稱、種類、連到哪裡）。
fn web_archive(version: &str, build: u64, min_core: &str, extra: &[(&str, u8, &str)]) -> Vec<u8> {
    use std::io::Write;
    let mut tar = Vec::new();
    tar_entry(&mut tar, "tap-code-web/", b'5', "", b"");
    tar_entry(&mut tar, "tap-code-web/app-web/", b'5', "", b"");
    tar_entry(
        &mut tar,
        "tap-code-web/app-web/index.html",
        b'0',
        "",
        format!("<html>{version}</html>").as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/app-web/version.json",
        b'0',
        "",
        format!(r#"{{"build_number":"{build}"}}"#).as_bytes(),
    );
    tar_entry(
        &mut tar,
        "tap-code-web/bridge/tap-bridge.js",
        b'0',
        "",
        b"/* bridge */",
    );
    tar_entry(
        &mut tar,
        "tap-code-web/plugins/default/lang/plugin.json",
        b'0',
        "",
        b"{}",
    );
    tar_entry(
        &mut tar,
        "tap-code-web/themes/default/ink/theme.json",
        b'0',
        "",
        b"{}",
    );
    for (name, kind, link) in extra {
        tar_entry(
            &mut tar,
            name,
            *kind,
            link,
            if *kind == b'0' { b"x" } else { b"" },
        );
    }
    tar_entry(
        &mut tar,
        "tap-code-web/web-release.json",
        b'0',
        "",
        json!({ "version": version, "build": build, "minCore": min_core, "webTree": "t1", "commit": "c1" })
            .to_string()
            .as_bytes(),
    );
    tar.extend_from_slice(&[0u8; 1024]);
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(&tar).unwrap();
    encoder.finish().unwrap()
}

/// 正在用的執行內核 pre-0.0.5，正在提供的網頁版 pre-0.1.3。
fn serving() -> Value {
    json!({ "version": "pre-0.0.5", "serverTree": "s1", "webVersion": "pre-0.1.3", "webMinCore": "pre-0.0.4" })
}

fn pending(work: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(work.join("app/pending"))
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[tokio::test]
async fn a_newer_web_client_is_found_and_fetched_on_its_own() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("pre-0.0.5", &ALL);
        let web = state.web(
            "pre-0.1.5",
            815,
            "pre-0.0.5",
            web_archive("pre-0.1.5", 815, "pre-0.0.5", &[]),
            None,
        );
        state.pages = vec![vec![web, core]];
    }
    let found = run(&fake, work.path(), &serving(), "preview", "check")
        .await
        .unwrap();
    assert_eq!(found["latest"], "pre-0.0.5");
    assert_eq!(found["newer"], "no");
    assert_eq!(found["web"], "pre-0.1.5");
    assert_eq!(found["web_newer"], "yes");
    assert!(!found.contains_key("web_blocked"), "{found:?}");
    // 版本資訊只讀一次；檢查時不下載網頁版的包。
    let seen = hits(&fake);
    assert_eq!(
        count(&seen, "file Tap-Code-pre-0.1.5-release.json"),
        1,
        "{seen:?}"
    );
    assert_eq!(
        count(&seen, "file Tap-Code-pre-0.1.5-web.tar.gz"),
        0,
        "{seen:?}"
    );

    // fetch：只下載網頁版（執行內核沒有新版），解開在 pending/web-pre-0.1.5/。
    let found = run(&fake, work.path(), &serving(), "preview", "fetch")
        .await
        .unwrap();
    assert!(!found.contains_key("ready"), "{found:?}");
    let dir = work.path().join("app/pending/web-pre-0.1.5");
    assert_eq!(found["ready_web"], dir.to_string_lossy());
    assert_eq!(
        std::fs::read_to_string(dir.join("app-web/index.html")).unwrap(),
        "<html>pre-0.1.5</html>"
    );
    for part in [
        "bridge/tap-bridge.js",
        "plugins/default/lang/plugin.json",
        "themes/default/ink/theme.json",
        "web-release.json",
    ] {
        assert!(dir.join(part).is_file(), "{part}");
    }
    // 沒留下暫存的檔案。
    assert_eq!(pending(work.path()), ["web-pre-0.1.5"]);
    // 已經下載好的直接用，不再下載包。
    hits(&fake);
    run(&fake, work.path(), &serving(), "preview", "fetch")
        .await
        .unwrap();
    assert_eq!(count(&hits(&fake), "file Tap-Code-pre-0.1.5-web.tar.gz"), 0);

    // 已經是這一版：不提示。
    let current = json!({ "version": "pre-0.0.5", "serverTree": "s1", "webVersion": "pre-0.1.5" });
    let found = run(&fake, work.path(), &current, "preview", "check")
        .await
        .unwrap();
    assert_eq!(found["web_newer"], "no");
}

/// 只發開發版的倉庫：最後的預覽版（執行內核 pre-0.0.18、網頁版 pre-0.0.20）之後接著發 dev-，號碼接續。裝著預覽版的
/// 照樣看得到並換過去；換過去之後不會回頭取留著的預覽版。
#[tokio::test]
async fn the_last_previews_move_on_to_dev_releases() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("dev-0.0.19", &ALL);
        let web = state.web(
            "dev-0.0.21",
            921,
            "dev-0.0.19",
            web_archive("dev-0.0.21", 921, "dev-0.0.19", &[]),
            None,
        );
        let last_core = state.core("pre-0.0.18", &ALL);
        let last_web = state.web(
            "pre-0.0.20",
            920,
            "pre-0.0.18",
            web_archive("pre-0.0.20", 920, "pre-0.0.18", &[]),
            None,
        );
        // 清單的順序不影響結果：留著的預覽版排在前面也一樣。
        state.pages = vec![vec![last_core, last_web, core, web]];
    }
    let last = json!({ "version": "pre-0.0.18", "serverTree": "s0", "webVersion": "pre-0.0.20" });
    for channel in ["dev", "preview"] {
        let found = run(&fake, work.path(), &last, channel, "check")
            .await
            .unwrap();
        assert_eq!(found["latest"], "dev-0.0.19", "{channel}");
        assert_eq!(found["newer"], "yes", "{channel}");
        assert_eq!(found["web"], "dev-0.0.21", "{channel}");
        assert_eq!(found["web_newer"], "yes", "{channel}");
    }
    // 執行內核已是 dev-0.0.19：網頁版單獨換上。
    let current =
        json!({ "version": "dev-0.0.19", "serverTree": "s1", "webVersion": "pre-0.0.20" });
    let found = run(&fake, work.path(), &current, "dev", "fetch")
        .await
        .unwrap();
    assert!(!found.contains_key("ready"), "{found:?}");
    let dir = work.path().join("app/pending/web-dev-0.0.21");
    assert_eq!(found["ready_web"], dir.to_string_lossy());
    // 兩個都是開發版：不再提示。
    let current =
        json!({ "version": "dev-0.0.19", "serverTree": "s1", "webVersion": "dev-0.0.21" });
    let found = run(&fake, work.path(), &current, "dev", "check")
        .await
        .unwrap();
    assert_eq!(found["latest"], "dev-0.0.19");
    assert_eq!(
        (found["newer"].as_str(), found["web_newer"].as_str()),
        ("no", "no")
    );
}

#[tokio::test]
async fn a_web_client_that_needs_a_newer_core_is_not_fetched() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("pre-0.0.5", &ALL);
        let web = state.web(
            "pre-0.1.6",
            816,
            "pre-0.0.9",
            web_archive("pre-0.1.6", 816, "pre-0.0.9", &[]),
            None,
        );
        state.pages = vec![vec![web, core]];
    }
    let found = run(&fake, work.path(), &serving(), "preview", "fetch")
        .await
        .unwrap();
    assert_eq!(found["web_newer"], "yes");
    assert_eq!(found["web_blocked"], "pre-0.0.9");
    assert!(!found.contains_key("ready_web"), "{found:?}");
    assert_eq!(count(&hits(&fake), "file Tap-Code-pre-0.1.6-web.tar.gz"), 0);
    assert!(pending(work.path()).is_empty());

    // 執行內核也有新版、而且夠新：不再被擋。
    {
        let mut state = fake.lock().unwrap();
        let core = state.core("pre-0.0.9", &ALL);
        let web = state.web(
            "pre-0.1.6",
            816,
            "pre-0.0.9",
            web_archive("pre-0.1.6", 816, "pre-0.0.9", &[]),
            None,
        );
        state.pages = vec![vec![web, core]];
    }
    let found = run(&fake, work.path(), &serving(), "preview", "check")
        .await
        .unwrap();
    assert_eq!(found["newer"], "yes");
    assert!(!found.contains_key("web_blocked"), "{found:?}");
}

/// Linux 上手動裝了純執行內核的包、還沒有網頁版：網頁打不開，沒辦法從設定頁安裝，`tap-code update` 要補裝。
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_missing_web_client_is_installed_by_the_command_line_update() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    let publish = |min_core: &str| {
        let mut state = fake.lock().unwrap();
        let core = state.core("pre-0.0.5", &ALL);
        let archive = web_archive("pre-0.1.5", 815, min_core, &[]);
        let web = state.web("pre-0.1.5", 815, min_core, archive, None);
        state.pages = vec![vec![web, core]];
    };
    let pure = json!({ "version": "pre-0.0.5", "serverTree": "s1", "coreFormat": "pure" });

    // 執行內核不夠新時不補裝，說明原因。
    publish("pre-0.0.9");
    let found = run(&fake, work.path(), &pure, "preview", "fetch")
        .await
        .unwrap();
    assert_eq!(found["web_blocked"], "pre-0.0.9");
    assert!(!found.contains_key("ready_web"), "{found:?}");

    // 執行內核已是最新：只下載網頁版。
    publish("pre-0.0.4");
    let found = run(&fake, work.path(), &pure, "preview", "fetch")
        .await
        .unwrap();
    assert_eq!(found["newer"], "no");
    assert!(!found.contains_key("ready"), "{found:?}");
    let dir = work.path().join("app/pending/web-pre-0.1.5");
    assert_eq!(found["ready_web"], dir.to_string_lossy());

    // 已有獨立的網頁版而且是最新的：不再下載。
    let current = work.path().join("app/web-client/current");
    std::fs::create_dir_all(&current).unwrap();
    std::fs::copy(
        dir.join("web-release.json"),
        current.join("web-release.json"),
    )
    .unwrap();
    let found = run(&fake, work.path(), &pure, "preview", "fetch")
        .await
        .unwrap();
    assert!(!found.contains_key("ready_web"), "{found:?}");
}

#[tokio::test]
async fn unsafe_or_corrupted_web_bundles_are_refused_whole() {
    let work = tempfile::tempdir().unwrap();
    let fake = fake_github().await;
    let escape = work.path().join("escape");
    let cases: Vec<(&str, Vec<u8>, Option<String>, &str)> = vec![
        (
            "symlink",
            web_archive(
                "pre-0.1.7",
                817,
                "pre-0.0.5",
                &[("tap-code-web/app-web/link", b'2', "/etc")],
            ),
            None,
            "不安全",
        ),
        (
            "dotdot",
            web_archive(
                "pre-0.1.7",
                817,
                "pre-0.0.5",
                &[("tap-code-web/../../../escape", b'0', "")],
            ),
            None,
            "不安全",
        ),
        (
            "absolute",
            web_archive(
                "pre-0.1.7",
                817,
                "pre-0.0.5",
                &[(escape.to_str().unwrap(), b'0', "")],
            ),
            None,
            "不安全",
        ),
        (
            "checksum",
            web_archive("pre-0.1.7", 817, "pre-0.0.5", &[]),
            Some("0".repeat(64)),
            "校验码不符",
        ),
        (
            "mismatch",
            web_archive("pre-0.1.7", 817, "pre-0.0.4", &[]),
            None,
            "对不上",
        ),
    ];
    for (case, archive, sum, reason) in cases {
        {
            let mut state = fake.lock().unwrap();
            let core = state.core("pre-0.0.5", &ALL);
            let web = state.web("pre-0.1.7", 817, "pre-0.0.5", archive, sum);
            state.pages = vec![vec![web, core]];
        }
        let error = run(&fake, work.path(), &serving(), "preview", "fetch")
            .await
            .unwrap_err();
        assert!(error.contains(reason), "{case}: {error}");
        assert!(
            pending(work.path()).is_empty(),
            "{case}: {:?}",
            pending(work.path())
        );
        assert!(!escape.exists(), "{case}");
    }
}
