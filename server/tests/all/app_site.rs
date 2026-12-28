//! 主要網址與保留的第二個網址都提供 Flutter，接口、快取、後備字型與通知維持一致。

use serde_json::Value;
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};

const SERVER: &str = env!("CARGO_BIN_EXE_tap-code-server");

struct Backend {
    child: Child,
    /// 主要的連接埠（`--listen`）。
    main: String,
    /// 另一個連接埠（`--app-listen`）。
    second: String,
    token: String,
    _data: tempfile::TempDir,
    _pages: tempfile::TempDir,
}

impl Backend {
    fn start() -> Self {
        Self::launch(None, true)
    }

    /// [main_site] 是 `TAP_CODE_MAIN_SITE` 的值（沒有時不設）；[flutter_pages] 是 Flutter 網頁版的資料夾裡有沒有 index.html。
    fn launch(main_site: Option<&str>, flutter_pages: bool) -> Self {
        Self::with_legacy_paths(main_site, flutter_pages, false)
    }

    fn with_legacy_paths(main_site: Option<&str>, flutter_pages: bool, legacy_only: bool) -> Self {
        let data = tempfile::tempdir().unwrap();
        let dir = data.path().to_str().unwrap().to_string();
        let pages = tempfile::tempdir().unwrap();
        let web = pages.path().join("web");
        let app = pages.path().join("app-web");
        std::fs::create_dir_all(web.join("assets")).unwrap();
        std::fs::create_dir_all(app.join("assets")).unwrap();
        std::fs::write(web.join("index.html"), "react").unwrap();
        std::fs::write(web.join("sw.js"), "react-sw").unwrap();
        std::fs::write(web.join("version.json"), r#"{"web":1}"#).unwrap();
        std::fs::write(web.join("assets/index-abc123.js"), "react-chunk").unwrap();
        if flutter_pages {
            std::fs::write(app.join("index.html"), "flutter").unwrap();
        }
        std::fs::write(app.join("sw.js"), "flutter-sw").unwrap();
        std::fs::write(app.join("version.json"), r#"{"build_number":"2"}"#).unwrap();
        std::fs::write(app.join("assets/AssetManifest.bin"), "manifest").unwrap();
        std::fs::create_dir_all(app.join("assets/assets/fonts/web")).unwrap();
        std::fs::write(
            app.join("assets/assets/fonts/web/NotoSansSC-400.a1b2c3d4.woff2"),
            "font-bytes",
        )
        .unwrap();
        std::fs::create_dir_all(app.join("canvaskit/a1b2c3d4")).unwrap();
        std::fs::write(app.join("canvaskit/a1b2c3d4/skwasm.wasm"), "wasm-plain").unwrap();
        std::fs::write(app.join("main.dart_module1.a1b2c3d4.wasm"), "mod-plain").unwrap();
        std::fs::write(app.join("main.dart_module1.a1b2c3d4.wasm.br"), "mod-br").unwrap();
        std::fs::write(app.join("fonts.txt"), "notosanssc/v37/a.0.woff2\n").unwrap();
        // 建置時先壓好的檔（app/build-web.sh）：內容隨便放，只看後端有沒有照 Accept-Encoding 給它。
        std::fs::write(app.join("main.dart.js"), "plain").unwrap();
        std::fs::write(app.join("main.dart.js.gz"), "gzipped").unwrap();
        std::fs::write(app.join("main.dart.js.br"), "brotlied").unwrap();
        let created = Command::new(SERVER)
            .args(["--data-dir", &dir, "token", "create"])
            .output()
            .unwrap();
        let token: Value = serde_json::from_slice(&created.stdout).unwrap();
        let token = token["token"].as_str().unwrap().to_string();
        let mut command = Command::new(SERVER);
        command
            .args([
                "--data-dir",
                &dir,
                "serve",
                "--listen",
                "127.0.0.1:0",
                "--app-listen",
                "127.0.0.1:0",
            ])
            .arg("--static-dir")
            .arg(&web)
            .env_remove("TAP_CODE_SESSION")
            .env_remove("TAP_CODE_MAIN_SITE");
        if !legacy_only {
            command.arg("--app-dir").arg(&app);
        }
        // 舊部署只給 current/web；新版本即使沒有該資料夾，仍須從同層找到 app-web。
        if legacy_only {
            std::fs::remove_dir_all(&web).unwrap();
        }
        // 照正式環境的寫法：設定檔 server.env 的一行，經環境變數給。
        if let Some(site) = main_site {
            command.env("TAP_CODE_MAIN_SITE", site);
        }
        let mut child = command
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let (mut main_address, mut second_address) = (None, None);
        while main_address.is_none() || (flutter_pages && second_address.is_none()) {
            let line = lines.next().expect("server exited").unwrap();
            let Some(at) = line.find("http://") else {
                continue;
            };
            let address = line[at + "http://".len()..]
                .split_whitespace()
                .next()
                .unwrap()
                .to_string();
            if line.starts_with("Tap-Code app listening")
                || line.starts_with("Tap-Code web listening")
            {
                second_address = Some(address);
            } else if line.starts_with("Tap-Code listening") {
                main_address = Some(address);
            }
        }
        std::thread::spawn(move || lines.for_each(drop));
        Self {
            child,
            main: main_address.unwrap(),
            second: second_address.unwrap_or_default(),
            token,
            _data: data,
            _pages: pages,
        }
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

async fn brotli(plain: &[u8]) -> Vec<u8> {
    use tokio::io::AsyncWriteExt;
    let mut encoder = async_compression::tokio::write::BrotliEncoder::new(Vec::new());
    encoder.write_all(plain).await.unwrap();
    encoder.shutdown().await.unwrap();
    encoder.into_inner()
}

async fn gunzip(packed: &[u8]) -> Vec<u8> {
    use tokio::io::AsyncReadExt;
    let mut plain = Vec::new();
    async_compression::tokio::bufread::GzipDecoder::new(packed)
        .read_to_end(&mut plain)
        .await
        .unwrap();
    plain
}

/// 網頁版包裡的大檔只存 `.br`：不接受 br 的瀏覽器一樣拿得到，快取規則不變；只有原檔的 Wasm（桌面用戶端附帶的網頁版）
/// 送出前壓縮。
#[tokio::test]
async fn files_kept_only_as_brotli_or_only_as_originals_reach_every_browser() {
    let backend = Backend::start();
    let app = backend._pages.path().join("app-web");
    let plain: Vec<u8> = (0..30_000u32)
        .flat_map(|n| format!("{n:08};").into_bytes())
        .collect();
    let packed = brotli(&plain).await;
    std::fs::write(app.join("main.dart.a1b2c3d4.wasm.br"), &packed).unwrap();
    std::fs::write(app.join("part.js.br"), &packed).unwrap();
    std::fs::write(app.join("canvaskit/a1b2c3d4/canvaskit.wasm"), &plain).unwrap();
    let client = reqwest::Client::new();
    let get = |path: &str, headers: &[(&str, &str)]| {
        let mut request = client.get(format!("http://{}{path}", backend.main));
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        request.send()
    };
    let br = [("accept-encoding", "gzip, deflate, br, zstd")];
    let gzip = [("accept-encoding", "gzip, deflate")];

    let response = get("/main.dart.a1b2c3d4.wasm", &br).await.unwrap();
    assert_eq!(response.headers()["content-encoding"], "br");
    assert_eq!(response.headers()["content-type"], "application/wasm");
    assert_eq!(response.bytes().await.unwrap(), packed);
    for path in [
        "/main.dart.a1b2c3d4.wasm",
        "/canvaskit/a1b2c3d4/canvaskit.wasm",
    ] {
        let response = get(path, &gzip).await.unwrap();
        assert_eq!(response.status(), 200, "{path}");
        assert_eq!(response.headers()["content-encoding"], "gzip", "{path}");
        assert_eq!(response.headers()["content-type"], "application/wasm");
        // 跨來源的設定另有自己的一個 Vary。
        let vary = response.headers().get_all("vary");
        assert!(vary.iter().any(|v| v == "accept-encoding"), "{path}");
        assert_eq!(
            response.headers()["cache-control"],
            "public, max-age=31536000, immutable"
        );
        let body = response.bytes().await.unwrap();
        assert!(body.len() < plain.len() / 2, "{path}");
        assert_eq!(gunzip(&body).await, plain, "{path}");
    }
    // 檔名沒有雜湊的每次都問：ETag 照 `.br`，沒變就回 304；不照修改時間比。
    let response = get("/part.js", &gzip).await.unwrap();
    assert_eq!(response.headers()["cache-control"], "no-cache");
    let etag = response.headers()["etag"].to_str().unwrap().to_string();
    assert_eq!(get("/part.js", &br).await.unwrap().headers()["etag"], etag);
    let again = get("/part.js", &[("if-none-match", &etag)]).await.unwrap();
    assert_eq!(again.status(), 304);
    let later = [("if-modified-since", "Fri, 01 Jan 2100 00:00:00 GMT")];
    let again = get("/part.js", &later).await.unwrap();
    assert_eq!(again.status(), 200);
    assert_eq!(again.headers()["content-length"], plain.len().to_string());
    assert_eq!(again.bytes().await.unwrap(), plain);
    let part = get("/part.js", &[("range", "bytes=9-17"), gzip[0]])
        .await
        .unwrap();
    assert_eq!(part.status(), 206);
    assert_eq!(part.text().await.unwrap(), "00000001;");
    for (headers, length) in [(&gzip[..], None), (&[][..], Some(plain.len()))] {
        let mut request = client.head(format!("http://{}/part.js", backend.main));
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let head = request.send().await.unwrap();
        assert_eq!(head.status(), 200);
        assert_eq!(
            head.headers()
                .get("content-length")
                .map(|value| value.to_str().unwrap().to_string()),
            length.map(|length| length.to_string()),
        );
    }
    assert_eq!(get("/none.js", &gzip).await.unwrap().status(), 404);
}

#[tokio::test]
async fn both_ports_serve_flutter_with_shared_api_and_cache_rules() {
    let backend = Backend::start();
    assert_ne!(backend.main, backend.second);
    let client = reqwest::Client::new();
    // 主要與既有 Flutter 網址都給同一份頁面。
    let web = client
        .get(format!("http://{}/", backend.main))
        .send()
        .await
        .unwrap();
    assert_eq!(web.text().await.unwrap(), "flutter");
    let app = client
        .get(format!("http://{}/", backend.second))
        .send()
        .await
        .unwrap();
    assert_eq!(app.headers()["cache-control"], "no-cache");
    assert_eq!(app.text().await.unwrap(), "flutter");
    // Flutter 的 assets 不帶雜湊：每次問，不快取一年。
    let asset = client
        .get(format!(
            "http://{}/assets/AssetManifest.bin",
            backend.second
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(asset.status(), 200);
    assert_eq!(asset.headers()["cache-control"], "no-cache");
    // 沒變就回 304（照 ETag，不照修改時間）。
    let etag = asset.headers()["etag"].to_str().unwrap().to_string();
    let again = client
        .get(format!(
            "http://{}/assets/AssetManifest.bin",
            backend.second
        ))
        .header("if-none-match", &etag)
        .header("if-modified-since", "Wed, 01 Jan 2100 00:00:00 GMT")
        .send()
        .await
        .unwrap();
    assert_eq!(again.status(), 304);
    let stale = client
        .get(format!(
            "http://{}/assets/AssetManifest.bin",
            backend.second
        ))
        .header("if-none-match", "W/\"0-0\"")
        .send()
        .await
        .unwrap();
    assert_eq!(stale.status(), 200);
    // 先壓好的檔：瀏覽器收 br 就優先給 .br，只收 gzip 時給 .gz。
    let script_br = client
        .get(format!("http://{}/main.dart.js", backend.second))
        .header("accept-encoding", "br, gzip")
        .send()
        .await
        .unwrap();
    assert_eq!(script_br.headers()["content-encoding"], "br");
    assert_eq!(script_br.text().await.unwrap(), "brotlied");
    let script = client
        .get(format!("http://{}/main.dart.js", backend.second))
        .header("accept-encoding", "gzip")
        .send()
        .await
        .unwrap();
    assert_eq!(script.headers()["content-encoding"], "gzip");
    assert_eq!(script.text().await.unwrap(), "gzipped");
    // 帶內容雜湊的網頁字型與 canvaskit/ 直接快取一年（immutable）。
    let hashed_font = client
        .get(format!(
            "http://{}/assets/assets/fonts/web/NotoSansSC-400.a1b2c3d4.woff2",
            backend.second
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(hashed_font.status(), 200);
    assert_eq!(
        hashed_font.headers()["cache-control"],
        "public, max-age=31536000, immutable"
    );
    let hashed_ck = client
        .get(format!(
            "http://{}/canvaskit/a1b2c3d4/skwasm.wasm",
            backend.second
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(hashed_ck.status(), 200);
    assert_eq!(
        hashed_ck.headers()["cache-control"],
        "public, max-age=31536000, immutable"
    );
    let hashed_wasm_mod = client
        .get(format!(
            "http://{}/main.dart_module1.a1b2c3d4.wasm",
            backend.second
        ))
        .header("accept-encoding", "br, gzip")
        .send()
        .await
        .unwrap();
    assert_eq!(hashed_wasm_mod.status(), 200);
    assert_eq!(hashed_wasm_mod.headers()["content-encoding"], "br");
    assert_eq!(
        hashed_wasm_mod.headers()["cache-control"],
        "public, max-age=31536000, immutable"
    );
    assert_eq!(hashed_wasm_mod.text().await.unwrap(), "mod-br");
    // 同一組接口，同一把憑據；沒帶憑據照樣擋。
    let info = client
        .get(format!("http://{}/api/v1/info", backend.second))
        .bearer_auth(&backend.token)
        .send()
        .await
        .unwrap();
    assert_eq!(info.status(), 200);
    let info: Value = serde_json::from_slice(&info.bytes().await.unwrap()).unwrap();
    assert!(info["backendId"].is_string());
    let denied = client
        .get(format!("http://{}/api/v1/sessions", backend.second))
        .send()
        .await
        .unwrap();
    assert_eq!(denied.status(), 401);
    // 同源的頁面可以用接口（Origin 跟 Host 一樣）。
    let same_origin = client
        .get(format!("http://{}/api/v1/info", backend.second))
        .header("origin", format!("http://{}", backend.second))
        .bearer_auth(&backend.token)
        .send()
        .await
        .unwrap();
    assert_eq!(same_origin.status(), 200);
    // 兩個連接埠都套用字型清單，不因舊的靜態入口放寬代理範圍。
    let unknown = client
        .get(format!(
            "http://{}/fonts/notosanssc/v37/other.woff2",
            backend.second
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(unknown.status(), 404);
    let on_web = client
        .get(format!(
            "http://{}/fonts/notosanssc/v37/other.woff2",
            backend.main
        ))
        .send()
        .await
        .unwrap();
    assert_ne!(
        on_web
            .headers()
            .get("content-type")
            .map(|v| v.to_str().unwrap()),
        Some("font/woff2")
    );
}

/// 舊的 react 選項不再提供舊用戶端；兩個原有網址維持可用。
#[tokio::test]
async fn the_legacy_setting_uses_flutter_on_both_ports() {
    let backend = Backend::launch(Some("react"), true);
    let client = reqwest::Client::new();
    for address in [&backend.main, &backend.second] {
        let root = client
            .get(format!("http://{address}/"))
            .send()
            .await
            .unwrap();
        assert_eq!(root.headers()["cache-control"], "no-cache");
        assert_eq!(root.text().await.unwrap(), "flutter");
        let worker = client
            .get(format!("http://{address}/sw.js"))
            .send()
            .await
            .unwrap();
        assert_eq!(worker.headers()["cache-control"], "no-cache");
        assert_eq!(worker.text().await.unwrap(), "flutter-sw");
        let version = client
            .get(format!("http://{address}/version.json"))
            .send()
            .await
            .unwrap();
        assert!(version.text().await.unwrap().contains("build_number"));
        let chunk = client
            .get(format!("http://{address}/assets/index-abc123.js"))
            .send()
            .await
            .unwrap();
        assert_eq!(chunk.status(), 404);
    }
    // 同一組接口、同一把憑據，推送的公鑰兩邊一樣。
    let mut keys = Vec::new();
    for address in [&backend.main, &backend.second] {
        let info = client
            .get(format!("http://{address}/api/v1/info"))
            .bearer_auth(&backend.token)
            .send()
            .await
            .unwrap();
        assert_eq!(info.status(), 200);
        let key = client
            .get(format!("http://{address}/api/v1/push/key"))
            .bearer_auth(&backend.token)
            .send()
            .await
            .unwrap();
        assert_eq!(key.status(), 200);
        let key: Value = serde_json::from_slice(&key.bytes().await.unwrap()).unwrap();
        keys.push(key["publicKey"].as_str().unwrap().to_string());
    }
    assert_eq!(keys[0], keys[1]);
}

/// 沒有可用 Flutter 頁面時，API 仍能管理服務、回傳 503 未開啟提示頁，不會回到已退役的 React 頁面。
#[tokio::test]
async fn missing_flutter_pages_keep_the_api_without_reviving_the_old_client() {
    let backend = Backend::launch(Some("flutter"), false);
    let client = reqwest::Client::new();
    let page = client
        .get(format!("http://{}/", backend.main))
        .send()
        .await
        .unwrap();
    assert_eq!(page.status(), 503);
    assert_eq!(page.headers()["cache-control"], "no-store");
    let body = page.text().await.unwrap();
    assert!(
        body.contains(tap_code_server::app_site::unmounted_notice()),
        "{body}"
    );
    assert!(!body.contains("react"), "{body}");
    let info = client
        .get(format!("http://{}/api/v1/info", backend.main))
        .bearer_auth(&backend.token)
        .send()
        .await
        .unwrap();
    assert_eq!(info.status(), 200);
}

#[tokio::test]
async fn old_service_units_find_flutter_and_report_its_version_without_a_web_directory() {
    let backend = Backend::with_legacy_paths(None, true, true);
    let client = reqwest::Client::new();
    for address in [&backend.main, &backend.second] {
        let page = client
            .get(format!("http://{address}/"))
            .send()
            .await
            .unwrap();
        assert_eq!(page.text().await.unwrap(), "flutter");
    }
    let info = client
        .get(format!("http://{}/api/v1/info", backend.main))
        .bearer_auth(&backend.token)
        .send()
        .await
        .unwrap();
    let info: Value = serde_json::from_slice(&info.bytes().await.unwrap()).unwrap();
    assert_eq!(info["web"]["build_number"], "2");
    let icon = client
        .get(format!("http://{}/api/v1/icon.png", backend.main))
        .send()
        .await
        .unwrap();
    assert_eq!(icon.status(), 200);
    assert_eq!(icon.headers()["content-type"], "image/png");
    assert!(icon
        .bytes()
        .await
        .unwrap()
        .starts_with(b"\x89PNG\r\n\x1a\n"));
}
