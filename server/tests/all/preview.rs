use axum::{
    routing::{get, post},
    Router,
};
use serde_json::{json, Value};
use std::{
    fs,
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tap_code_server::{
    preview::{self, kind_of, web_mime, Host, Kind, Previews, CSP, MAX_SIZE},
    storage::{SessionInfo, Store},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

struct TestHost {
    store: Store,
    previews: Previews,
}

impl Host for TestHost {
    fn store(&self) -> &Store {
        &self.store
    }
    fn previews(&self) -> &Previews {
        &self.previews
    }
}

struct Fixture {
    _directory: tempfile::TempDir,
    /// 測試專案目錄（已 canonicalize）。
    project: PathBuf,
    /// 專案之外的目錄。
    outside: PathBuf,
    session: String,
    address: SocketAddr,
}

const PAGE: &str = "<!doctype html><link rel=stylesheet href=assets/style.css><script src=assets/app.js></script><img src=logo.svg>";

fn write(path: &Path, content: impl AsRef<[u8]>) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, content).unwrap();
}

/// 一個專案、一個會話，路由與 http.rs 的掛法相同：建立在 /api/v1 之下，讀取不經驗證。
async fn fixture(previews: Previews) -> Fixture {
    let directory = tempfile::tempdir().unwrap();
    let project = directory.path().join("project");
    let outside = directory.path().join("outside");
    write(&project.join("site/index.html"), PAGE);
    write(&project.join("site/assets/style.css"), "body{color:red}");
    write(&project.join("site/assets/app.js"), "console.log(1)");
    write(
        &project.join("site/logo.svg"),
        "<svg xmlns='http://www.w3.org/2000/svg'/>",
    );
    write(&project.join("site/logo.png"), b"\x89PNG\r\n\x1a\nfake");
    write(&project.join("site/.env"), "TOKEN=secret");
    write(&project.join("site/.git/config"), "[core]");
    // 點開頭的檔案或目錄即使是網頁常用類型也不提供。
    write(&project.join("site/.secret.json"), "{\"token\":\"secret\"}");
    write(&project.join("site/.private/theme.css"), "/* secret */");
    write(&project.join("site/notes"), "没有副档名");
    write(&project.join("site/main.rs"), "fn main() {}");
    write(&project.join("site/key.pem"), "-----BEGIN PRIVATE KEY-----");
    write(&project.join("secret.txt"), "project secret");
    write(&project.join("docs/readme.md"), "# 说明\n\n![](shot.png)\n");
    write(&project.join("docs/shot.png"), b"\x89PNG\r\n\x1a\nshot");
    write(&outside.join("report.pdf"), b"%PDF-1.4\n%%EOF\n");
    write(&outside.join("private/key.txt"), "outside secret");
    let store = Store::open(&directory.path().join("data")).unwrap();
    let added = store
        .add_project("预览", project.to_str().unwrap())
        .unwrap();
    let session = uuid::Uuid::new_v4().to_string();
    let info: SessionInfo = serde_json::from_value(json!({
        "id": session, "projectId": added.id, "title": "预览", "agent": "claude",
        "executable": "claude", "args": [], "createdAt": 1, "status": "running", "exitCode": null
    }))
    .unwrap();
    store.save_session(&info).unwrap();
    let host = Arc::new(TestHost { store, previews });
    let api = Router::new()
        .route("/sessions/{id}/preview", post(preview::create::<TestHost>))
        .merge(preview::router::<TestHost>())
        // 單獨掛上 handler（沒有 router() 的 route_layer），確認它自己也會加上沙盒標頭。
        .route("/direct/{nonce}/{*path}", get(preview::serve::<TestHost>));
    let app = Router::new().nest("/api/v1", api).with_state(host);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Fixture {
        project: PathBuf::from(added.path),
        outside: fs::canonicalize(outside).unwrap(),
        _directory: directory,
        session,
        address,
    }
}

struct Reply {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Reply {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
    fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
    /// 讀取路由的每個回應都要帶沙盒與 nosniff。
    fn assert_hardened(&self) {
        assert_eq!(
            self.header("content-security-policy"),
            Some(CSP),
            "{}",
            self.status
        );
        assert_eq!(self.header("x-content-type-options"), Some("nosniff"));
        assert_eq!(self.header("cache-control"), Some("private, no-store"));
        assert_eq!(self.header("referrer-policy"), Some("no-referrer"));
    }
}

/// 以原始 HTTP/1.1 送出請求：路徑原樣送出，不經過任何正規化（`..` 也照送）。
async fn send(address: SocketAddr, method: &str, path: &str, body: Option<&str>) -> Reply {
    send_from(address, method, path, body, None).await
}

/// 同上，帶著頁面的來源（Origin）。
async fn send_from(
    address: SocketAddr,
    method: &str,
    path: &str,
    body: Option<&str>,
    origin: Option<&str>,
) -> Reply {
    let mut stream = TcpStream::connect(address).await.unwrap();
    let body = body.unwrap_or_default();
    let origin = origin.map_or(String::new(), |origin| format!("Origin: {origin}\r\n"));
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: {address}\r\nConnection: close\r\n{origin}Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw
        .windows(4)
        .position(|window| window == b"\r\n\r\n")
        .unwrap();
    let head = String::from_utf8(raw[..split].to_vec()).unwrap();
    let mut lines = head.split("\r\n");
    let status = lines
        .next()
        .unwrap()
        .split(' ')
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let headers: Vec<(String, String)> = lines
        .map(|line| {
            let (key, value) = line.split_once(':').unwrap();
            (key.trim().to_ascii_lowercase(), value.trim().to_string())
        })
        .collect();
    let mut body = raw[split + 4..].to_vec();
    if headers
        .iter()
        .any(|(key, value)| key == "transfer-encoding" && value.contains("chunked"))
    {
        body = dechunk(&body);
    }
    Reply {
        status,
        headers,
        body,
    }
}

fn dechunk(mut data: &[u8]) -> Vec<u8> {
    let mut body = Vec::new();
    loop {
        let end = data
            .windows(2)
            .position(|window| window == b"\r\n")
            .unwrap();
        let size = std::str::from_utf8(&data[..end]).unwrap();
        let size = usize::from_str_radix(size.split(';').next().unwrap().trim(), 16).unwrap();
        data = &data[end + 2..];
        if size == 0 {
            return body;
        }
        body.extend_from_slice(&data[..size]);
        data = &data[size + 2..];
    }
}

impl Fixture {
    async fn create(&self, path: &str) -> Reply {
        let body = json!({ "path": path }).to_string();
        send(
            self.address,
            "POST",
            &format!("/api/v1/sessions/{}/preview", self.session),
            Some(&body),
        )
        .await
    }
    /// 建立預覽並傳回網址；失敗時直接讓測試失敗。
    async fn url(&self, path: &str) -> String {
        let reply = self.create(path).await;
        assert_eq!(reply.status, 200, "{}", reply.text());
        reply.json()["url"].as_str().unwrap().to_string()
    }
    async fn get(&self, path: &str) -> Reply {
        send(self.address, "GET", path, None).await
    }
    /// 建立下載用的網址（預覽的「下载」）。
    async fn download(&self, path: &str) -> Reply {
        let body = json!({ "path": path, "download": true }).to_string();
        send(
            self.address,
            "POST",
            &format!("/api/v1/sessions/{}/preview", self.session),
            Some(&body),
        )
        .await
    }
}

/// 預覽網址去掉檔名，留下 `/api/v1/preview/<nonce>`。
fn base(url: &str) -> &str {
    &url[..url.rfind('/').unwrap()]
}

#[tokio::test]
async fn previews_are_served_with_sandbox_headers() {
    let fixture = fixture(Previews::default()).await;
    let reply = fixture.create("site/index.html").await;
    assert_eq!(reply.status, 200, "{}", reply.text());
    assert_eq!(reply.header("cache-control"), Some("private, no-store"));
    let preview = reply.json();
    assert_eq!(preview["kind"], "html");
    assert_eq!(preview["name"], "index.html");
    assert_eq!(preview["size"], PAGE.len());
    assert_eq!(preview["mime"], "text/html; charset=utf-8");
    let now = tap_code_server::storage::now();
    let expires = preview["expiresAt"].as_u64().unwrap();
    assert!(expires > now + 29 * 60 * 1000 && expires <= now + 30 * 60 * 1000 + 1000);
    let url = preview["url"].as_str().unwrap();
    let nonce = url
        .strip_prefix("/api/v1/preview/")
        .and_then(|rest| rest.strip_suffix("/index.html"))
        .unwrap();
    assert!(nonce.len() == 32 && nonce.bytes().all(|byte| byte.is_ascii_hexdigit()));

    let page = fixture.get(url).await;
    assert_eq!(page.status, 200);
    page.assert_hardened();
    assert_eq!(page.text(), PAGE);
    assert_eq!(
        page.header("content-type"),
        Some("text/html; charset=utf-8")
    );
    assert_eq!(
        page.header("content-length"),
        Some(PAGE.len().to_string().as_str())
    );
    // 網頁的相對資源可以載入，Content-Type 依副檔名；SVG 同樣在沙盒裡。
    for (path, mime, content) in [
        (
            "assets/style.css",
            "text/css; charset=utf-8",
            "body{color:red}",
        ),
        (
            "assets/app.js",
            "text/javascript; charset=utf-8",
            "console.log(1)",
        ),
        (
            "logo.svg",
            "image/svg+xml",
            "<svg xmlns='http://www.w3.org/2000/svg'/>",
        ),
    ] {
        let reply = fixture.get(&format!("{}/{path}", base(url))).await;
        assert_eq!(reply.status, 200, "{path}");
        reply.assert_hardened();
        assert_eq!(reply.header("content-type"), Some(mime));
        assert_eq!(reply.text(), content);
    }
    // HEAD 也可以（瀏覽器偶爾先探測）。
    let head = send(fixture.address, "HEAD", url, None).await;
    assert_eq!(head.status, 200);
    head.assert_hardened();
    assert!(head.body.is_empty());
    // 讀取路由不接受其他方法，框架產生的 405 同樣帶沙盒標頭。
    let post = send(fixture.address, "POST", url, Some("{}")).await;
    assert_eq!(post.status, 405);
    post.assert_hardened();
}

#[tokio::test]
async fn the_handler_hardens_its_own_responses() {
    let fixture = fixture(Previews::default()).await;
    let url = fixture.url("site/index.html").await;
    let direct = url.replace("/api/v1/preview/", "/api/v1/direct/");
    for (path, status) in [
        (direct.clone(), 200),
        (format!("{}/../secret.txt", base(&direct)), 400),
        // 不是有效 UTF-8 的百分比編碼在擷取路徑參數時就被拒絕。
        (format!("{}/%FF.css", base(&direct)), 400),
        (
            "/api/v1/direct/0123456789abcdef0123456789abcdef/index.html".into(),
            404,
        ),
    ] {
        let reply = fixture.get(&path).await;
        assert_eq!(reply.status, status, "{path}");
        reply.assert_hardened();
    }
}

#[tokio::test]
async fn paths_cannot_escape_the_preview_directory() {
    let fixture = fixture(Previews::default()).await;
    let url = fixture.url("site/index.html").await;
    let base = base(&url);
    for path in [
        "../secret.txt",
        "%2e%2e/secret.txt",
        "%2E%2E%2Fsecret.txt",
        "assets/../../secret.txt",
        "assets/%2e%2e/%2e%2e/secret.txt",
        "./index.html",
        "/etc/passwd",
        "%2Fetc%2Fpasswd",
        "assets%5C..%5C..%5Csecret.txt",
        "assets/",
        "assets",
        ".env",
        "%2eenv",
        ".git/config",
        ".secret.json",
        "%2Esecret.json",
        ".private/theme.css",
        "assets/%00.css",
        // 不是網頁常用類型的檔案不提供：無副檔名、原始碼、私鑰。
        "notes",
        "main.rs",
        "key.pem",
        "missing.css",
    ] {
        let reply = fixture.get(&format!("{base}/{path}")).await;
        assert!(
            matches!(reply.status, 400 | 404),
            "{path} → {} {}",
            reply.status,
            reply.text()
        );
        reply.assert_hardened();
        assert!(!reply.text().contains("secret"), "{path}");
    }
    // nonce 之後完全沒有路徑也不會落到檔案上。
    for path in [base.to_string(), format!("{base}/")] {
        assert_eq!(fixture.get(&path).await.status, 404, "{path}");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn symlinks_cannot_leave_the_directory() {
    use std::os::unix::fs::symlink;
    let fixture = fixture(Previews::default()).await;
    let site = fixture.project.join("site");
    symlink(fixture.project.join("secret.txt"), site.join("escape.txt")).unwrap();
    symlink(fixture.outside.join("private"), site.join("linked")).unwrap();
    symlink(site.join("assets/style.css"), site.join("alias.css")).unwrap();
    symlink(site.join(".env"), site.join("sneaky.txt")).unwrap();
    symlink(site.join(".private/theme.css"), site.join("peek.css")).unwrap();
    symlink(site.join(".private"), site.join("shown")).unwrap();
    symlink(site.join("key.pem"), site.join("disguised.css")).unwrap();
    let url = fixture.url("site/index.html").await;
    for path in [
        "escape.txt",
        "linked/key.txt",
        "sneaky.txt",
        "peek.css",
        "shown/theme.css",
        "disguised.css",
    ] {
        let reply = fixture.get(&format!("{}/{path}", base(&url))).await;
        assert_eq!(reply.status, 404, "{path}");
        reply.assert_hardened();
    }
    // 指向目錄內一般檔案的符號連結照常提供。
    let alias = fixture.get(&format!("{}/alias.css", base(&url))).await;
    assert_eq!(
        (alias.status, alias.text().as_str()),
        (200, "body{color:red}")
    );

    // 建立預覽之後才被換成指向外面的符號連結：不再提供。
    write(&site.join("page.txt"), "原本的内容");
    let page = fixture.url("site/page.txt").await;
    assert_eq!(fixture.get(&page).await.status, 200);
    fs::remove_file(site.join("page.txt")).unwrap();
    symlink(fixture.project.join("secret.txt"), site.join("page.txt")).unwrap();
    let swapped = fixture.get(&page).await;
    assert_eq!(swapped.status, 404);
    assert!(!swapped.text().contains("secret"));

    // 預覽本身是符號連結時，以實際檔案為準（名稱與所在目錄）。
    symlink(
        fixture.outside.join("report.pdf"),
        site.join("report-link.pdf"),
    )
    .unwrap();
    let reply = fixture.create("site/report-link.pdf").await;
    assert_eq!(reply.status, 200);
    assert_eq!(reply.json()["name"], "report.pdf");
}

#[tokio::test]
async fn oversized_files_are_refused() {
    let fixture = fixture(Previews::default()).await;
    let big = fs::File::create(fixture.project.join("site/big.png")).unwrap();
    big.set_len(MAX_SIZE + 1).unwrap();
    let reply = fixture.create("site/big.png").await;
    assert_eq!(reply.status, 413);
    assert_eq!(reply.json()["error"], "文件超过 20 MB，无法预览");
    // 網頁引用的相對資源也有同樣的上限。
    let url = fixture.url("site/index.html").await;
    let reply = fixture.get(&format!("{}/big.png", base(&url))).await;
    assert_eq!(reply.status, 413);
    reply.assert_hardened();
    // 剛好在上限內的檔案可以建立。
    let edge = fs::File::create(fixture.project.join("site/edge.bin")).unwrap();
    edge.set_len(MAX_SIZE).unwrap();
    let reply = fixture.create("site/edge.bin").await;
    assert_eq!(reply.status, 200);
    assert_eq!(reply.json()["size"], MAX_SIZE);
}

#[tokio::test]
async fn unknown_and_expired_links_are_gone() {
    let fixture = fixture(Previews::new(Duration::from_millis(300), 8)).await;
    for path in [
        "/api/v1/preview/0123456789abcdef0123456789abcdef/index.html",
        "/api/v1/preview/not-a-nonce/index.html",
        "/api/v1/preview/0123456789ABCDEF0123456789ABCDEF/index.html",
    ] {
        let reply = fixture.get(path).await;
        assert_eq!(reply.status, 404, "{path}");
        reply.assert_hardened();
        assert_eq!(
            reply.header("content-type"),
            Some("text/plain; charset=utf-8")
        );
    }
    let url = fixture.url("site/index.html").await;
    assert_eq!(fixture.get(&url).await.status, 200);
    tokio::time::sleep(Duration::from_millis(450)).await;
    let reply = fixture.get(&url).await;
    assert_eq!(reply.status, 404);
    assert!(reply.text().contains("过期"));
    reply.assert_hardened();
}

#[tokio::test]
async fn only_pages_and_markdown_open_their_directory() {
    let fixture = fixture(Previews::default()).await;
    let image = fixture.url("site/logo.png").await;
    let reply = fixture.get(&image).await;
    assert_eq!(reply.status, 200);
    assert_eq!(reply.header("content-type"), Some("image/png"));
    // 圖片的網址只開放它自己。
    for path in ["index.html", "logo.svg", "assets/style.css"] {
        assert_eq!(
            fixture
                .get(&format!("{}/{path}", base(&image)))
                .await
                .status,
            404
        );
    }
    // Markdown 可以載入同目錄的圖片（前端改寫相對路徑）。
    let readme = fixture.create("docs/readme.md").await;
    assert_eq!(readme.status, 200);
    let readme = readme.json();
    assert_eq!(readme["kind"], "text");
    assert_eq!(readme["mime"], "text/plain; charset=utf-8");
    let url = readme["url"].as_str().unwrap();
    let shot = fixture.get(&format!("{}/shot.png", base(url))).await;
    assert_eq!(
        (shot.status, shot.header("content-type")),
        (200, Some("image/png"))
    );
}

#[tokio::test]
async fn create_resolves_paths_and_reports_problems() {
    let fixture = fixture(Previews::default()).await;
    // 相對路徑從專案目錄起算；絕對路徑可以在專案之外。
    let absolute = fixture.outside.join("report.pdf");
    let reply = fixture.create(absolute.to_str().unwrap()).await;
    assert_eq!(reply.status, 200);
    assert_eq!(reply.json()["kind"], "pdf");
    assert_eq!(reply.json()["mime"], "application/pdf");
    let reply = fixture
        .create(fixture.project.join("site/../secret.txt").to_str().unwrap())
        .await;
    assert_eq!(reply.status, 200);
    assert_eq!(reply.json()["name"], "secret.txt");

    let error = |reply: &Reply| reply.json()["error"].as_str().unwrap().to_string();
    for (path, status, message) in [
        ("site/missing.png", 404, "文件不存在"),
        ("site", 400, "只能预览文件，不能预览文件夹或设备"),
        ("   ", 400, "文件路径无效"),
    ] {
        let reply = fixture.create(path).await;
        assert_eq!(
            (reply.status, error(&reply).as_str()),
            (status, message),
            "{path}"
        );
    }
    let path = format!("/api/v1/sessions/{}/preview", uuid::Uuid::new_v4());
    let body = json!({"path": "site/index.html"}).to_string();
    let reply = send(fixture.address, "POST", &path, Some(&body)).await;
    assert_eq!((reply.status, error(&reply).as_str()), (404, "会话不存在"));
    let reply = send(
        fixture.address,
        "POST",
        "/api/v1/sessions/../preview",
        Some(&body),
    )
    .await;
    assert_eq!(reply.status, 404);
    let path = format!("/api/v1/sessions/{}/preview", fixture.session);
    let reply = send(fixture.address, "POST", &path, Some("{\"file\":1}")).await;
    assert_eq!(
        (reply.status, error(&reply).as_str()),
        (400, "请求格式无效")
    );
}

#[tokio::test]
async fn names_are_percent_encoded_in_the_url() {
    let fixture = fixture(Previews::default()).await;
    write(&fixture.project.join("site/报告 #1.html"), "<p>报告</p>");
    let reply = fixture.create("site/报告 #1.html").await;
    assert_eq!(reply.status, 200);
    let url = reply.json()["url"].as_str().unwrap().to_string();
    assert!(url.ends_with("/%E6%8A%A5%E5%91%8A%20%231.html"), "{url}");
    let page = fixture.get(&url).await;
    assert_eq!((page.status, page.text().as_str()), (200, "<p>报告</p>"));
}

#[tokio::test]
async fn kinds_follow_the_extension_then_the_content() {
    for (name, kind) in [
        ("photo.JPG", Kind::Image),
        ("icon.svg", Kind::Image),
        ("favicon.ico", Kind::Image),
        ("index.htm", Kind::Html),
        ("index.html", Kind::Html),
        ("paper.pdf", Kind::Pdf),
        ("README.md", Kind::Text),
        ("data.json", Kind::Text),
        ("table.csv", Kind::Text),
        ("server.log", Kind::Text),
        ("main.rs", Kind::Text),
        ("Makefile", Kind::Text),
        (".gitignore", Kind::Text),
        ("archive.zip", Kind::Other),
        ("movie.mp4", Kind::Other),
        ("blob", Kind::Other),
    ] {
        assert_eq!(kind_of(name), kind, "{name}");
    }
    assert_eq!(web_mime("app.mjs"), Some("text/javascript; charset=utf-8"));
    assert_eq!(web_mime("notes.md"), Some("text/plain; charset=utf-8"));
    assert_eq!(web_mime("photo.webp"), Some("image/webp"));
    assert_eq!(web_mime("main.ts"), None);
    assert_eq!(web_mime(".env"), None);
    assert_eq!(web_mime("key.pem"), None);

    // 認不得的檔案看內容：文字以純文字送出，二進位檔交給瀏覽器下載。
    let fixture = fixture(Previews::default()).await;
    write(
        &fixture.project.join("LICENSE-MIT"),
        "Permission is hereby granted…",
    );
    write(&fixture.project.join("data.bin"), b"\x00\x01\x02binary");
    write(&fixture.project.join("lib.rs"), "pub fn f() {}");
    for (path, kind, mime) in [
        ("LICENSE-MIT", "text", "text/plain; charset=utf-8"),
        ("data.bin", "other", "application/octet-stream"),
        ("lib.rs", "text", "text/plain; charset=utf-8"),
    ] {
        let reply = fixture.create(path).await;
        assert_eq!(reply.status, 200, "{path}");
        let preview = reply.json();
        assert_eq!(
            (preview["kind"].as_str(), preview["mime"].as_str()),
            (Some(kind), Some(mime))
        );
        let served = fixture.get(preview["url"].as_str().unwrap()).await;
        assert_eq!(served.header("content-type"), Some(mime), "{path}");
        served.assert_hardened();
    }
}

#[test]
fn capacity_drops_the_oldest_links() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join("a.txt");
    fs::write(&file, "a").unwrap();
    let previews = Previews::new(Duration::from_secs(60), 2);
    let nonce = |url: &str| url.split('/').nth(4).unwrap().to_string();
    let first = nonce(&previews.create(&file).unwrap().url);
    let second = nonce(&previews.create(&file).unwrap().url);
    let third = nonce(&previews.create(&file).unwrap().url);
    assert_eq!(
        previews.open(&first, "a.txt").err(),
        Some(preview::Error::Expired)
    );
    assert!(previews.open(&second, "a.txt").is_ok());
    assert!(previews.open(&third, "a.txt").is_ok());
}

#[tokio::test]
async fn annotated_pages_load_the_bridge_and_talk_only_to_the_opening_page() {
    // 標注 HTML 產出檔：網頁本身在最前面多一支不 defer 的記錄腳本與 defer 的標注腳本（相對於網頁自己的
    // __tap/early.js、__tap/bridge.js，只跟請求的 Origin 說話）；它的相對資源照原樣。沒帶 Origin、來源不乾淨、
    // 不是網頁、沒開標注的都不加。
    let fixture = fixture(Previews::default()).await;
    // 標注腳本：發佈版本的 bridge/ 優先，沒有的照頁面的資料夾找（更早的發佈包只放在 web/）。這裡標注腳本放在
    // bridge/、記錄腳本只放在 web/，兩處都要找得到。整個測試程序只設這一次，別的測試不讀它。
    let release = fixture.project.parent().unwrap().join("release");
    write(&release.join("bridge/tap-bridge.js"), "/* bridge */");
    let web = release.join("web");
    write(&web.join("tap-bridge-early.js"), "/* early */");
    tap_code_server::update::set_release_dir(release);
    tap_code_server::update::set_web_dir(web);
    let create = |path: &str, bridge: bool| json!({ "path": path, "bridge": bridge }).to_string();
    let route = format!("/api/v1/sessions/{}/preview", fixture.session);
    let opened = send_from(
        fixture.address,
        "POST",
        &route,
        Some(&create("site/index.html", true)),
        Some("https://tap.example.com"),
    )
    .await;
    assert_eq!(opened.status, 200, "{}", opened.text());
    let url = opened.json()["url"].as_str().unwrap().to_string();
    let page = send(fixture.address, "GET", &url, None).await;
    page.assert_hardened();
    assert_eq!(
        page.header("content-type"),
        Some("text/html; charset=utf-8")
    );
    assert_eq!(
        page.text(),
        format!(
            "<!doctype html><script src=\"{}\"></script><script src=\"{}\" data-tap-parent=\"https://tap.example.com\" defer></script>{}",
            preview::EARLY_PATH,
            preview::BRIDGE_PATH,
            &PAGE["<!doctype html>".len()..]
        )
    );
    let base = url.rsplit_once('/').unwrap().0;
    let asset = send(
        fixture.address,
        "GET",
        &format!("{base}/assets/app.js"),
        None,
    )
    .await;
    assert_eq!(asset.text(), "console.log(1)");
    // 開了標注的預覽：兩支腳本照前端建置的檔送。
    for (path, body) in [
        (preview::EARLY_PATH, "/* early */"),
        (preview::BRIDGE_PATH, "/* bridge */"),
    ] {
        let script = send(fixture.address, "GET", &format!("{base}/{path}"), None).await;
        script.assert_hardened();
        assert_eq!(script.status, 200, "{path}");
        assert_eq!(
            script.header("content-type"),
            Some("text/javascript; charset=utf-8")
        );
        assert_eq!(script.text(), body);
    }
    // 兩支腳本只給開了標注的預覽。
    let plain = send_from(
        fixture.address,
        "POST",
        &route,
        Some(&create("site/index.html", false)),
        Some("https://tap.example.com"),
    )
    .await;
    let plain_url = plain.json()["url"].as_str().unwrap().to_string();
    let plain_base = plain_url.rsplit_once('/').unwrap().0;
    for path in [preview::EARLY_PATH, preview::BRIDGE_PATH] {
        let script = send(
            fixture.address,
            "GET",
            &format!("{plain_base}/{path}"),
            None,
        )
        .await;
        script.assert_hardened();
        assert_eq!(script.status, 404, "{path}");
    }
    assert_eq!(
        send(fixture.address, "GET", &plain_url, None).await.text(),
        PAGE
    );
    for (path, origin) in [
        ("site/index.html", None),
        ("site/index.html", Some("javascript:alert(1)")),
        ("docs/readme.md", Some("https://tap.example.com")),
    ] {
        let created = send_from(
            fixture.address,
            "POST",
            &route,
            Some(&create(path, true)),
            origin,
        )
        .await;
        let url = created.json()["url"].as_str().unwrap().to_string();
        let body = send(fixture.address, "GET", &url, None).await.text();
        assert!(!body.contains("data-tap-parent"), "{path} {origin:?}");
    }
}

#[tokio::test]
async fn downloads_send_the_original_file_as_an_attachment() {
    let fixture = fixture(Previews::default()).await;
    // 網頁：送原始的位元組（不加標注腳本），當成附件；同一個網址底下的相對資源不開放。
    let reply = fixture.download("site/index.html").await;
    assert_eq!(reply.status, 200, "{}", reply.text());
    let link = reply.json();
    assert_eq!(link["kind"], "html");
    assert_eq!(link["name"], "index.html");
    assert_eq!(link["size"], PAGE.len());
    let url = link["url"].as_str().unwrap().to_string();
    let page = fixture.get(&url).await;
    assert_eq!(page.status, 200);
    page.assert_hardened();
    assert_eq!(page.text(), PAGE);
    assert_eq!(
        page.header("content-disposition"),
        Some("attachment; filename=\"index.html\"; filename*=UTF-8''index.html")
    );
    assert_eq!(
        page.header("content-type"),
        Some("text/html; charset=utf-8")
    );
    for path in ["assets/style.css", "logo.svg", "__tap/bridge.js"] {
        let reply = fixture.get(&format!("{}/{path}", base(&url))).await;
        assert_eq!(reply.status, 404, "{path}");
        reply.assert_hardened();
    }
    // 一般的預覽照舊不帶 Content-Disposition。
    let preview = fixture.get(&fixture.url("site/index.html").await).await;
    assert_eq!(preview.header("content-disposition"), None);

    // 中文檔名：filename* 是 UTF-8 的原名。
    write(&fixture.project.join("docs/报告 v2.md"), "# 报告\n");
    let reply = fixture.download("docs/报告 v2.md").await;
    assert_eq!(reply.status, 200, "{}", reply.text());
    let file = fixture.get(reply.json()["url"].as_str().unwrap()).await;
    assert_eq!(file.text(), "# 报告\n");
    assert_eq!(
        file.header("content-disposition"),
        Some("attachment; filename=\"__ v2.md\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20v2.md")
    );

    // 超過預覽上限的檔案也能下載，整份串流送出。
    let big = fixture.project.join("site/big.bin");
    let handle = fs::File::create(&big).unwrap();
    handle.set_len(MAX_SIZE + 1).unwrap();
    assert_eq!(fixture.create("site/big.bin").await.status, 413);
    let reply = fixture.download("site/big.bin").await;
    assert_eq!(reply.status, 200, "{}", reply.text());
    assert_eq!(reply.json()["size"], MAX_SIZE + 1);
    let file = fixture.get(reply.json()["url"].as_str().unwrap()).await;
    assert_eq!(file.status, 200);
    assert_eq!(
        file.header("content-length"),
        Some((MAX_SIZE + 1).to_string().as_str())
    );
    assert_eq!(file.body.len() as u64, MAX_SIZE + 1);
    assert_eq!(
        file.header("content-type"),
        Some("application/octet-stream")
    );

    // 範圍與預覽相同：找不到的檔案、資料夾照預覽的錯誤。
    let reply = fixture.download("site/nope.html").await;
    assert_eq!(reply.status, 404);
    assert_eq!(reply.json()["error"], "文件不存在");
    let reply = fixture.download("site").await;
    assert_eq!(reply.status, 400);
}
