//! Flutter 工作區頁面與後備字型。主要網址與舊的第二個網址都提供同一份 Flutter 頁面；舊的
//! `TAP_CODE_MAIN_SITE=react` 只保留設定相容，不再選用另一套用戶端。
//!
//! Flutter 的主程式檔名不帶雜湊，每次部署都要重新確認快取；後備字型路徑帶版本，快取一年。
//! 中文與表情符號的後備字型由本機代下載，只接受建置時 `fonts.txt` 列出的項目。
use crate::{
    discovery::ingress::{Entry, Ingress},
    storage::Credential,
    AppState,
};
use axum::{
    body::Body,
    extract::{
        connect_info::ConnectInfo,
        ws::{Message, WebSocket, WebSocketUpgrade},
        FromRequestParts, Path, Request, State,
    },
    http::{header, HeaderValue, Method, StatusCode},
    middleware,
    response::{IntoResponse, Response},
    Json,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    path::{Path as FsPath, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, OnceLock, RwLock, Weak,
    },
    time::Duration,
};
use tower_http::services::ServeDir;

/// 舊的主要頁面選項仍可解析；所有已支援的設定都提供 Flutter。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum MainSite {
    #[default]
    Flutter,
}

impl MainSite {
    pub fn parse(value: Option<&str>) -> (Self, Option<String>) {
        let text = value.map(str::trim).unwrap_or_default();
        match text.to_ascii_lowercase().as_str() {
            "" | "react" | "flutter" => (Self::Flutter, None),
            _ => (
                Self::Flutter,
                Some(format!(
                    "TAP_CODE_MAIN_SITE 的值「{text}」无法识别，继续提供 Flutter 网页版"
                )),
            ),
        }
    }
}

/// 已保留的兩個連接埠都提供同一份用戶端。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pages {
    Flutter,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Arrangement {
    /// 沒有安裝頁面時只提供接口，服務仍可接受原生用戶端連線。
    pub main: Option<Pages>,
    pub second: Option<Pages>,
    pub warnings: Vec<String>,
}

/// 新部署使用 app-dir；舊單元的 static-dir/web-dir 仍指向 current/web 時，從同一份版本找 app-web。
/// 直接以 static-dir 提供 Flutter 也可使用；不把舊 React 的 index.html 當成 Flutter 頁面。
pub fn page_dir(legacy: Option<&FsPath>, flutter: Option<&FsPath>) -> Option<PathBuf> {
    let exists = |dir: &FsPath| dir.join("index.html").is_file();
    if let Some(dir) = flutter.filter(|dir| exists(dir)) {
        return Some(dir.to_path_buf());
    }
    let legacy = legacy?;
    if let Some(sibling) = legacy.parent().map(|dir| dir.join("app-web")) {
        if exists(&sibling) {
            return Some(sibling);
        }
    }
    if exists(legacy) && legacy.join("flutter_bootstrap.js").is_file() {
        return Some(legacy.to_path_buf());
    }
    None
}

/// 保留第二個連接埠，讓原本使用 Flutter 專用網址的頁面升級後繼續連線。
pub fn arrange(
    _wanted: MainSite,
    legacy: Option<&FsPath>,
    flutter: Option<&FsPath>,
    second: Option<std::net::SocketAddr>,
) -> Arrangement {
    let available = page_dir(legacy, flutter).is_some();
    let warnings = if !available && (legacy.is_some() || flutter.is_some()) {
        vec!["尚未找到 Flutter 网页版的 index.html；当前仅提供接口，请检查 TAP_CODE_APP_DIR 或重新安装客户端。".into()]
    } else {
        Vec::new()
    };
    Arrangement {
        main: available.then_some(Pages::Flutter),
        second: (available && second.is_some()).then_some(Pages::Flutter),
        warnings,
    }
}

/// macOS、Windows 網頁端尚未掛載時（桌面用戶端未開）回傳給瀏覽器的提示。
pub const UNMOUNTED_NOTICE: &str =
    "请在运行此执行内核的电脑上打开 Tap Code 客户端。客户端运行期间提供网页端，关闭客户端后网页端随之停止。";

/// Linux 網頁客戶端尚未安裝時回傳給瀏覽器的提示。
pub const UNMOUNTED_NOTICE_LINUX: &str =
    "请在运行此执行内核的机器上执行 tap-code update 安装网页客户端，或重新运行安装脚本。";

/// 照平台選的未掛載提示：Linux 的網頁客戶端是獨立安裝的，macOS、Windows 由桌面用戶端提供。
pub fn unmounted_notice() -> &'static str {
    if cfg!(target_os = "linux") {
        UNMOUNTED_NOTICE_LINUX
    } else {
        UNMOUNTED_NOTICE
    }
}

fn unmounted_title() -> &'static str {
    if cfg!(target_os = "linux") {
        "网页客户端尚未安装"
    } else {
        "网页端未开启"
    }
}

/// 未掛載提示頁：主畫面上的網頁 App 沒有重新整理鍵，頁面自己每隔幾秒探測一次，網頁端恢復就重新載入。
/// 探測用 HEAD 與 `no-store`，不留快取；關掉 JavaScript 時退回每 15 秒整頁重新整理。
const UNMOUNTED_TEMPLATE: &str = r#"<!doctype html><html lang="zh-Hans"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="dark light"><title>Tap Code Core</title><noscript><meta http-equiv="refresh" content="15"></noscript><style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:24px;box-sizing:border-box;font:15px/1.6 system-ui,-apple-system,sans-serif;background:#111315;color:#e5e7eb}main{max-width:520px}h1{font-size:17px;margin:0 0 8px}p{margin:0 0 8px}.hint{color:#9ca3af;font-size:13px}@media (prefers-color-scheme:light){body{background:#f7f7f8;color:#1f2328}.hint{color:#6b7280}}</style></head><body><main><h1>__TITLE__</h1><p>__NOTICE__</p><p class="hint">网页端恢复后，此页面将自动刷新。</p></main><script>(function(){var d=3000,t;function wait(){clearTimeout(t);t=setTimeout(probe,d);d=Math.min(Math.round(d*1.5),15000);}function probe(){fetch(location.href.split('#')[0],{method:'HEAD',cache:'no-store',credentials:'same-origin'}).then(function(r){if(r.ok){location.reload();}else{wait();}},wait);}document.addEventListener('visibilitychange',function(){if(!document.hidden){d=3000;probe();}});wait();})();</script></body></html>"#;

fn unmounted_html() -> &'static str {
    static HTML: OnceLock<String> = OnceLock::new();
    HTML.get_or_init(|| {
        UNMOUNTED_TEMPLATE
            .replace("__TITLE__", unmounted_title())
            .replace("__NOTICE__", unmounted_notice())
    })
}

/// 目前掛載中的網頁端資源包來源。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WebBundleSource {
    ExplicitAppDir,
    LinuxWebClient,
    LinuxLegacyRelease,
    DesktopLease { lease_id: u64 },
}

/// 執行期可熱切換的網頁端資源包快照（透過 `Arc` 共享，讀取端絕不跨 `.await` 持鎖）。
#[derive(Debug, Clone)]
pub struct ActiveWebBundle {
    pub app_dir: PathBuf,
    pub fonts_allowed: Arc<HashSet<String>>,
    pub bridge_dir: Option<PathBuf>,
    pub plugins_default_dir: Option<PathBuf>,
    pub themes_default_dir: Option<PathBuf>,
    pub version: Option<String>,
    pub build: Option<String>,
    pub source: WebBundleSource,
}

/// 桌面用戶端在掛載訊息裡附上的資訊；網頁包裡有 `web-release.json` 時以包裡的為準。
#[derive(Debug, Clone, Default)]
pub struct LeaseClient {
    pub version: Option<String>,
    pub build: Option<String>,
    pub client_api_level: Option<u32>,
    pub min_core_level: Option<u32>,
}

/// 租約被拒絕的原因：`code` 給用戶端判斷要不要重試，`message` 給使用者看（不含路徑，不透露路徑是否存在）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LeaseError {
    pub code: &'static str,
    pub message: String,
}

impl LeaseError {
    fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

/// 掛載租約的結果：`active` 是這個資源包現在是否正在對外提供（其他來源優先時為 false，等它們卸下才接手）。
#[derive(Debug, Clone)]
pub struct LeaseMounted {
    pub bundle: Arc<ActiveWebBundle>,
    pub active: bool,
}

fn read_json_value(path: &FsPath) -> Option<Value> {
    let bytes = std::fs::read(path).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn json_text_or_number(value: &Value) -> Option<String> {
    match value {
        Value::String(text) => Some(text.trim().to_string()).filter(|text| !text.is_empty()),
        Value::Number(num) => Some(num.to_string()),
        _ => None,
    }
}

/// 兼容等級：正整數，數字或字串都收（同 update/web.rs 的讀法）。
fn json_level(value: &Value) -> Option<u32> {
    match value {
        Value::Number(number) => number.as_u64().and_then(|v| u32::try_from(v).ok()),
        Value::String(text) => text.trim().parse::<u32>().ok(),
        _ => None,
    }
    .filter(|level| *level > 0)
}

fn parse_fonts_file(app_dir: &FsPath) -> Arc<HashSet<String>> {
    Arc::new(
        std::fs::read_to_string(app_dir.join("fonts.txt"))
            .map(|text| parse_list(&text))
            .unwrap_or_default(),
    )
}

fn is_regular_file_no_symlink(path: &FsPath) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_file())
}

/// 有內容的一般檔案（跟隨符號連結）：強制重新開機可能留下長度 0 的檔案。
fn is_nonempty_file(path: &FsPath) -> bool {
    std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() > 0)
}

fn is_real_dir(path: &FsPath) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_dir())
}

fn is_valid_flutter_app_dir(dir: &FsPath) -> bool {
    is_regular_file_no_symlink(&dir.join("index.html"))
        && is_regular_file_no_symlink(&dir.join("flutter_bootstrap.js"))
}

/// 桌面用戶端隨附的網頁包資料夾名稱（macOS 在 `Contents/Resources/web-bundle`，Windows 在 `data\web-bundle`）。
const LEASE_BUNDLE_DIR_NAME: &str = "web-bundle";
/// 檢查網頁包時最多看幾項（現在的網頁包約四百多個檔）。
const MAX_BUNDLE_ENTRIES: usize = 50_000;

/// 資料夾裡（含子資料夾）有沒有符號連結；項數超過上限或讀不了時也當成不合格。ServeDir 會跟著符號連結走，
/// 網頁包裡不應該有。
fn tree_is_plain(root: &FsPath) -> bool {
    let mut stack = vec![root.to_path_buf()];
    let mut seen = 0usize;
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            return false;
        };
        for entry in entries {
            let Ok(entry) = entry else {
                return false;
            };
            seen += 1;
            if seen > MAX_BUNDLE_ENTRIES {
                return false;
            }
            let Ok(kind) = entry.file_type() else {
                return false;
            };
            if kind.is_symlink() {
                return false;
            }
            if kind.is_dir() {
                stack.push(entry.path());
            }
        }
    }
    true
}

fn bundle_invalid(reason: impl std::fmt::Display) -> LeaseError {
    crate::log_warn!("拒绝桌面客户端的网页资源包：{reason}");
    LeaseError::new(
        "bundle_invalid",
        "客户端附带的网页端无效，请重新安装 Tap Code 客户端",
    )
}

impl ActiveWebBundle {
    pub fn from_explicit_app_dir(app_dir: PathBuf) -> Self {
        let ver_json = read_json_value(&app_dir.join("version.json"));
        let version = ver_json
            .as_ref()
            .and_then(|v| json_text_or_number(&v["version"]));
        let build = ver_json
            .as_ref()
            .and_then(|v| json_text_or_number(&v["build_number"]));
        let fonts_allowed = parse_fonts_file(&app_dir);
        Self {
            app_dir,
            fonts_allowed,
            bridge_dir: None,
            plugins_default_dir: None,
            themes_default_dir: None,
            version,
            build,
            source: WebBundleSource::ExplicitAppDir,
        }
    }

    pub fn from_web_client_root(root: &FsPath) -> Option<Self> {
        let app_dir = root.join("app-web");
        // 跟網頁端更新器的檢查一致：index.html 是空檔、或 version.json 在卻是空檔（寫到一半就斷電）時當作沒有網頁端，
        // 回 503 提示頁，不提供空白頁。
        let version_file = app_dir.join("version.json");
        if !is_nonempty_file(&app_dir.join("index.html"))
            || (version_file.exists() && !is_nonempty_file(&version_file))
        {
            return None;
        }
        let meta = read_json_value(&root.join("web-release.json"));
        let ver_json = read_json_value(&app_dir.join("version.json"));
        let version = meta
            .as_ref()
            .and_then(|v| json_text_or_number(&v["version"]))
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["version"]))
            });
        let build = meta
            .as_ref()
            .and_then(|v| json_text_or_number(&v["build"]))
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["build_number"]))
            });
        let fonts_allowed = parse_fonts_file(&app_dir);
        Some(Self {
            app_dir,
            fonts_allowed,
            bridge_dir: Some(root.join("bridge")).filter(|p| p.is_dir()),
            plugins_default_dir: Some(root.join("plugins/default")).filter(|p| p.is_dir()),
            themes_default_dir: Some(root.join("themes/default")).filter(|p| p.is_dir()),
            version,
            build,
            source: WebBundleSource::LinuxWebClient,
        })
    }

    pub fn from_legacy_release(root: &FsPath) -> Option<Self> {
        let app_dir = root.join("app-web");
        if !app_dir.join("index.html").is_file() {
            return None;
        }
        let rel = read_json_value(&root.join("release.json"));
        let ver_json = read_json_value(&app_dir.join("version.json"));
        let version = rel
            .as_ref()
            .and_then(|v| json_text_or_number(&v["webVersion"]))
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["version"]))
            });
        let build = rel
            .as_ref()
            .and_then(|v| json_text_or_number(&v["webBuild"]))
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["build_number"]))
            });
        let fonts_allowed = parse_fonts_file(&app_dir);
        Some(Self {
            app_dir,
            fonts_allowed,
            bridge_dir: Some(root.join("bridge")).filter(|p| p.is_dir()),
            plugins_default_dir: Some(root.join("plugins/default")).filter(|p| p.is_dir()),
            themes_default_dir: Some(root.join("themes/default")).filter(|p| p.is_dir()),
            version,
            build,
            source: WebBundleSource::LinuxLegacyRelease,
        })
    }

    /// 桌面用戶端隨附的網頁包：只收名為 `web-bundle`、底下有 `app-web/` 的資料夾，整個包裡不能有符號連結，
    /// 兼容等級照 `web-release.json`（沒有時照用戶端附上的）跟 Linux 獨立網頁端同一套規則檢查。
    /// 呼叫前必須已通過本機校驗（見 [`hosted_web_lease`]）；錯誤一律用同一句話，不透露路徑是否存在。
    pub fn from_desktop_lease(
        lease_id: u64,
        raw_dir: &str,
        client: &LeaseClient,
    ) -> Result<Self, LeaseError> {
        let trimmed = raw_dir.trim();
        let raw = FsPath::new(trimmed);
        if trimmed.is_empty() || !raw.is_absolute() {
            return Err(bundle_invalid("网页资源目录不是绝对路径"));
        }
        let canon = std::fs::canonicalize(raw)
            .map_err(|error| bundle_invalid(format!("{trimmed}：{error}")))?;
        let named = canon.file_name().is_some_and(|name| {
            name.to_string_lossy()
                .eq_ignore_ascii_case(LEASE_BUNDLE_DIR_NAME)
        });
        if !named || !is_real_dir(&canon) {
            return Err(bundle_invalid(format!(
                "{} 不是客户端附带的 {LEASE_BUNDLE_DIR_NAME} 目录",
                canon.display()
            )));
        }
        let app_dir = canon.join("app-web");
        if !is_real_dir(&app_dir) || !is_valid_flutter_app_dir(&app_dir) {
            return Err(bundle_invalid(format!(
                "{} 缺少 index.html 或 flutter_bootstrap.js",
                app_dir.display()
            )));
        }
        if !tree_is_plain(&canon) {
            return Err(bundle_invalid(format!(
                "{} 含有符号链接、无法读取或文件过多",
                canon.display()
            )));
        }
        let meta = read_json_value(&canon.join("web-release.json"));
        let meta_level = |key: &str| meta.as_ref().and_then(|v| json_level(&v[key]));
        let min_core_level = meta_level("minCoreLevel").or(client.min_core_level);
        let client_api_level = meta_level("clientApiLevel").or(client.client_api_level);
        let (Some(min_core_level), Some(client_api_level)) = (min_core_level, client_api_level)
        else {
            return Err(bundle_invalid(format!("{} 缺少兼容等级", canon.display())));
        };
        if min_core_level > crate::compat::CORE_API_LEVEL {
            crate::log_warn!(
                "客户端附带的网页端需要兼容等级 {min_core_level} 的执行内核，当前为 {}",
                crate::compat::CORE_API_LEVEL
            );
            return Err(LeaseError::new(
                "bundle_incompatible",
                "客户端附带的网页端需要更新版本的执行内核，请更新执行内核",
            ));
        }
        if client_api_level < crate::compat::MIN_CLIENT_LEVEL {
            crate::log_warn!(
                "客户端附带的网页端兼容等级为 {client_api_level}，执行内核要求至少 {}",
                crate::compat::MIN_CLIENT_LEVEL
            );
            return Err(LeaseError::new(
                "bundle_incompatible",
                "客户端附带的网页端版本过旧，请更新 Tap Code 客户端",
            ));
        }
        let sibling = |rel: &str| Some(canon.join(rel)).filter(|dir| is_real_dir(dir));
        let ver_json = read_json_value(&app_dir.join("version.json"));
        let version = client
            .version
            .clone()
            .or_else(|| {
                meta.as_ref()
                    .and_then(|v| json_text_or_number(&v["version"]))
            })
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["version"]))
            });
        let build = client
            .build
            .clone()
            .or_else(|| meta.as_ref().and_then(|v| json_text_or_number(&v["build"])))
            .or_else(|| {
                ver_json
                    .as_ref()
                    .and_then(|v| json_text_or_number(&v["build_number"]))
            });
        let fonts_allowed = parse_fonts_file(&app_dir);
        Ok(Self {
            app_dir,
            fonts_allowed,
            bridge_dir: sibling("bridge"),
            plugins_default_dir: sibling("plugins/default"),
            themes_default_dir: sibling("themes/default"),
            version,
            build,
            source: WebBundleSource::DesktopLease { lease_id },
        })
    }

    /// 幾條租約同時在時用來排先後的建置號：數字越大越新，看不出來的當 0。
    fn build_rank(&self) -> u64 {
        self.build
            .as_deref()
            .and_then(|build| build.trim().parse::<u64>().ok())
            .unwrap_or(0)
    }
}

/// 判斷 `--app-dir` 是否指向 `<release_dir>/app-web` 或 `<app_root>/{current,releases/*}/app-web`（舊服務單元的環境變數）。
pub fn is_release_app_web(
    app_dir: &FsPath,
    release_dir: Option<&FsPath>,
    app_root: Option<&FsPath>,
) -> bool {
    let same_or_under = |candidate: &FsPath, base: &FsPath| -> bool {
        if candidate == base || candidate.starts_with(base) {
            return true;
        }
        if let (Ok(c), Ok(b)) = (
            std::fs::canonicalize(candidate),
            std::fs::canonicalize(base),
        ) {
            if c == b || c.starts_with(&b) {
                return true;
            }
        }
        if candidate.file_name() == base.file_name() {
            if let (Some(cp), Some(bp)) = (candidate.parent(), base.parent()) {
                if let (Ok(cpc), Ok(bpc)) = (std::fs::canonicalize(cp), std::fs::canonicalize(bp)) {
                    if cpc == bpc {
                        return true;
                    }
                }
            }
        }
        false
    };
    if let Some(rel) = release_dir {
        if same_or_under(app_dir, &rel.join("app-web")) {
            return true;
        }
    }
    if let Some(root) = app_root {
        if same_or_under(app_dir, &root.join("current").join("app-web")) {
            return true;
        }
        let releases = root.join("releases");
        if app_dir.starts_with(&releases)
            || std::fs::canonicalize(app_dir)
                .ok()
                .zip(std::fs::canonicalize(&releases).ok())
                .is_some_and(|(c, r)| c.starts_with(&r))
        {
            return true;
        }
        if app_dir.file_name().is_some_and(|n| n == "app-web") {
            if let Some(parent) = app_dir.parent() {
                if let (Ok(pc), Ok(rc)) = (
                    std::fs::canonicalize(parent),
                    std::fs::canonicalize(&releases),
                ) {
                    if pc.starts_with(&rc) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

/// 本機校驗檔：執行內核每次啟動後第一次有租約時在資料目錄寫一份隨機密鑰（只有自己讀得到）。桌面用戶端讀得到
/// 這個檔，才證明它跟執行內核在同一台機器、同一個使用者底下；經同機代理、SSH 或 Tailscale 轉進來的遠端只拿得到
/// 接口憑據，拿不到這個檔。
pub const LEASE_KEY_FILE: &str = "hosted-web-lease.key";
/// 租約協定的版本（2：先互相證明讀得到本機校驗檔，再送網頁包的位置）。
pub const LEASE_PROTOCOL: u64 = 2;

struct LeaseKey {
    path: PathBuf,
    secret: String,
}

fn to_hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    bytes
        .iter()
        .fold(String::with_capacity(bytes.len() * 2), |mut out, b| {
            let _ = write!(out, "{b:02x}");
            out
        })
}

fn random_hex(len: usize) -> String {
    use rand::RngCore;
    let mut bytes = vec![0u8; len];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    to_hex(&bytes)
}

/// 只有自己讀得到的檔：先寫暫存檔再改名，讀的一方不會讀到寫了一半的內容。
fn write_private_file(path: &FsPath, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write as _;
    let dir = path.parent().unwrap_or_else(|| FsPath::new("."));
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let tmp = dir.join(format!(".{name}.{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        std::fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

fn create_lease_key(data_dir: &FsPath) -> std::io::Result<LeaseKey> {
    std::fs::create_dir_all(data_dir)?;
    let dir = std::fs::canonicalize(data_dir)?;
    let secret = random_hex(32);
    let path = dir.join(LEASE_KEY_FILE);
    write_private_file(&path, secret.as_bytes())?;
    Ok(LeaseKey { path, secret })
}

/// 租約雙方的證明：`HMAC-SHA256(本機校驗檔的內容, "tap-code-lease-<角色>\n<用戶端亂數>\n<執行內核亂數>")`，
/// 以小寫十六進位表示。角色是 `server`（執行內核先證明）或 `client`（用戶端再證明），兩者不能互換。
pub fn lease_proof(secret: &str, role: &str, client_nonce: &str, server_nonce: &str) -> String {
    use hmac::{Hmac, Mac};
    let mut mac = Hmac::<sha2::Sha256>::new_from_slice(secret.trim().as_bytes())
        .expect("HMAC 接受任意长度的密钥");
    mac.update(format!("tap-code-lease-{role}\n{client_nonce}\n{server_nonce}").as_bytes());
    to_hex(&mac.finalize().into_bytes())
}

fn proof_matches(expected: &str, got: &str) -> bool {
    use subtle::ConstantTimeEq;
    expected.len() == got.len() && bool::from(expected.as_bytes().ct_eq(got.as_bytes()))
}

fn valid_nonce(nonce: &str) -> bool {
    (32..=128).contains(&nonce.len())
        && nonce
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// 會經過代理才會帶的標頭：同機的 Nginx、Caddy、`tailscale serve` 轉到回環埠時，後端看到的來源也是
/// 127.0.0.1，帶著這些標頭的一律不當成本機直連。
const PROXY_HEADERS: &[&str] = &[
    "forwarded",
    "x-forwarded-for",
    "x-forwarded-host",
    "x-forwarded-proto",
    "x-forwarded-port",
    "x-forwarded-server",
    "x-real-ip",
    "x-client-ip",
    "x-original-forwarded-for",
    "x-cluster-client-ip",
    "true-client-ip",
    "cf-connecting-ip",
    "fastly-client-ip",
    "via",
    "tailscale-user-login",
    "tailscale-user-name",
    "tailscale-user-profile-pic",
    "tailscale-headers-info",
    "tailscale-app-capabilities",
];

/// 請求是否帶著代理才會加的標頭（見 [`PROXY_HEADERS`]）。
pub fn has_proxy_headers(headers: &axum::http::HeaderMap) -> bool {
    PROXY_HEADERS.iter().any(|name| headers.contains_key(*name))
}

/// 租約連線的時間設定：等握手、伺服器送 Ping 的間隔、多久沒收到任何訊框就當對方已不在。
#[derive(Debug, Clone, Copy)]
pub struct LeaseTiming {
    pub handshake: Duration,
    pub ping: Duration,
    pub idle: Duration,
}

impl Default for LeaseTiming {
    fn default() -> Self {
        Self {
            handshake: Duration::from_secs(15),
            ping: Duration::from_secs(15),
            idle: Duration::from_secs(60),
        }
    }
}

/// 掛載來源：磁碟上的（`--app-dir`、Linux 獨立網頁端、過渡格式的發佈包）優先，桌面租約只在沒有磁碟來源時提供。
/// 磁碟來源與每一條租約分開記，任何一邊變了都重算目前提供的那一份，彼此不會互相蓋掉。
#[derive(Default)]
struct Mounts {
    disk: Option<Arc<ActiveWebBundle>>,
    /// 最後套用的磁碟解析序號：較舊的解析結果晚到時不覆蓋較新的。
    disk_ticket: u64,
    disk_stamp: Option<(PathBuf, Option<std::time::SystemTime>, u64)>,
    leases: std::collections::BTreeMap<u64, Arc<ActiveWebBundle>>,
}

impl Mounts {
    /// 多條租約同時在時：建置號較新的優先，一樣新時取最早掛上的，連著的期間不會來回切換。
    fn best_lease(&self) -> Option<&Arc<ActiveWebBundle>> {
        self.leases
            .iter()
            .max_by(|(a_id, a), (b_id, b)| {
                a.build_rank()
                    .cmp(&b.build_rank())
                    .then_with(|| b_id.cmp(a_id))
            })
            .map(|(_, bundle)| bundle)
    }

    fn resolve(&self) -> Option<Arc<ActiveWebBundle>> {
        self.disk.clone().or_else(|| self.best_lease().cloned())
    }
}

fn same_bundle(a: Option<&Arc<ActiveWebBundle>>, b: Option<&Arc<ActiveWebBundle>>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => Arc::ptr_eq(a, b),
        (None, None) => true,
        _ => false,
    }
}

/// 預設插件與主題的保存位置（資料目錄底下）：桌面用戶端掛上時複製一份，關掉用戶端後原生 App 仍有預設插件與主題。
const DEFAULTS_DIR: &str = "web-defaults";
/// 複製預設插件與主題的上限。
const MAX_DEFAULTS_BYTES: u64 = 256 * 1024 * 1024;
const MAX_DEFAULTS_ENTRIES: usize = 20_000;

fn valid_stamp(stamp: &str) -> bool {
    !stamp.is_empty()
        && stamp.len() <= 160
        && !stamp.starts_with('.')
        && stamp
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn sanitize_stamp_part(text: &str) -> String {
    let cleaned: String = text
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '-'
            }
        })
        .take(48)
        .collect();
    cleaned.trim_start_matches('.').to_string()
}

/// 資料夾裡所有一般檔案的相對路徑、大小與修改時間（照路徑排序），用來判斷兩份預設插件與主題是不是同一份。
fn tree_fingerprint(hasher: &mut sha2::Sha256, label: &str, root: &FsPath) {
    use sha2::Digest;
    let mut files = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            let path = entry.path();
            if kind.is_dir() {
                stack.push(path);
            } else if kind.is_file() {
                let meta = entry.metadata().ok();
                let len = meta.as_ref().map(|m| m.len()).unwrap_or(0);
                let modified = meta
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or(0);
                let rel = path
                    .strip_prefix(root)
                    .map(|p| p.to_string_lossy().replace('\\', "/"))
                    .unwrap_or_default();
                files.push((rel, len, modified));
            }
            if files.len() > MAX_DEFAULTS_ENTRIES {
                break;
            }
        }
    }
    files.sort();
    hasher.update(label.as_bytes());
    for (rel, len, modified) in files {
        hasher.update(rel.as_bytes());
        hasher.update(b"\0");
        hasher.update(len.to_le_bytes());
        hasher.update(modified.to_le_bytes());
    }
}

/// 只複製一般檔案與資料夾（不跟符號連結），超過上限就失敗。
fn copy_plain_tree(src: &FsPath, dst: &FsPath, budget: &mut (u64, usize)) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        budget.1 += 1;
        if budget.1 > MAX_DEFAULTS_ENTRIES {
            return Err(std::io::Error::other("too many entries"));
        }
        let kind = entry.file_type()?;
        let target = dst.join(entry.file_name());
        if kind.is_dir() {
            copy_plain_tree(&entry.path(), &target, budget)?;
        } else if kind.is_file() {
            budget.0 += entry.metadata()?.len();
            if budget.0 > MAX_DEFAULTS_BYTES {
                return Err(std::io::Error::other("too large"));
            }
            std::fs::copy(entry.path(), &target)?;
        }
    }
    Ok(())
}

/// 動態網頁端掛載狀態：在 `AppState`、`update`、`Plugins`、`Themes` 與 HTTP 路由之間共享。
pub struct HostedWeb {
    /// 目前提供的那一份（由 `mounts` 推得的快照，讀取端只取這個）。
    active: Arc<RwLock<Option<Arc<ActiveWebBundle>>>>,
    /// 寫入一律先拿這把鎖，再更新 `active`，磁碟重新解析與租約掛載不會互相蓋掉。
    mounts: Mutex<Mounts>,
    disk_seq: AtomicU64,
    data_dir: PathBuf,
    font_cache: PathBuf,
    font_upstream: Mutex<String>,
    explicit_app_dir: Mutex<Option<PathBuf>>,
    app_root: Option<PathBuf>,
    release_dir: Option<PathBuf>,
    legacy_web_parent: Option<PathBuf>,
    legacy_direct_flutter: Option<PathBuf>,
    linux_fallback: bool,
    lease_seq: AtomicU64,
    lease_key: Mutex<Option<Arc<LeaseKey>>>,
    lease_timing: Mutex<LeaseTiming>,
    defaults_stamp: Mutex<Option<String>>,
    /// 保存一次只跑一個：兩條租約同時掛上時若並行，各自寫完後會把對方那一份當成舊的刪掉，兩份都不見。
    defaults_writer: Mutex<()>,
    revision: AtomicU64,
    changes: tokio::sync::watch::Sender<u64>,
    state: Mutex<Option<Weak<AppState>>>,
}

impl HostedWeb {
    fn blank(data_dir: &FsPath) -> Self {
        Self {
            active: Arc::new(RwLock::new(None)),
            mounts: Mutex::new(Mounts::default()),
            disk_seq: AtomicU64::new(0),
            data_dir: data_dir.to_path_buf(),
            font_cache: data_dir.join("cache").join("app-fonts"),
            font_upstream: Mutex::new(UPSTREAM.into()),
            explicit_app_dir: Mutex::new(None),
            app_root: None,
            release_dir: None,
            legacy_web_parent: None,
            legacy_direct_flutter: None,
            linux_fallback: false,
            lease_seq: AtomicU64::new(0),
            lease_key: Mutex::new(None),
            lease_timing: Mutex::new(LeaseTiming::default()),
            defaults_stamp: Mutex::new(Self::read_defaults_stamp(data_dir)),
            defaults_writer: Mutex::new(()),
            revision: AtomicU64::new(0),
            changes: tokio::sync::watch::channel(0).0,
            state: Mutex::new(None),
        }
    }

    pub fn open(
        data_dir: &FsPath,
        app_dir_arg: Option<&FsPath>,
        legacy_web_arg: Option<&FsPath>,
        release_dir: Option<&FsPath>,
        app_root: Option<&FsPath>,
    ) -> Arc<Self> {
        let explicit_app_dir = app_dir_arg
            .filter(|dir| !is_release_app_web(dir, release_dir, app_root))
            .filter(|dir| dir.join("index.html").is_file())
            .map(FsPath::to_path_buf);
        let legacy_direct_flutter = if explicit_app_dir.is_none() && app_dir_arg.is_none() {
            legacy_web_arg
                .filter(|dir| {
                    !is_release_app_web(dir, release_dir, app_root)
                        && dir.join("index.html").is_file()
                        && dir.join("flutter_bootstrap.js").is_file()
                })
                .map(FsPath::to_path_buf)
        } else {
            None
        };
        let legacy_web_parent = legacy_web_arg
            .and_then(FsPath::parent)
            .map(FsPath::to_path_buf);
        let hosted = Arc::new(Self {
            explicit_app_dir: Mutex::new(explicit_app_dir),
            app_root: app_root.map(FsPath::to_path_buf),
            release_dir: release_dir.map(FsPath::to_path_buf),
            legacy_web_parent,
            legacy_direct_flutter,
            linux_fallback: cfg!(target_os = "linux"),
            ..Self::blank(data_dir)
        });
        // 啟動時只記下磁碟來源，不發通知（還沒有任何連線）。
        let ticket = hosted.next_disk_ticket();
        let initial = hosted.resolve_disk_bundle();
        {
            let mut mounts = hosted.mounts.lock().unwrap_or_else(|e| e.into_inner());
            mounts.disk_ticket = ticket;
            mounts.disk_stamp = Self::stamp_for(initial.as_deref());
            mounts.disk = initial;
            hosted.publish(&mounts);
        }
        hosted
    }

    /// Linux 獨立網頁端的資料夾（`<app>/web-client`，還沒安裝時不存在）；其他平台沒有。
    pub(crate) fn web_client_dir(&self) -> Option<PathBuf> {
        self.app_root
            .as_ref()
            .filter(|_| cfg!(target_os = "linux"))
            .map(|root| root.join("web-client"))
    }

    pub fn unmounted(data_dir: &FsPath) -> Arc<Self> {
        Arc::new(Self::blank(data_dir))
    }

    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    pub fn bind_state(&self, state: &Arc<AppState>) {
        *self.state.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::downgrade(state));
    }

    pub fn handle(&self) -> &Arc<RwLock<Option<Arc<ActiveWebBundle>>>> {
        &self.active
    }

    pub fn active(&self) -> Option<Arc<ActiveWebBundle>> {
        self.active
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn set_font_upstream(&self, upstream: impl Into<String>) {
        *self.font_upstream.lock().unwrap_or_else(|e| e.into_inner()) = upstream.into();
    }

    /// 測試用：縮短租約的握手、Ping 與閒置時間。
    #[doc(hidden)]
    pub fn set_lease_timing(&self, timing: LeaseTiming) {
        *self.lease_timing.lock().unwrap_or_else(|e| e.into_inner()) = timing;
    }

    fn lease_timing(&self) -> LeaseTiming {
        *self.lease_timing.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// 掛載狀態變了就收到通知（租約連線據此告訴用戶端自己是否正在提供）。
    fn subscribe(&self) -> tokio::sync::watch::Receiver<u64> {
        self.changes.subscribe()
    }

    pub fn is_explicit_static(&self) -> bool {
        self.explicit_app_dir
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
            || self
                .active()
                .is_some_and(|b| b.source == WebBundleSource::ExplicitAppDir)
    }

    /// `/api/v1/info` 的 `webMode`：`static`（顯式 `--app-dir`）、`standalone`（Linux 獨立管理）、`hosted`（桌面端租約掛載）。
    pub fn web_mode(&self, standalone_available: bool) -> &'static str {
        if self.is_explicit_static() {
            "static"
        } else if standalone_available
            || (cfg!(target_os = "linux") && self.app_root.is_some())
            || self.active().is_some_and(|b| {
                matches!(
                    b.source,
                    WebBundleSource::LinuxWebClient | WebBundleSource::LinuxLegacyRelease
                )
            })
        {
            "standalone"
        } else {
            "hosted"
        }
    }

    pub fn mount_explicit(&self, app_dir: PathBuf) {
        *self
            .explicit_app_dir
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(app_dir.clone());
        let ticket = self.next_disk_ticket();
        let bundle = Arc::new(ActiveWebBundle::from_explicit_app_dir(app_dir));
        self.apply_disk(ticket, Some(bundle), true);
    }

    fn resolve_disk_bundle(&self) -> Option<Arc<ActiveWebBundle>> {
        if let Some(dir) = self
            .explicit_app_dir
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
        {
            if dir.join("index.html").is_file() {
                return Some(Arc::new(ActiveWebBundle::from_explicit_app_dir(dir)));
            }
        }
        if let Some(direct) = &self.legacy_direct_flutter {
            if direct.join("index.html").is_file() {
                return Some(Arc::new(ActiveWebBundle::from_explicit_app_dir(
                    direct.clone(),
                )));
            }
        }
        if let Some(root) = &self.app_root {
            if let Some(bundle) =
                ActiveWebBundle::from_web_client_root(&root.join("web-client").join("current"))
            {
                return Some(Arc::new(bundle));
            }
        }
        if self.linux_fallback {
            if let Some(rel) = &self.release_dir {
                if let Some(bundle) = ActiveWebBundle::from_legacy_release(rel) {
                    return Some(Arc::new(bundle));
                }
            }
            if let Some(parent) = &self.legacy_web_parent {
                if let Some(bundle) = ActiveWebBundle::from_legacy_release(parent) {
                    return Some(Arc::new(bundle));
                }
            }
        }
        None
    }

    fn stamp_for(
        bundle: Option<&ActiveWebBundle>,
    ) -> Option<(PathBuf, Option<std::time::SystemTime>, u64)> {
        let bundle = bundle?;
        let canonical =
            std::fs::canonicalize(&bundle.app_dir).unwrap_or_else(|_| bundle.app_dir.clone());
        let (modified, len) = std::fs::metadata(bundle.app_dir.join("version.json"))
            .map(|m| (m.modified().ok(), m.len()))
            .unwrap_or((None, 0));
        Some((canonical, modified, len))
    }

    fn next_disk_ticket(&self) -> u64 {
        self.disk_seq.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// 在鎖內重算目前提供的那一份並寫入快照；回傳 (之前, 之後)。
    fn publish(
        &self,
        mounts: &Mounts,
    ) -> (Option<Arc<ActiveWebBundle>>, Option<Arc<ActiveWebBundle>>) {
        let next = mounts.resolve();
        let mut guard = self.active.write().unwrap_or_else(|e| e.into_inner());
        let previous = std::mem::replace(&mut *guard, next.clone());
        (previous, next)
    }

    /// 套用一次磁碟解析的結果：序號比已套用的舊就丟掉；`force` 時即使內容沒變也通知（例如網頁端剛換新版）。
    fn apply_disk(&self, ticket: u64, next: Option<Arc<ActiveWebBundle>>, force: bool) -> bool {
        let stamp = Self::stamp_for(next.as_deref());
        let (changed, mounted) = {
            let mut mounts = self.mounts.lock().unwrap_or_else(|e| e.into_inner());
            if ticket <= mounts.disk_ticket {
                return false;
            }
            mounts.disk_ticket = ticket;
            if !force && mounts.disk_stamp == stamp && mounts.disk.is_some() == next.is_some() {
                return false;
            }
            mounts.disk_stamp = stamp;
            mounts.disk = next;
            let (previous, now) = self.publish(&mounts);
            (
                force || !same_bundle(previous.as_ref(), now.as_ref()),
                now.is_some(),
            )
        };
        if changed {
            self.notify_changed(mounted);
        }
        changed
    }

    /// 重新從磁碟解析並熱切換網頁端資源包（例如 `WebUpdater::apply` 切換 `web-client/current` 後）。
    /// 磁碟來源優先於桌面租約：租約在時也照樣換上磁碟的新版，磁碟來源不見了才由租約接手。
    pub fn reload(&self) -> Option<Arc<ActiveWebBundle>> {
        let ticket = self.next_disk_ticket();
        let next = self.resolve_disk_bundle();
        self.apply_disk(ticket, next, true);
        self.active()
    }

    /// 供背景監視檢查磁碟上的 `web-client/current` 或 `version.json` 是否在外部（例如命令列 `tap-code update`）被切換。
    pub fn reload_if_disk_changed(&self) {
        let ticket = self.next_disk_ticket();
        let next = self.resolve_disk_bundle();
        self.apply_disk(ticket, next, false);
    }

    pub fn next_lease_id(&self) -> u64 {
        self.lease_seq.fetch_add(1, Ordering::Relaxed) + 1
    }

    /// 這條租約的資源包現在是否正在對外提供。
    pub fn lease_is_active(&self, lease_id: u64) -> bool {
        self.active()
            .is_some_and(|b| b.source == WebBundleSource::DesktopLease { lease_id })
    }

    /// 掛上一條已通過本機校驗的桌面租約。磁碟來源在時只登記、不提供（`active == false`），磁碟來源卸下才接手。
    pub fn mount_desktop_lease(
        &self,
        lease_id: u64,
        bundle_dir: &str,
        client: &LeaseClient,
    ) -> Result<LeaseMounted, LeaseError> {
        let bundle = Arc::new(ActiveWebBundle::from_desktop_lease(
            lease_id, bundle_dir, client,
        )?);
        let (changed, active) = {
            let mut mounts = self.mounts.lock().unwrap_or_else(|e| e.into_inner());
            mounts.leases.insert(lease_id, Arc::clone(&bundle));
            let (previous, now) = self.publish(&mounts);
            (
                !same_bundle(previous.as_ref(), now.as_ref()),
                now.is_some_and(|b| Arc::ptr_eq(&b, &bundle)),
            )
        };
        if changed {
            self.notify_changed(true);
        }
        Ok(LeaseMounted { bundle, active })
    }

    /// 卸下一條租約；它正在提供時換回另一條仍在的租約或磁碟來源，都沒有時回到未掛載。
    pub fn release_lease(&self, lease_id: u64) {
        let (changed, mounted) = {
            let mut mounts = self.mounts.lock().unwrap_or_else(|e| e.into_inner());
            if mounts.leases.remove(&lease_id).is_none() {
                return;
            }
            let (previous, now) = self.publish(&mounts);
            (!same_bundle(previous.as_ref(), now.as_ref()), now.is_some())
        };
        if changed {
            self.notify_changed(mounted);
        }
    }

    fn lease_key(&self) -> Result<Arc<LeaseKey>, String> {
        let mut guard = self.lease_key.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(key) = guard.as_ref() {
            return Ok(Arc::clone(key));
        }
        let key = Arc::new(create_lease_key(&self.data_dir).map_err(|error| error.to_string())?);
        *guard = Some(Arc::clone(&key));
        Ok(key)
    }

    fn read_defaults_stamp(data_dir: &FsPath) -> Option<String> {
        let text = std::fs::read_to_string(data_dir.join(DEFAULTS_DIR).join("current")).ok()?;
        let stamp = text.trim().to_string();
        valid_stamp(&stamp).then_some(stamp)
    }

    /// 上次桌面用戶端掛上時保存的預設插件（`kind == "plugins"`）或主題（`"themes"`）；沒有時是 None。
    pub fn persisted_default_dir(&self, kind: &str) -> Option<PathBuf> {
        let stamp = self
            .defaults_stamp
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()?;
        let dir = self
            .data_dir
            .join(DEFAULTS_DIR)
            .join(stamp)
            .join(kind)
            .join("default");
        dir.is_dir().then_some(dir)
    }

    /// 把租約網頁包的預設插件與主題複製一份到資料目錄（同一份就不再複製），換成新的之後刪掉舊的。
    /// 桌面用戶端關掉後，原生 App 連這台執行內核仍有預設插件與主題。
    pub fn persist_defaults(&self, bundle: &ActiveWebBundle) {
        use sha2::Digest;
        let plugins = bundle.plugins_default_dir.as_deref();
        let themes = bundle.themes_default_dir.as_deref();
        if plugins.is_none() && themes.is_none() {
            return;
        }
        let _writing = self
            .defaults_writer
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let mut hasher = sha2::Sha256::new();
        if let Some(dir) = plugins {
            tree_fingerprint(&mut hasher, "plugins", dir);
        }
        if let Some(dir) = themes {
            tree_fingerprint(&mut hasher, "themes", dir);
        }
        let digest = to_hex(&hasher.finalize());
        let stamp = format!(
            "{}-{}-{}",
            sanitize_stamp_part(bundle.version.as_deref().unwrap_or("web")),
            sanitize_stamp_part(bundle.build.as_deref().unwrap_or("0")),
            &digest[..12]
        );
        if !valid_stamp(&stamp) {
            return;
        }
        let root = self.data_dir.join(DEFAULTS_DIR);
        let target = root.join(&stamp);
        let result = (|| -> std::io::Result<()> {
            if !target.join(".complete").is_file() {
                std::fs::create_dir_all(&root)?;
                let tmp = root.join(format!(".tmp-{}", uuid::Uuid::new_v4()));
                let copied = (|| -> std::io::Result<()> {
                    let mut budget = (0u64, 0usize);
                    if let Some(dir) = plugins {
                        copy_plain_tree(dir, &tmp.join("plugins").join("default"), &mut budget)?;
                    }
                    if let Some(dir) = themes {
                        copy_plain_tree(dir, &tmp.join("themes").join("default"), &mut budget)?;
                    }
                    std::fs::write(tmp.join(".complete"), stamp.as_bytes())?;
                    if target.exists() {
                        std::fs::remove_dir_all(&target)?;
                    }
                    std::fs::rename(&tmp, &target)
                })();
                if copied.is_err() {
                    let _ = std::fs::remove_dir_all(&tmp);
                }
                copied?;
            }
            let current = root.join("current");
            if std::fs::read_to_string(&current)
                .ok()
                .as_deref()
                .map(str::trim)
                != Some(stamp.as_str())
            {
                let tmp = root.join(format!(".current-{}", uuid::Uuid::new_v4()));
                std::fs::write(&tmp, stamp.as_bytes())?;
                if let Err(error) = std::fs::rename(&tmp, &current) {
                    let _ = std::fs::remove_file(&tmp);
                    return Err(error);
                }
            }
            Ok(())
        })();
        match result {
            Ok(()) => {
                *self
                    .defaults_stamp
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = Some(stamp.clone());
                if let Ok(entries) = std::fs::read_dir(&root) {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        let stale =
                            name != stamp && name != "current" && !name.starts_with(".tmp-");
                        if stale && entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                            let _ = std::fs::remove_dir_all(entry.path());
                        }
                    }
                }
            }
            Err(error) => {
                crate::log_warn!("未能保存客户端附带的默认插件与主题：{error}");
            }
        }
    }

    fn notify_changed(&self, try_init_plugins: bool) {
        let revision = self.revision.fetch_add(1, Ordering::Relaxed) + 1;
        self.changes.send_replace(revision);
        let state = self
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .and_then(Weak::upgrade);
        if let Some(state) = state {
            if try_init_plugins {
                state.plugins.retry_initialize_defaults();
            }
            state.plugins.notify_changed();
            state.themes.notify_changed();
        }
        crate::update::bump_version_revision();
        crate::events::notify();
    }
}

/// 後備字型的來源（Flutter 引擎預設的 `fontFallbackBaseUrl`）。
const UPSTREAM: &str = "https://fonts.gstatic.com/s/";

/// 一個字型檔最多這麼大（最大的約 1 MB）。
const MAX_FONT: usize = 8 * 1024 * 1024;

/// 後備字型：可以代下載的清單與存放的資料夾。
pub struct Fonts {
    allowed: HashSet<String>,
    cache: PathBuf,
    upstream: String,
}

impl Fonts {
    /// 清單在頁面資料夾的 `fonts.txt`（一行一個相對路徑）；沒有時什麼都不代下載。
    pub fn open(app_dir: &FsPath, data_dir: &FsPath) -> Self {
        let allowed = std::fs::read_to_string(app_dir.join("fonts.txt"))
            .map(|text| parse_list(&text))
            .unwrap_or_default();
        Self {
            allowed,
            cache: data_dir.join("cache").join("app-fonts"),
            upstream: UPSTREAM.into(),
        }
    }

    /// 測試用：換掉來源。
    pub fn with_upstream(mut self, upstream: impl Into<String>) -> Self {
        self.upstream = upstream.into();
        self
    }

    pub fn upstream(&self) -> &str {
        &self.upstream
    }
}

/// 清單的每一行要像引擎給的路徑（`notosanssc/v37/xxxx.97.woff2`）：不能跳出資料夾、不能是網址。
fn parse_list(text: &str) -> HashSet<String> {
    text.lines()
        .map(str::trim)
        .filter(|line| valid_path(line))
        .map(String::from)
        .collect()
}

fn valid_path(path: &str) -> bool {
    let parts: Vec<&str> = path.split('/').collect();
    parts.len() == 3
        && parts.iter().all(|part| {
            !part.is_empty()
                && !part.starts_with('.')
                && part
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        })
        && (path.ends_with(".woff2") || path.ends_with(".ttf") || path.ends_with(".otf"))
}

fn client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        crate::net_proxy::apply_env_proxy(
            reqwest::Client::builder()
                .user_agent(format!("Tap-Code/{}", crate::VERSION))
                .connect_timeout(Duration::from_secs(15)),
        )
        .build()
        .unwrap_or_default()
    })
}

fn font_response(path: &str, bytes: Vec<u8>) -> Response {
    let kind = if path.ends_with(".woff2") {
        "font/woff2"
    } else if path.ends_with(".otf") {
        "font/otf"
    } else {
        "font/ttf"
    };
    (
        [
            (header::CONTENT_TYPE, HeaderValue::from_static(kind)),
            (
                header::CACHE_CONTROL,
                HeaderValue::from_static("public, max-age=31536000, immutable"),
            ),
        ],
        Body::from(bytes),
    )
        .into_response()
}

async fn serve_cached_font(
    allowed: &HashSet<String>,
    cache_dir: &FsPath,
    upstream: &str,
    path: &str,
) -> Response {
    if !allowed.contains(path) {
        return StatusCode::NOT_FOUND.into_response();
    }
    let file = cache_dir.join(path);
    if let Ok(bytes) = tokio::fs::read(&file).await {
        return font_response(path, bytes);
    }
    let bytes = match fetch_font_bytes(upstream, path).await {
        Ok(bytes) => bytes,
        Err(error) => {
            crate::log_warn!("未能下载网页应用的字体 {path}：{error}");
            return StatusCode::BAD_GATEWAY.into_response();
        }
    };
    // 先寫到暫時的檔再改名：同時有兩個請求在下載時，不會讀到寫了一半的檔。
    if let Some(parent) = file.parent() {
        let _ = tokio::fs::create_dir_all(parent).await;
        let temp = parent.join(format!(
            ".{}.{}",
            file.file_name()
                .and_then(|name| name.to_str())
                .unwrap_or("font"),
            uuid::Uuid::new_v4()
        ));
        if tokio::fs::write(&temp, &bytes).await.is_ok()
            && tokio::fs::rename(&temp, &file).await.is_err()
        {
            let _ = tokio::fs::remove_file(&temp).await;
        }
    }
    font_response(path, bytes)
}

async fn fetch_font_bytes(upstream: &str, path: &str) -> Result<Vec<u8>, String> {
    let response = client()
        .get(format!("{upstream}{path}"))
        .timeout(Duration::from_secs(30))
        .send()
        .await
        .map_err(|error| error.to_string())?;
    if !response.status().is_success() {
        return Err(format!("{}", response.status()));
    }
    if response
        .content_length()
        .is_some_and(|length| length as usize > MAX_FONT)
    {
        return Err("too large".into());
    }
    let bytes = response.bytes().await.map_err(|error| error.to_string())?;
    if bytes.len() > MAX_FONT {
        return Err("too large".into());
    }
    Ok(bytes.to_vec())
}

/// `GET /fonts/{*path}`：存過的直接給；沒存過的向來源下載、存好再給。
pub async fn font(State(fonts): State<Arc<Fonts>>, Path(path): Path<String>) -> Response {
    serve_cached_font(&fonts.allowed, &fonts.cache, &fonts.upstream, &path).await
}

/// 動態掛載網頁端的後備字型路由：未掛載時直接回 404，不持鎖跨越 `.await`。
pub async fn hosted_font(
    State(hosted): State<Arc<HostedWeb>>,
    Path(path): Path<String>,
) -> Response {
    let Some(bundle) = hosted.active() else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let upstream = hosted
        .font_upstream
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    serve_cached_font(&bundle.fonts_allowed, &hosted.font_cache, &upstream, &path).await
}

/// 將路徑中的百分比編碼（`%XX`）解碼為 UTF-8 字串；不合法的轉義序列保持原樣。
fn decode_percent(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hi = (bytes[i + 1] as char).to_digit(16);
            let lo = (bytes[i + 2] as char).to_digit(16);
            if let (Some(h), Some(l)) = (hi, lo) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn matches_retired_segments(path: &str) -> bool {
    let mut segments: Vec<&str> = Vec::new();
    for part in path.split(['/', '\\']) {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." {
            segments.pop();
            continue;
        }
        segments.push(part);
    }
    match segments.first().copied() {
        Some(first) if first.eq_ignore_ascii_case("manage") => true,
        Some(first) if first.eq_ignore_ascii_case("api") => segments
            .get(1)
            .is_some_and(|second| second.eq_ignore_ascii_case("frontend")),
        _ => false,
    }
}

/// 判斷請求路徑在百分比解碼並正規化後，是否落入已退役的獨立服務管理器頁面或接口
/// （`/manage`、`/manage/*`、`/api/frontend`、`/api/frontend/*`）。
pub fn is_retired_manager_path(raw_path: &str) -> bool {
    if matches_retired_segments(raw_path) {
        return true;
    }
    let decoded = decode_percent(raw_path);
    matches_retired_segments(&decoded)
}

/// 已退役的獨立服務管理器頁面與接口（`/manage`、`/manage/*`、`/api/frontend`、`/api/frontend/*`）：
/// 明確回傳 410 Gone 與 `no-store`，不走靜態目錄或 SPA fallback，避免殘留檔案或瀏覽器快取看似仍可管理。
pub async fn retired_manager_route() -> Response {
    (
        StatusCode::GONE,
        [
            (
                header::CONTENT_TYPE,
                HeaderValue::from_static("text/plain; charset=utf-8"),
            ),
            (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
        ],
        "独立服务管理器已移除，请使用客户端中的“设置 → 执行内核”或命令行工具 tap-code 管理服务。",
    )
        .into_response()
}

/// 在進入快取中介層與靜態目錄之前，依解碼並正規化後的路徑攔截已退役的管理員路由，
/// 防止 `/%6Danage/`、`/manage%2Findex.html`、`/foo/../manage/` 等編碼或正規化變體繞過字面路由。
pub async fn reject_retired_manager(
    request: axum::extract::Request,
    next: middleware::Next,
) -> Response {
    if is_retired_manager_path(request.uri().path()) {
        return retired_manager_route().await;
    }
    next.run(request).await
}

/// 頁面的快取規則：API 不碰；後備字型由 [`font`] 自己設；建置期加上內容雜湊的字型與引擎檔快取一年（immutable）；
/// 其他同名檔（`index.html`、`main.dart.wasm`、`AssetManifest.bin`…）每次都問並以 ETag 回 304。
///
/// 問的時候照 ETag（檔案的大小與修改時間）回 304，沒變就不再傳一次。不照修改時間（If-Modified-Since）比：回到上一版時
/// 舊檔的修改時間比較早，照時間比會以為沒變（理由同 http.rs 的 static_cache）；ETag 只要不同就重新給。
async fn apply_cache_for_dir(
    dir: &FsPath,
    mut request: axum::extract::Request,
    next: middleware::Next,
) -> Response {
    let path = request.uri().path().to_string();
    if path == "/api"
        || path.starts_with("/api/")
        || path == "/healthz"
        || path.starts_with("/fonts/")
        || is_retired_manager_path(&path)
    {
        return next.run(request).await;
    }
    if is_immutable_asset(&path) {
        let mut response = next.run(request).await;
        if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
            response.headers_mut().insert(
                header::CACHE_CONTROL,
                HeaderValue::from_static("public, max-age=31536000, immutable"),
            );
        }
        return response;
    }
    request.headers_mut().remove(header::IF_MODIFIED_SINCE);
    let etag = etag_of(dir, &path);
    if let Some(etag) = &etag {
        let matched = request
            .headers()
            .get(header::IF_NONE_MATCH)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.split(',').any(|tag| tag.trim() == etag));
        if matched {
            return (
                StatusCode::NOT_MODIFIED,
                [
                    (header::ETAG, HeaderValue::from_str(etag).unwrap()),
                    (header::CACHE_CONTROL, HeaderValue::from_static("no-cache")),
                ],
            )
                .into_response();
        }
    }
    let mut response = next.run(request).await;
    if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
        let headers = response.headers_mut();
        headers
            .entry(header::CACHE_CONTROL)
            .or_insert(HeaderValue::from_static("no-cache"));
        if let Some(etag) = etag.and_then(|etag| HeaderValue::from_str(&etag).ok()) {
            headers.insert(header::ETAG, etag);
        }
    }
    response
}

pub async fn cache(
    State(dir): State<Arc<PathBuf>>,
    request: axum::extract::Request,
    next: middleware::Next,
) -> Response {
    apply_cache_for_dir(&dir, request, next).await
}

/// 快取中介層選定的那一份資源包：後面的靜態檔 fallback 沿用同一份，切換的瞬間不會把 A 包的 ETag 配上 B 包的內容。
#[derive(Clone)]
struct PinnedBundle(Option<Arc<ActiveWebBundle>>);

/// 動態掛載網頁端的快取中介層：先從 `RwLock` 複製出 `Option<Arc<ActiveWebBundle>>` 並立即釋放鎖，再套用快取規則。
pub async fn hosted_cache(
    State(hosted): State<Arc<HostedWeb>>,
    mut request: axum::extract::Request,
    next: middleware::Next,
) -> Response {
    let bundle = hosted.active();
    request
        .extensions_mut()
        .insert(PinnedBundle(bundle.clone()));
    let Some(bundle) = bundle else {
        return next.run(request).await;
    };
    apply_cache_for_dir(&bundle.app_dir, request, next).await
}

/// 非 API 的前端靜態資源 fallback：已掛載時由 `ServeDir` 提供（支援 `.br`／`.gz` 預壓縮），未掛載時對 GET/HEAD 回 503 提示頁。
pub async fn serve_hosted_fallback(hosted: &HostedWeb, request: Request) -> Response {
    let path = request.uri().path();
    if path == "/api" || path.starts_with("/api/") {
        return StatusCode::NOT_FOUND.into_response();
    }
    let bundle = match request.extensions().get::<PinnedBundle>() {
        Some(PinnedBundle(pinned)) => pinned.clone(),
        None => hosted.active(),
    };
    match bundle {
        Some(bundle) => {
            let mut service = ServeDir::new(&bundle.app_dir)
                .precompressed_br()
                .precompressed_gzip();
            match service.try_call(request).await {
                Ok(response) => response.into_response(),
                Err(_) => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
            }
        }
        None => match *request.method() {
            Method::GET => (
                StatusCode::SERVICE_UNAVAILABLE,
                [
                    (
                        header::CONTENT_TYPE,
                        HeaderValue::from_static("text/html; charset=utf-8"),
                    ),
                    (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
                ],
                unmounted_html(),
            )
                .into_response(),
            Method::HEAD => (
                StatusCode::SERVICE_UNAVAILABLE,
                [
                    (
                        header::CONTENT_TYPE,
                        HeaderValue::from_static("text/html; charset=utf-8"),
                    ),
                    (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
                ],
                Body::empty(),
            )
                .into_response(),
            _ => StatusCode::NOT_FOUND.into_response(),
        },
    }
}

pub async fn hosted_fallback(State(state): State<Arc<AppState>>, request: Request) -> Response {
    serve_hosted_fallback(&state.hosted_web, request).await
}

struct LeaseDropGuard {
    hosted: Arc<HostedWeb>,
    lease_id: u64,
}

impl Drop for LeaseDropGuard {
    fn drop(&mut self) {
        self.hosted.release_lease(self.lease_id);
    }
}

fn lease_denied() -> Response {
    (
        StatusCode::FORBIDDEN,
        [(header::CACHE_CONTROL, HeaderValue::from_static("no-store"))],
        Json(json!({
            "code": "loopback_direct_required",
            "error": "网页托管租约仅限本机客户端直接连接使用",
        })),
    )
        .into_response()
}

/// `GET /api/v1/system/hosted-web/lease`：本機桌面用戶端透過迴環 WebSocket 租約掛載隨附網頁端資源包，連線斷開即刻卸載。
///
/// 只限本機直連：來源必須是回環位址、入口是主要或網頁連接埠、沒有 Tap-Code 自己的中轉標頭，也沒有任何代理標頭
/// （[`PROXY_HEADERS`]）。升級後還要互相證明讀得到本機校驗檔（[`LEASE_KEY_FILE`]）才收網頁包的位置：
///
/// 1. 用戶端：`{"type":"hello","protocol":2,"nonce":<用戶端亂數>}`
/// 2. 執行內核：`{"type":"challenge","protocol":2,"nonce":<執行內核亂數>,"keyFile":<校驗檔路徑>,"proof":<server 證明>,"backendId":…}`
/// 3. 用戶端讀校驗檔、核對 server 證明（不對就不是本機的執行內核，不送任何路徑），再送
///    `{"type":"mount","proof":<client 證明>,"bundleDir":…,"clientVersion":…,"clientBuild":…,"clientApiLevel":…,"minCoreLevel":…}`
/// 4. 執行內核核對 client 證明與網頁包後回 `{"type":"mounted","active":…}`；之後 `active` 變了送 `{"type":"state","active":…}`。
///
/// 被拒絕時回 `{"type":"error","code":…,"message":…}` 後關閉連線。執行內核每隔一段時間送 WebSocket Ping，
/// 太久沒收到任何訊框就當對方已不在、卸下租約。
pub async fn hosted_web_lease(State(state): State<Arc<AppState>>, request: Request) -> Response {
    let loopback_entry = request
        .extensions()
        .get::<ConnectInfo<Ingress>>()
        .is_some_and(|ConnectInfo(ingress)| {
            ingress.peer.ip().to_canonical().is_loopback()
                && matches!(ingress.entry, Entry::Main | Entry::App | Entry::Twin)
        });
    if !loopback_entry
        || crate::memory_guard::api::relayed(request.headers())
        || has_proxy_headers(request.headers())
    {
        return lease_denied();
    }
    let Some(credential) = request.extensions().get::<Credential>().cloned() else {
        return lease_denied();
    };
    if !crate::memory_guard::api::direct_writable(&state, &credential, false) {
        return lease_denied();
    }
    let (mut parts, _) = request.into_parts();
    let ws = match WebSocketUpgrade::from_request_parts(&mut parts, &state).await {
        Ok(ws) => ws,
        Err(rejection) => return rejection.into_response(),
    };
    let credential_id = credential.id;
    ws.max_message_size(64 * 1024)
        .max_frame_size(64 * 1024)
        .on_upgrade(move |socket| handle_lease_socket(state, credential_id, socket))
}

/// 租約連線進行到哪一步。
enum LeasePhase {
    /// 等用戶端的 hello。
    AwaitHello,
    /// 已送出挑戰，等用戶端帶著證明的 mount。
    AwaitMount {
        client_nonce: String,
        server_nonce: String,
        key: Arc<LeaseKey>,
    },
    Mounted {
        active: bool,
    },
    /// 已拒絕舊版用戶端：留著連線到握手時限才關，舊版用戶端每次重連之間至少隔這麼久。
    Rejected,
}

fn lease_message(value: Value) -> Message {
    Message::Text(value.to_string().into())
}

fn lease_error(code: &str, message: &str) -> Message {
    lease_message(json!({"type": "error", "code": code, "message": message}))
}

async fn handle_lease_socket(state: Arc<AppState>, credential_id: String, socket: WebSocket) {
    let hosted = Arc::clone(&state.hosted_web);
    let lease_id = hosted.next_lease_id();
    let _guard = LeaseDropGuard {
        hosted: Arc::clone(&hosted),
        lease_id,
    };
    let timing = hosted.lease_timing();
    let (mut sender, mut receiver) = socket.split();
    let mut shutdown = state.shutdown.subscribe();
    let mut changes = hosted.subscribe();
    let mut phase = LeasePhase::AwaitHello;
    let mut last_seen = tokio::time::Instant::now();
    let handshake_deadline = tokio::time::sleep(timing.handshake);
    tokio::pin!(handshake_deadline);
    let mut tick = tokio::time::interval(timing.ping);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    tick.tick().await;

    loop {
        let mounted = matches!(phase, LeasePhase::Mounted { .. });
        tokio::select! {
            _ = shutdown.changed() => break,
            _ = &mut handshake_deadline, if !mounted => {
                if !matches!(phase, LeasePhase::Rejected) {
                    let _ = sender.send(lease_error("timeout", "等待网页端挂载请求超时")).await;
                }
                break;
            }
            changed = changes.changed(), if mounted => {
                if changed.is_err() {
                    continue;
                }
                let now_active = hosted.lease_is_active(lease_id);
                if let LeasePhase::Mounted { active } = &mut phase {
                    if *active != now_active {
                        *active = now_active;
                        if sender
                            .send(lease_message(json!({"type": "state", "active": now_active})))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                }
            }
            _ = tick.tick() => {
                if !state.store.credential_exists(&credential_id) {
                    let _ = sender
                        .send(lease_error("credential_revoked", "访问凭据无效或已被撤销"))
                        .await;
                    break;
                }
                if mounted {
                    if last_seen.elapsed() > timing.idle {
                        crate::log_warn!("桌面客户端的网页端租约长时间无响应，已卸载");
                        let _ = sender
                            .send(lease_error("idle_timeout", "客户端长时间无响应，网页端已停止"))
                            .await;
                        break;
                    }
                    if sender.send(Message::Ping(Default::default())).await.is_err() {
                        break;
                    }
                }
            }
            msg = receiver.next() => {
                last_seen = tokio::time::Instant::now();
                let text = match msg {
                    Some(Ok(Message::Text(text))) => text,
                    Some(Ok(Message::Ping(payload))) => {
                        if sender.send(Message::Pong(payload)).await.is_err() {
                            break;
                        }
                        continue;
                    }
                    Some(Ok(Message::Pong(_))) => continue,
                    _ => break,
                };
                if matches!(phase, LeasePhase::Rejected) {
                    continue;
                }
                let Ok(payload) = serde_json::from_str::<Value>(text.as_str()) else {
                    let _ = sender.send(lease_error("request_invalid", "请求格式有误")).await;
                    break;
                };
                let kind = payload["type"].as_str().unwrap_or_default();
                if kind == "ping" {
                    if sender.send(lease_message(json!({"type": "pong"}))).await.is_err() {
                        break;
                    }
                    continue;
                }
                match (&phase, kind) {
                    (LeasePhase::AwaitHello, "hello") => {
                        let client_nonce = payload["nonce"].as_str().unwrap_or_default().to_string();
                        let protocol = payload["protocol"].as_u64().unwrap_or(0);
                        if protocol < LEASE_PROTOCOL || !valid_nonce(&client_nonce) {
                            let _ = sender.send(lease_error("request_invalid", "请求格式有误")).await;
                            break;
                        }
                        let key = match hosted.lease_key() {
                            Ok(key) => key,
                            Err(error) => {
                                crate::log_warn!("未能创建网页端租约的本机校验文件：{error}");
                                let _ = sender
                                    .send(lease_error(
                                        "local_proof_unavailable",
                                        "执行内核无法创建本机校验文件",
                                    ))
                                    .await;
                                break;
                            }
                        };
                        let server_nonce = random_hex(32);
                        let proof = lease_proof(&key.secret, "server", &client_nonce, &server_nonce);
                        let backend_id = state.store.backend_id().ok();
                        let challenge = json!({
                            "type": "challenge",
                            "protocol": LEASE_PROTOCOL,
                            "nonce": server_nonce,
                            "keyFile": key.path.to_string_lossy(),
                            "proof": proof,
                            "backendId": backend_id,
                        });
                        if sender.send(lease_message(challenge)).await.is_err() {
                            break;
                        }
                        phase = LeasePhase::AwaitMount { client_nonce, server_nonce, key };
                    }
                    (LeasePhase::AwaitHello, "mount") => {
                        // 舊版用戶端不做本機校驗就送網頁包位置：一律拒絕。
                        crate::log_info!("拒绝未经本机校验的网页端租约（客户端版本过旧）");
                        if sender
                            .send(lease_error(
                                "local_proof_required",
                                "请更新 Tap Code 客户端后再提供网页端",
                            ))
                            .await
                            .is_err()
                        {
                            break;
                        }
                        phase = LeasePhase::Rejected;
                    }
                    (LeasePhase::AwaitMount { client_nonce, server_nonce, key }, "mount") => {
                        let expected = lease_proof(&key.secret, "client", client_nonce, server_nonce);
                        let proof = payload["proof"].as_str().unwrap_or_default();
                        if !proof_matches(&expected, proof) {
                            crate::log_warn!("拒绝未通过本机校验的网页端租约");
                            let _ = sender
                                .send(lease_error("local_proof_failed", "本机校验未通过"))
                                .await;
                            break;
                        }
                        let bundle_dir = payload["bundleDir"].as_str().unwrap_or_default().to_string();
                        let client = LeaseClient {
                            version: json_text_or_number(&payload["clientVersion"]),
                            build: json_text_or_number(&payload["clientBuild"]),
                            client_api_level: json_level(&payload["clientApiLevel"]),
                            min_core_level: json_level(&payload["minCoreLevel"]),
                        };
                        let mounting = Arc::clone(&hosted);
                        let result = tokio::task::spawn_blocking(move || {
                            mounting.mount_desktop_lease(lease_id, &bundle_dir, &client)
                        })
                        .await
                        .unwrap_or_else(|error| {
                            Err(LeaseError::new("internal", format!("挂载网页端失败：{error}")))
                        });
                        match result {
                            Ok(LeaseMounted { bundle, active }) => {
                                crate::log_info!(
                                    "桌面客户端已挂载网页端 {}（{}）",
                                    bundle.version.as_deref().unwrap_or("未知版本"),
                                    if active { "正在提供" } else { "其他来源优先，暂不提供" }
                                );
                                let reply = json!({
                                    "type": "mounted",
                                    "active": active,
                                    "version": bundle.version,
                                    "build": bundle.build,
                                });
                                if sender.send(lease_message(reply)).await.is_err() {
                                    break;
                                }
                                let persisting = Arc::clone(&hosted);
                                drop(tokio::task::spawn_blocking(move || persisting.persist_defaults(&bundle)));
                                last_seen = tokio::time::Instant::now();
                                phase = LeasePhase::Mounted { active };
                            }
                            Err(error) => {
                                let _ = sender.send(lease_error(error.code, &error.message)).await;
                                break;
                            }
                        }
                    }
                    (LeasePhase::Mounted { .. }, "unmount") => {
                        hosted.release_lease(lease_id);
                        let _ = sender
                            .send(lease_message(json!({"type": "unmounted"})))
                            .await;
                        break;
                    }
                    _ => {
                        let _ = sender.send(lease_error("request_invalid", "请求格式有误")).await;
                        break;
                    }
                }
            }
        }
    }
    let _ = sender.close().await;
}

fn is_hex_digest(s: &str) -> bool {
    (8..=16).contains(&s.len()) && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// 建置期加上內容雜湊的不可變靜態檔（見 app/tool/fonts/web_optimize.py）：
/// - `/canvaskit/<8-16 hex>/...`（Skwasm／CanvasKit 渲染引擎）
/// - `/assets/assets/fonts/web/<name>.<8-16 hex>.woff2` 或 `/assets/fonts/web/<name>.<8-16 hex>.woff2`
/// - `/main.dart.<8-16 hex>.wasm`、`/main.dart.<8-16 hex>.mjs`、`/main.dart_module<digits>.<8-16 hex>.wasm`
fn is_immutable_asset(path: &str) -> bool {
    if let Some(rest) = path.strip_prefix("/canvaskit/") {
        if let Some((digest, tail)) = rest.split_once('/') {
            return is_hex_digest(digest) && !tail.is_empty();
        }
        return false;
    }
    if let Some(file) = path
        .strip_prefix("/assets/assets/fonts/web/")
        .or_else(|| path.strip_prefix("/assets/fonts/web/"))
    {
        if let Some(stem) = file.strip_suffix(".woff2") {
            if let Some((_, digest)) = stem.rsplit_once('.') {
                return is_hex_digest(digest);
            }
        }
    }
    if let Some(file) = path.strip_prefix('/') {
        if !file.contains('/') {
            if let Some(stem) = file
                .strip_suffix(".wasm")
                .or_else(|| file.strip_suffix(".mjs"))
            {
                if let Some((prefix, digest)) = stem.rsplit_once('.') {
                    if is_hex_digest(digest) {
                        if prefix == "main.dart" {
                            return true;
                        }
                        if let Some(num) = prefix.strip_prefix("main.dart_module") {
                            return !num.is_empty() && num.bytes().all(|b| b.is_ascii_digit());
                        }
                    }
                }
            }
        }
    }
    false
}

/// 頁面資料夾裡那個檔的 ETag（大小與修改時間）；不是單純的檔案路徑（要解碼的、跳出資料夾的）就不給。
fn etag_of(dir: &FsPath, path: &str) -> Option<String> {
    let relative = path.trim_start_matches('/');
    let relative = if relative.is_empty() {
        "index.html"
    } else {
        relative
    };
    let simple = relative.split('/').all(|part| {
        !part.is_empty()
            && !part.starts_with('.')
            && part
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    });
    if !simple {
        return None;
    }
    let meta = std::fs::metadata(dir.join(relative))
        .ok()
        .filter(|meta| meta.is_file())?;
    let modified = meta
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some(format!("W/\"{:x}-{:x}\"", meta.len(), modified))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_engine_style_paths_are_allowed() {
        let list = parse_list(
            "notosanssc/v37/k3kCo84MPvpLmixcA63oeAL7Iqp5IZJF9bmaG9_FnYxNbPzS5HE.97.woff2\n\
             notocoloremoji/v32/Yq6P-KqIXTD0t4D9z1ESnKM3-HpFabsE4tq3luCC7p-aXxcn.0.woff2\n\
             ../../etc/passwd.woff2\n\
             notosanssc/v37/../x.woff2\n\
             https://evil.example/a.woff2\n\
             notosanssc/v37/a.js\n\
             notosanssc/.hidden/a.woff2\n\
             notosanssc/a.woff2\n",
        );
        assert_eq!(list.len(), 2, "{list:?}");
        assert!(list.iter().all(|path| path.starts_with("noto")));
    }

    /// 第一次向來源下載、存起來；之後來源不在了也照樣給。
    #[tokio::test]
    async fn fonts_are_fetched_once_and_kept() {
        use axum::{routing::get, Router};
        let hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = Arc::clone(&hits);
        let upstream = Router::new().route(
            "/s/notosanssc/v37/a.0.woff2",
            get(move || {
                counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                async { "font-bytes" }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move { axum::serve(listener, upstream).await });
        let app = tempfile::tempdir().unwrap();
        let data = tempfile::tempdir().unwrap();
        std::fs::write(app.path().join("fonts.txt"), "notosanssc/v37/a.0.woff2\n").unwrap();
        let fonts = Arc::new(
            Fonts::open(app.path(), data.path()).with_upstream(format!("http://{address}/s/")),
        );
        let path = "notosanssc/v37/a.0.woff2".to_string();
        let read = |response: Response| async move {
            let kind = response.headers()[header::CONTENT_TYPE].clone();
            let cache = response.headers()[header::CACHE_CONTROL].clone();
            let body = axum::body::to_bytes(response.into_body(), MAX_FONT)
                .await
                .unwrap();
            (kind, cache, body)
        };
        let (kind, cache, body) =
            read(font(State(Arc::clone(&fonts)), Path(path.clone())).await).await;
        assert_eq!(kind, "font/woff2");
        assert!(cache.to_str().unwrap().contains("immutable"));
        assert_eq!(&body[..], b"font-bytes");
        server.abort();
        let (_, _, body) = read(font(State(Arc::clone(&fonts)), Path(path.clone())).await).await;
        assert_eq!(&body[..], b"font-bytes");
        assert_eq!(hits.load(std::sync::atomic::Ordering::SeqCst), 1);
        // 清單外的不下載。
        let missing = font(State(fonts), Path("notosanssc/v37/b.0.woff2".into())).await;
        assert_eq!(missing.status(), StatusCode::NOT_FOUND);
    }

    #[test]
    fn main_site_defaults_and_legacy_values_all_select_flutter() {
        for value in [None, Some(""), Some("react"), Some(" Flutter ")] {
            assert_eq!(MainSite::parse(value), (MainSite::Flutter, None));
        }
        let (site, warning) = MainSite::parse(Some("fluter"));
        assert_eq!(site, MainSite::Flutter);
        assert!(warning.unwrap().contains("fluter"));
    }

    #[test]
    fn both_existing_ports_serve_flutter_without_a_react_fallback() {
        let pages = tempfile::tempdir().unwrap();
        let legacy = pages.path().join("web");
        let flutter = pages.path().join("app-web");
        std::fs::create_dir_all(&legacy).unwrap();
        std::fs::create_dir_all(&flutter).unwrap();
        std::fs::write(legacy.join("index.html"), "retired-client").unwrap();
        let second = Some("127.0.0.1:3002".parse().unwrap());
        let missing = arrange(MainSite::Flutter, Some(&legacy), Some(&flutter), second);
        assert_eq!((missing.main, missing.second), (None, None));
        assert!(missing.warnings[0].contains("index.html"));
        std::fs::write(flutter.join("index.html"), "flutter").unwrap();
        let both = arrange(MainSite::Flutter, Some(&legacy), Some(&flutter), second);
        assert_eq!(
            (both.main, both.second),
            (Some(Pages::Flutter), Some(Pages::Flutter))
        );
        assert!(both.warnings.is_empty());
        let one = arrange(MainSite::Flutter, None, Some(&flutter), None);
        assert_eq!((one.main, one.second), (Some(Pages::Flutter), None));
        assert!(one.warnings.is_empty());
    }

    #[test]
    fn legacy_service_paths_find_flutter_in_the_same_release() {
        let pages = tempfile::tempdir().unwrap();
        let legacy = pages.path().join("web");
        let flutter = pages.path().join("app-web");
        std::fs::create_dir_all(&flutter).unwrap();
        std::fs::write(flutter.join("index.html"), "flutter").unwrap();
        assert_eq!(page_dir(Some(&legacy), None), Some(flutter.clone()));
        let direct = pages.path().join("direct");
        std::fs::create_dir_all(&direct).unwrap();
        std::fs::write(direct.join("index.html"), "flutter").unwrap();
        std::fs::write(direct.join("flutter_bootstrap.js"), "bootstrap").unwrap();
        assert_eq!(page_dir(Some(&direct), None), Some(flutter));
        assert_eq!(page_dir(None, Some(&direct)), Some(direct.clone()));
        std::fs::remove_dir_all(pages.path().join("app-web")).unwrap();
        assert_eq!(page_dir(Some(&direct), None), Some(direct));
        assert_eq!(page_dir(None, None), None);
    }

    /// Linux 獨立網頁客戶端的 index.html 或 version.json 是空檔（強制重新開機留下的）時當作沒有網頁端，不提供空白頁。
    #[test]
    fn empty_web_client_files_count_as_not_installed() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("web-client/current");
        let app = root.join("app-web");
        std::fs::create_dir_all(&app).unwrap();
        std::fs::write(
            app.join("version.json"),
            r#"{"version":"1.2.3","build_number":"7"}"#,
        )
        .unwrap();

        std::fs::write(app.join("index.html"), "").unwrap();
        assert!(ActiveWebBundle::from_web_client_root(&root).is_none());

        std::fs::write(app.join("index.html"), "<html></html>").unwrap();
        let bundle = ActiveWebBundle::from_web_client_root(&root).unwrap();
        assert_eq!(bundle.version.as_deref(), Some("1.2.3"));

        std::fs::write(app.join("version.json"), "").unwrap();
        assert!(ActiveWebBundle::from_web_client_root(&root).is_none());

        // 沒有 version.json 的建置照舊可用（只是不知道版本）。
        std::fs::remove_file(app.join("version.json")).unwrap();
        assert!(ActiveWebBundle::from_web_client_root(&root).is_some());

        // 整個執行內核看來：空的 index.html 回 503 提示頁。
        std::fs::write(app.join("index.html"), "").unwrap();
        let hosted = HostedWeb::open(dir.path(), None, None, None, Some(dir.path()));
        assert!(hosted.active().is_none());
        std::fs::write(app.join("index.html"), "<html>ok</html>").unwrap();
        hosted.reload_if_disk_changed();
        assert_eq!(
            hosted.active().map(|b| b.source.clone()),
            Some(WebBundleSource::LinuxWebClient)
        );
    }

    #[test]
    fn etags_follow_size_and_time_and_stay_inside() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("canvaskit")).unwrap();
        std::fs::write(dir.path().join("index.html"), "a").unwrap();
        std::fs::write(dir.path().join("canvaskit/canvaskit.wasm"), "wasm").unwrap();
        let index = etag_of(dir.path(), "/").unwrap();
        assert_eq!(etag_of(dir.path(), "/index.html"), Some(index.clone()));
        assert!(etag_of(dir.path(), "/canvaskit/canvaskit.wasm").is_some());
        assert!(etag_of(dir.path(), "/canvaskit").is_none(), "資料夾沒有");
        assert!(etag_of(dir.path(), "/../etc/passwd").is_none());
        assert!(etag_of(dir.path(), "/a%2e%2e/x").is_none());
        // 內容換了（大小不同）就是不同的 ETag。
        std::fs::write(dir.path().join("index.html"), "bb").unwrap();
        assert_ne!(etag_of(dir.path(), "/").unwrap(), index);
    }

    #[test]
    fn fingerprinted_fonts_and_canvaskit_are_immutable() {
        assert!(is_immutable_asset("/canvaskit/a1b2c3d4/skwasm.wasm"));
        assert!(is_immutable_asset(
            "/canvaskit/0123456789abcdef/chromium/canvaskit.wasm"
        ));
        assert!(is_immutable_asset(
            "/assets/assets/fonts/web/NotoSansSC-400.a1b2c3d4.woff2"
        ));
        assert!(is_immutable_asset("/main.dart.a1b2c3d4.wasm"));
        assert!(is_immutable_asset("/main.dart.a1b2c3d4.mjs"));
        assert!(is_immutable_asset("/main.dart_module1.a1b2c3d4.wasm"));
        assert!(is_immutable_asset(
            "/main.dart_module12.0123456789abcdef.wasm"
        ));
        assert!(!is_immutable_asset("/canvaskit/skwasm.wasm"));
        assert!(!is_immutable_asset("/canvaskit/a1b2c3d4/"));
        assert!(!is_immutable_asset("/assets/AssetManifest.bin"));
        assert!(!is_immutable_asset("/assets/FontManifest.json"));
        assert!(!is_immutable_asset(
            "/assets/assets/fonts/web/NotoSansSC-400.woff2"
        ));
        assert!(!is_immutable_asset("/main.dart.wasm"));
        assert!(!is_immutable_asset("/main.dart_module1.wasm"));
        assert!(!is_immutable_asset("/main.dart.js"));
    }

    #[tokio::test]
    async fn retired_manager_paths_return_gone_even_when_stale_files_exist() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let root = tempfile::tempdir().unwrap();
        let app_dir = root.path().join("app-web");
        std::fs::create_dir_all(app_dir.join("manage")).unwrap();
        std::fs::create_dir_all(app_dir.join("assets")).unwrap();
        std::fs::write(app_dir.join("index.html"), "<html>flutter</html>").unwrap();
        std::fs::write(app_dir.join("assets/manage-icon.txt"), "ok-asset").unwrap();
        std::fs::write(
            app_dir.join("manage/index.html"),
            "<html>stale-manager</html>",
        )
        .unwrap();

        let state = crate::AppState::for_test(root.path());
        let fonts = Arc::new(Fonts::open(&app_dir, &root.path().join("data")));
        let router = crate::http::app_router(Arc::clone(&state), app_dir.clone(), fonts);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = tokio::spawn(async move {
            axum::serve(listener, router).await.unwrap();
        });
        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        // 主入口與非 /manage 前綴的一般靜態檔照常提供 Flutter 網頁版資源。
        let home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(home.status(), StatusCode::OK);
        assert_eq!(home.text().await.unwrap(), "<html>flutter</html>");
        let asset = client
            .get(format!("{base}/assets/manage-icon.txt"))
            .send()
            .await
            .unwrap();
        assert_eq!(asset.status(), StatusCode::OK);
        assert_eq!(asset.text().await.unwrap(), "ok-asset");

        // 以原始 TCP 請求送出字面、百分比編碼與路徑正規化變體，不經 client 改寫，確認全部回 410 Gone 且不快取。
        for (method, raw_path) in [
            ("GET", "/manage"),
            ("GET", "/manage/"),
            ("POST", "/manage/"),
            ("GET", "/manage/index.html"),
            ("GET", "/manage/manager.js"),
            ("GET", "/%6Danage/"),
            ("GET", "/%6danage/index.html"),
            ("GET", "/manage%2Findex.html"),
            ("GET", "/./manage/"),
            ("GET", "/foo/../manage/index.html"),
            ("GET", "/api/frontend"),
            ("GET", "/api/frontend/"),
            ("GET", "/api/frontend/status"),
            ("POST", "/api/frontend/action"),
            ("GET", "/api/%66rontend/status"),
            ("GET", "/api/frontend%2Fstatus"),
        ] {
            let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
            let req = format!(
                "{method} {raw_path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).await.unwrap();
            let mut buf = Vec::new();
            stream.read_to_end(&mut buf).await.unwrap();
            let raw_resp = String::from_utf8_lossy(&buf);
            let status_line = raw_resp.lines().next().unwrap_or("");
            assert!(
                status_line.contains(" 410 "),
                "method={method} path={raw_path} status={status_line}"
            );
            assert!(
                raw_resp
                    .to_ascii_lowercase()
                    .contains("cache-control: no-store"),
                "method={method} path={raw_path} resp={raw_resp}"
            );
            assert!(
                !raw_resp.contains("stale-manager"),
                "method={method} path={raw_path}"
            );
            assert!(
                !raw_resp.contains("<html>flutter</html>"),
                "method={method} path={raw_path}"
            );
        }

        handle.abort();
        state.sessions.shutdown();
    }

    use crate::discovery::ingress::TaggedListener;
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as WsMessage};

    type LeaseSocket = tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >;

    /// 一個只聽回環主要入口的測試後端（租約接口照正式的路由與中介層）。
    struct Harness {
        root: tempfile::TempDir,
        state: Arc<AppState>,
        addr: std::net::SocketAddr,
        token: String,
        client: reqwest::Client,
        tasks: Vec<tokio::task::JoinHandle<()>>,
    }

    impl Harness {
        async fn start() -> Self {
            let root = tempfile::tempdir().unwrap();
            let state = crate::AppState::for_test(root.path());
            let token = state.store.create_token("桌面客户端").unwrap()["token"]
                .as_str()
                .unwrap()
                .to_string();
            let router = crate::http::hosted_router(Arc::clone(&state));
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let task = tokio::spawn(async move {
                let _ = axum::serve(
                    TaggedListener::new(listener, Entry::Main),
                    router.into_make_service_with_connect_info::<Ingress>(),
                )
                .await;
            });
            Self {
                root,
                state,
                addr,
                token,
                client: reqwest::Client::new(),
                tasks: vec![task],
            }
        }

        fn data_dir(&self) -> PathBuf {
            self.root.path().join("data")
        }

        async fn home(&self) -> (StatusCode, String) {
            let resp = self
                .client
                .get(format!("http://{}/", self.addr))
                .send()
                .await
                .unwrap();
            let status = resp.status();
            (status, resp.text().await.unwrap())
        }

        /// 等首頁回到指定的狀態（租約卸下是在連線結束後才發生）。
        async fn wait_home(&self, want: StatusCode) -> String {
            for _ in 0..150 {
                let (status, body) = self.home().await;
                if status == want {
                    return body;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            panic!("首页未回到 {want}");
        }

        async fn open(&self) -> LeaseSocket {
            let mut req = format!("ws://{}/api/v1/system/hosted-web/lease", self.addr)
                .into_client_request()
                .unwrap();
            req.headers_mut().insert(
                "authorization",
                format!("Bearer {}", self.token).parse().unwrap(),
            );
            tokio_tungstenite::connect_async(req).await.unwrap().0
        }

        /// 走完整的第 2 版握手並送出掛載，回傳 (連線, 執行內核的回應)。
        async fn lease(&self, bundle: &FsPath) -> (LeaseSocket, Value) {
            let mut ws = self.open().await;
            let (nonce, challenge) = lease_hello(&mut ws).await;
            let reply = lease_mount(&mut ws, &nonce, &challenge, bundle, json!({})).await;
            (ws, reply)
        }
    }

    impl Drop for Harness {
        fn drop(&mut self) {
            for task in &self.tasks {
                task.abort();
            }
            self.state.sessions.shutdown();
        }
    }

    async fn lease_recv(ws: &mut LeaseSocket) -> Value {
        loop {
            match tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .expect("等待租约回应超时")
            {
                Some(Ok(WsMessage::Text(text))) => {
                    return serde_json::from_str(text.as_str()).unwrap()
                }
                Some(Ok(WsMessage::Ping(_) | WsMessage::Pong(_))) => continue,
                other => panic!("租约连接意外结束：{other:?}"),
            }
        }
    }

    async fn lease_send(ws: &mut LeaseSocket, value: Value) {
        ws.send(WsMessage::Text(value.to_string().into()))
            .await
            .unwrap();
    }

    /// 送 hello、收挑戰：回傳 (用戶端亂數, 挑戰)。
    async fn lease_hello(ws: &mut LeaseSocket) -> (String, Value) {
        let nonce = random_hex(32);
        lease_send(
            ws,
            json!({"type": "hello", "protocol": LEASE_PROTOCOL, "nonce": nonce}),
        )
        .await;
        let challenge = lease_recv(ws).await;
        assert_eq!(challenge["type"], "challenge", "{challenge}");
        (nonce, challenge)
    }

    /// 讀本機校驗檔、核對 server 證明，再帶 client 證明送出掛載（`extra` 會併進訊息裡）。
    async fn lease_mount(
        ws: &mut LeaseSocket,
        nonce: &str,
        challenge: &Value,
        bundle: &FsPath,
        extra: Value,
    ) -> Value {
        let key = std::fs::read_to_string(challenge["keyFile"].as_str().unwrap()).unwrap();
        let server_nonce = challenge["nonce"].as_str().unwrap();
        assert_eq!(
            challenge["proof"].as_str().unwrap(),
            lease_proof(&key, "server", nonce, server_nonce)
        );
        let mut message = json!({
            "type": "mount",
            "proof": lease_proof(&key, "client", nonce, server_nonce),
            "bundleDir": bundle.to_string_lossy(),
            "clientApiLevel": 1,
            "minCoreLevel": 1,
        });
        if let (Some(target), Some(more)) = (message.as_object_mut(), extra.as_object()) {
            for (k, v) in more {
                target.insert(k.clone(), v.clone());
            }
        }
        lease_send(ws, message).await;
        lease_recv(ws).await
    }

    /// 桌面用戶端隨附的網頁包：`<parent>/web-bundle/app-web/…`。
    fn make_bundle(parent: &FsPath, html: &str, build: &str) -> PathBuf {
        let bundle = parent.join(LEASE_BUNDLE_DIR_NAME);
        std::fs::create_dir_all(bundle.join("app-web")).unwrap();
        std::fs::write(bundle.join("app-web/index.html"), html).unwrap();
        std::fs::write(bundle.join("app-web/flutter_bootstrap.js"), "/* boot */").unwrap();
        std::fs::write(
            bundle.join("app-web/version.json"),
            format!(r#"{{"version":"0.2.0","build_number":"{build}"}}"#),
        )
        .unwrap();
        bundle
    }

    #[tokio::test]
    async fn unmounted_core_serves_503_and_desktop_loopback_lease_mounts_and_reverts_on_close() {
        // 啟動一個模擬字型來源，驗證租約掛載後 /fonts/* 照掛載包的 fonts.txt 代下載，卸載後立即回 404。
        let font_upstream = axum::Router::new().route(
            "/s/notosanssc/v37/a.0.woff2",
            axum::routing::get(|| async { "leased-font-bytes" }),
        );
        let font_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let font_addr = font_listener.local_addr().unwrap();
        let font_task = tokio::spawn(async move {
            let _ = axum::serve(font_listener, font_upstream).await;
        });

        let mut harness = Harness::start().await;
        harness.tasks.push(font_task);
        let state = Arc::clone(&harness.state);
        let data_dir = harness.data_dir();
        // 在 <data_dir>/plugins 與 <data_dir>/themes 放入自訂插件與主題（不建立 plugins/custom 符號連結）。
        let custom_plug = data_dir.join("plugins/my-custom");
        std::fs::create_dir_all(&custom_plug).unwrap();
        std::fs::write(
            custom_plug.join("plugin.json"),
            r#"{"id":"my-custom","name":"自订插件","version":"1.0.0","apiVersion":2,"entry":"main.js"}"#,
        )
        .unwrap();
        std::fs::write(custom_plug.join("main.js"), "/* custom */").unwrap();
        let custom_theme = data_dir.join("themes/my-theme");
        std::fs::create_dir_all(&custom_theme).unwrap();
        std::fs::write(
            custom_theme.join("theme.json"),
            r#"{"id":"my-theme","name":"自订主题"}"#,
        )
        .unwrap();

        state
            .hosted_web
            .set_font_upstream(format!("http://{font_addr}/s/"));
        crate::update::set_hosted_web(Arc::clone(&state.hosted_web));
        let token = harness.token.clone();
        let client = harness.client.clone();
        let base = format!("http://{}", harness.addr);

        // 模擬非迴環來源位址與 Nearby 入口，確認租約接口一律拒絕。
        let router = crate::http::hosted_router(Arc::clone(&state));
        let remote_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let remote_addr = remote_listener.local_addr().unwrap();
        let remote_router = router.clone().layer(axum::Extension(ConnectInfo(Ingress {
            entry: Entry::Main,
            peer: "198.51.100.7:54321".parse().unwrap(),
            local: remote_addr,
        })));
        harness.tasks.push(tokio::spawn(async move {
            let _ = axum::serve(remote_listener, remote_router).await;
        }));
        let nearby_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let nearby_addr = nearby_listener.local_addr().unwrap();
        harness.tasks.push(tokio::spawn(async move {
            let _ = axum::serve(
                TaggedListener::new(nearby_listener, Entry::NearbyTls),
                router.into_make_service_with_connect_info::<Ingress>(),
            )
            .await;
        }));

        // 1. 未掛載時：GET / 與 HEAD / 回 503 + no-store + 會自己重試的提示頁，/fonts/* 回 404，API 與 /healthz 照常。
        let resp = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(resp.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(resp.headers()[header::CACHE_CONTROL], "no-store");
        let html = resp.text().await.unwrap();
        assert!(html.contains("<title>Tap Code Core</title>"), "{html}");
        assert!(html.contains(unmounted_notice()), "{html}");
        assert!(html.contains(unmounted_title()), "{html}");
        assert!(html.contains("method:'HEAD',cache:'no-store'"), "{html}");
        assert!(html.contains("location.reload()"), "{html}");
        assert!(html.contains("http-equiv=\"refresh\""), "{html}");
        if cfg!(target_os = "linux") {
            assert!(html.contains("tap-code update"), "{html}");
        }

        let head_resp = client.head(format!("{base}/")).send().await.unwrap();
        assert_eq!(head_resp.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(head_resp.headers()[header::CACHE_CONTROL], "no-store");

        let font_404 = client
            .get(format!("{base}/fonts/notosanssc/v37/a.0.woff2"))
            .send()
            .await
            .unwrap();
        assert_eq!(font_404.status(), StatusCode::NOT_FOUND);
        let health = client.get(format!("{base}/healthz")).send().await.unwrap();
        assert_eq!(health.status(), StatusCode::OK);

        let info: Value = serde_json::from_slice(
            &client
                .get(format!("{base}/api/v1/info"))
                .bearer_auth(&token)
                .send()
                .await
                .unwrap()
                .bytes()
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(info["webMode"], "hosted");
        assert_eq!(info["capabilities"]["hostedWebLease"], true);
        assert!(info["web"].is_null());

        // 2. 未帶憑據、帶中轉標頭、非迴環 IP、Nearby 入口一律被拒絕。
        let lease_url = format!("{base}/api/v1/system/hosted-web/lease");
        let unauth = client.get(&lease_url).send().await.unwrap();
        assert_eq!(unauth.status(), StatusCode::UNAUTHORIZED);
        let relayed = client
            .get(&lease_url)
            .bearer_auth(&token)
            .header(crate::memory_guard::api::RELAY_HEADER, "1")
            .send()
            .await
            .unwrap();
        assert_eq!(relayed.status(), StatusCode::FORBIDDEN);
        let non_loopback = client
            .get(format!(
                "http://{remote_addr}/api/v1/system/hosted-web/lease"
            ))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(non_loopback.status(), StatusCode::FORBIDDEN);
        let nearby_denied = client
            .get(format!(
                "http://{nearby_addr}/api/v1/system/hosted-web/lease"
            ))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        assert_eq!(nearby_denied.status(), StatusCode::FORBIDDEN);

        // 3. 準備隨附網頁資源包並從本機迴環建立 WebSocket 租約。
        let bundle = make_bundle(
            &harness.root.path().join("desktop"),
            "<html>leased-desktop</html>",
            "901",
        );
        std::fs::create_dir_all(bundle.join("app-web/canvaskit/a1b2c3d4")).unwrap();
        std::fs::create_dir_all(bundle.join("bridge")).unwrap();
        std::fs::create_dir_all(bundle.join("plugins/default/lang-convert")).unwrap();
        std::fs::create_dir_all(bundle.join("themes/default/ink")).unwrap();
        std::fs::write(
            bundle.join("app-web/fonts.txt"),
            "notosanssc/v37/a.0.woff2\n",
        )
        .unwrap();
        std::fs::write(
            bundle.join("app-web/canvaskit/a1b2c3d4/skwasm.wasm"),
            "skwasm-bytes",
        )
        .unwrap();
        std::fs::write(bundle.join("bridge/tap-bridge.js"), "/* leased-bridge */").unwrap();
        std::fs::write(
            bundle.join("plugins/default/lang-convert/plugin.json"),
            r#"{"id":"lang-convert","name":"语言转换","version":"1.0.0","apiVersion":2,"entry":"main.js","preinstalled":true}"#,
        )
        .unwrap();
        std::fs::write(
            bundle.join("plugins/default/lang-convert/main.js"),
            "/* default-plugin */",
        )
        .unwrap();
        std::fs::write(
            bundle.join("themes/default/ink/theme.json"),
            r#"{"id":"ink","name":"水墨"}"#,
        )
        .unwrap();

        let mut ws = harness.open().await;
        let (nonce, challenge) = lease_hello(&mut ws).await;
        // 挑戰帶著本機校驗檔的位置與這台執行內核的 backendId；校驗檔只有自己讀得到。
        let key_file = PathBuf::from(challenge["keyFile"].as_str().unwrap());
        assert_eq!(key_file.file_name().unwrap(), LEASE_KEY_FILE);
        assert_eq!(
            std::fs::canonicalize(key_file.parent().unwrap()).unwrap(),
            std::fs::canonicalize(&data_dir).unwrap()
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&key_file).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        assert_eq!(
            challenge["backendId"].as_str(),
            Some(state.store.backend_id().unwrap().as_str())
        );
        let reply = lease_mount(
            &mut ws,
            &nonce,
            &challenge,
            &bundle,
            json!({"clientVersion": "pre-0.2.0", "clientBuild": "901"}),
        )
        .await;
        assert_eq!(reply["type"], "mounted", "{reply}");
        assert_eq!(reply["active"], true, "{reply}");
        assert!(reply.get("appDir").is_none(), "{reply}");

        // 掛載後：入口頁面回 200 + ETag + no-cache，帶雜湊資源回 immutable，字型、標注腳本、預設與自訂插件／主題皆即時生效。
        let mounted_home = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(mounted_home.status(), StatusCode::OK);
        assert_eq!(mounted_home.headers()[header::CACHE_CONTROL], "no-cache");
        let etag = mounted_home.headers()[header::ETAG]
            .to_str()
            .unwrap()
            .to_string();
        assert_eq!(
            mounted_home.text().await.unwrap(),
            "<html>leased-desktop</html>"
        );
        let not_mod = client
            .get(format!("{base}/"))
            .header(header::IF_NONE_MATCH, &etag)
            .send()
            .await
            .unwrap();
        assert_eq!(not_mod.status(), StatusCode::NOT_MODIFIED);
        let immut = client
            .get(format!("{base}/canvaskit/a1b2c3d4/skwasm.wasm"))
            .send()
            .await
            .unwrap();
        assert_eq!(immut.status(), StatusCode::OK);
        assert_eq!(
            immut.headers()[header::CACHE_CONTROL],
            "public, max-age=31536000, immutable"
        );
        let leased_font = client
            .get(format!("{base}/fonts/notosanssc/v37/a.0.woff2"))
            .send()
            .await
            .unwrap();
        assert_eq!(leased_font.status(), StatusCode::OK);
        assert_eq!(leased_font.text().await.unwrap(), "leased-font-bytes");
        assert_eq!(
            crate::update::annotation_script("tap-bridge.js").as_deref(),
            Some(&b"/* leased-bridge */"[..])
        );

        let list_ids = |path: &'static str, key: &'static str, field: &'static str| {
            let client = client.clone();
            let base = base.clone();
            let token = token.clone();
            async move {
                let bytes = client
                    .get(format!("{base}{path}"))
                    .bearer_auth(&token)
                    .send()
                    .await
                    .unwrap()
                    .bytes()
                    .await
                    .unwrap();
                let value: Value = serde_json::from_slice(&bytes).unwrap();
                value[key]
                    .as_array()
                    .unwrap()
                    .iter()
                    .filter_map(|item| {
                        let id = if field.is_empty() {
                            &item["id"]
                        } else {
                            &item[field]["id"]
                        };
                        id.as_str().map(String::from)
                    })
                    .collect::<Vec<_>>()
            }
        };
        let plugin_ids = list_ids("/api/v1/plugins", "plugins", "manifest").await;
        assert!(
            plugin_ids.contains(&"lang-convert".into()),
            "{plugin_ids:?}"
        );
        assert!(plugin_ids.contains(&"my-custom".into()), "{plugin_ids:?}");
        let theme_ids = list_ids("/api/v1/themes", "themes", "").await;
        assert!(theme_ids.contains(&"ink".into()), "{theme_ids:?}");
        assert!(theme_ids.contains(&"my-theme".into()), "{theme_ids:?}");

        // ping -> pong 心跳。
        lease_send(&mut ws, json!({"type": "ping"})).await;
        assert_eq!(lease_recv(&mut ws).await["type"], "pong");

        // 預設插件與主題已複製一份到資料目錄（背景進行，等它寫完）。
        let defaults_current = data_dir.join(DEFAULTS_DIR).join("current");
        for _ in 0..150 {
            if defaults_current.is_file() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(defaults_current.is_file());

        // 4. 關閉 WebSocket 連線：RAII LeaseDropGuard 立即卸載網頁包並恢復 503。
        drop(ws);
        harness.wait_home(StatusCode::SERVICE_UNAVAILABLE).await;
        let font_after = client
            .get(format!("{base}/fonts/notosanssc/v37/a.0.woff2"))
            .send()
            .await
            .unwrap();
        assert_eq!(font_after.status(), StatusCode::NOT_FOUND);

        // 5. 桌面用戶端關掉後，預設插件與主題仍由資料目錄裡的那一份提供（原生 App 不會失去它們）。
        let plugin_ids = list_ids("/api/v1/plugins", "plugins", "manifest").await;
        assert!(
            plugin_ids.contains(&"lang-convert".into()),
            "{plugin_ids:?}"
        );
        assert!(plugin_ids.contains(&"my-custom".into()), "{plugin_ids:?}");
        let theme_ids = list_ids("/api/v1/themes", "themes", "").await;
        assert!(theme_ids.contains(&"ink".into()), "{theme_ids:?}");
        // 執行內核重新啟動後仍找得到上次保存的那一份。
        let reopened = HostedWeb::unmounted(&data_dir);
        assert!(reopened
            .persisted_default_dir("plugins")
            .is_some_and(|dir| dir.join("lang-convert/plugin.json").is_file()));
        assert!(reopened
            .persisted_default_dir("themes")
            .is_some_and(|dir| dir.join("ink/theme.json").is_file()));
    }

    /// 兩個桌面用戶端同時掛上、各自保存一份預設插件與主題：保存一次只跑一個，最後 current 指向的那一份一定完整留著，
    /// 舊的那一份已刪掉。
    #[test]
    fn concurrent_default_copies_keep_the_current_one() {
        let dir = tempfile::tempdir().unwrap();
        let hosted = HostedWeb::unmounted(dir.path());
        let bundles: Vec<_> = (0..2u64)
            .map(|i| {
                let root = make_bundle(
                    &dir.path().join(format!("client-{i}")),
                    "<html></html>",
                    &format!("{}", 100 + i),
                );
                let plugin = root.join(format!("plugins/default/p{i}"));
                std::fs::create_dir_all(&plugin).unwrap();
                std::fs::write(plugin.join("plugin.json"), "{}").unwrap();
                let theme = root.join(format!("themes/default/t{i}"));
                std::fs::create_dir_all(&theme).unwrap();
                std::fs::write(theme.join("theme.json"), "{}").unwrap();
                ActiveWebBundle::from_desktop_lease(
                    i + 1,
                    &root.to_string_lossy(),
                    &LeaseClient {
                        client_api_level: Some(1),
                        min_core_level: Some(1),
                        ..Default::default()
                    },
                )
                .unwrap()
            })
            .collect();
        for _ in 0..5 {
            std::thread::scope(|scope| {
                for bundle in &bundles {
                    let hosted = &hosted;
                    scope.spawn(move || hosted.persist_defaults(bundle));
                }
            });
            let plugins = hosted.persisted_default_dir("plugins").unwrap();
            let themes = hosted.persisted_default_dir("themes").unwrap();
            assert!(plugins
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .join(".complete")
                .is_file());
            assert!(themes.is_dir());
            let current =
                std::fs::read_to_string(dir.path().join(DEFAULTS_DIR).join("current")).unwrap();
            assert!(plugins.starts_with(dir.path().join(DEFAULTS_DIR).join(current.trim())));
            let kept: Vec<_> = std::fs::read_dir(dir.path().join(DEFAULTS_DIR))
                .unwrap()
                .flatten()
                .filter(|e| e.file_type().is_ok_and(|k| k.is_dir()))
                .collect();
            assert_eq!(kept.len(), 1, "{kept:?}");
        }
    }

    /// 經同機代理（tailscale serve、Nginx、Caddy）轉進來的請求，或拿不出本機校驗的連線，一律掛不上。
    #[tokio::test]
    async fn proxied_or_unproven_lease_requests_never_mount() {
        let harness = Harness::start().await;
        let lease_url = format!("http://{}/api/v1/system/hosted-web/lease", harness.addr);
        for (name, value) in [
            ("x-forwarded-for", "100.64.0.9"),
            ("forwarded", "for=100.64.0.9"),
            ("x-forwarded-host", "tap.example.ts.net"),
            ("x-real-ip", "100.64.0.9"),
            ("tailscale-user-login", "someone@example.com"),
            ("via", "1.1 caddy"),
        ] {
            let denied = harness
                .client
                .get(&lease_url)
                .bearer_auth(&harness.token)
                .header(name, value)
                .header("connection", "upgrade")
                .header("upgrade", "websocket")
                .header("sec-websocket-version", "13")
                .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
                .send()
                .await
                .unwrap();
            assert_eq!(denied.status(), StatusCode::FORBIDDEN, "{name}");
        }
        let bundle = make_bundle(harness.root.path(), "<html>forged</html>", "1");

        // 舊版協定：不做本機校驗就送網頁包位置 → 拒絕，首頁仍是 503。
        let mut ws = harness.open().await;
        lease_send(
            &mut ws,
            json!({"type": "mount", "bundleDir": bundle.to_string_lossy()}),
        )
        .await;
        let reply = lease_recv(&mut ws).await;
        assert_eq!(reply["type"], "error");
        assert_eq!(reply["code"], "local_proof_required");
        assert_eq!(harness.home().await.0, StatusCode::SERVICE_UNAVAILABLE);
        drop(ws);

        // 遠端只拿得到接口憑據、讀不到校驗檔：證明不對 → 拒絕並關閉連線。
        let mut ws = harness.open().await;
        let (_, _) = lease_hello(&mut ws).await;
        lease_send(
            &mut ws,
            json!({"type": "mount", "proof": "0".repeat(64), "bundleDir": bundle.to_string_lossy()}),
        )
        .await;
        let reply = lease_recv(&mut ws).await;
        assert_eq!(reply["code"], "local_proof_failed", "{reply}");
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .unwrap(),
            None | Some(Ok(WsMessage::Close(_))) | Some(Err(_))
        ));
        assert_eq!(harness.home().await.0, StatusCode::SERVICE_UNAVAILABLE);

        // 拿另一次握手的證明重送也不行（證明綁著兩邊的亂數）。
        let mut first = harness.open().await;
        let (nonce, challenge) = lease_hello(&mut first).await;
        let key = std::fs::read_to_string(challenge["keyFile"].as_str().unwrap()).unwrap();
        let stale = lease_proof(&key, "client", &nonce, challenge["nonce"].as_str().unwrap());
        let mut second = harness.open().await;
        let _ = lease_hello(&mut second).await;
        lease_send(
            &mut second,
            json!({"type": "mount", "proof": stale, "bundleDir": bundle.to_string_lossy()}),
        )
        .await;
        assert_eq!(lease_recv(&mut second).await["code"], "local_proof_failed");
        // server 證明不能拿來當 client 證明。
        let server_proof = challenge["proof"].as_str().unwrap().to_string();
        lease_send(
            &mut first,
            json!({"type": "mount", "proof": server_proof, "bundleDir": bundle.to_string_lossy()}),
        )
        .await;
        assert_eq!(lease_recv(&mut first).await["code"], "local_proof_failed");
        assert_eq!(harness.home().await.0, StatusCode::SERVICE_UNAVAILABLE);
    }

    /// 通過本機校驗後，網頁包也必須是桌面用戶端隨附的那種；錯誤訊息不透露路徑是否存在。
    #[tokio::test]
    async fn lease_rejects_arbitrary_directories_and_incompatible_bundles() {
        let harness = Harness::start().await;
        let root = harness.root.path();
        let try_mount = |bundle: PathBuf, extra: Value| {
            let harness = &harness;
            async move {
                let mut ws = harness.open().await;
                let (nonce, challenge) = lease_hello(&mut ws).await;
                lease_mount(&mut ws, &nonce, &challenge, &bundle, extra).await
            }
        };

        // 任意目錄（就算看起來像網頁）、不存在的路徑、相對路徑：同一個代碼、同一句話。
        let plain = root.join("srv/site");
        std::fs::create_dir_all(&plain).unwrap();
        std::fs::write(plain.join("index.html"), "<html>secret</html>").unwrap();
        std::fs::write(plain.join("flutter_bootstrap.js"), "").unwrap();
        let mut messages = Vec::new();
        for (bundle, extra) in [
            (plain.clone(), json!({})),
            (root.join("missing/web-bundle"), json!({})),
            (PathBuf::from("web-bundle"), json!({})),
        ] {
            let reply = try_mount(bundle, extra).await;
            assert_eq!(reply["code"], "bundle_invalid", "{reply}");
            messages.push(reply["message"].clone());
        }
        assert!(
            messages.windows(2).all(|pair| pair[0] == pair[1]),
            "{messages:?}"
        );

        // 網頁包裡有符號連結（可能指到包外）→ 拒絕。
        #[cfg(unix)]
        {
            let linked = make_bundle(&root.join("linked"), "<html>x</html>", "1");
            std::os::unix::fs::symlink("/etc", linked.join("app-web/etc")).unwrap();
            let reply = try_mount(linked, json!({})).await;
            assert_eq!(reply["code"], "bundle_invalid", "{reply}");
        }

        // 網頁包要求更新的執行內核（web-release.json 的 minCoreLevel）→ 拒絕；用戶端附上的等級也照樣檢查。
        let newer = make_bundle(&root.join("newer"), "<html>x</html>", "1");
        std::fs::write(
            newer.join("web-release.json"),
            r#"{"version":"pre-9.0.0","build":"9","clientApiLevel":1,"minCoreLevel":99}"#,
        )
        .unwrap();
        let reply = try_mount(newer, json!({})).await;
        assert_eq!(reply["code"], "bundle_incompatible", "{reply}");
        let local_build = make_bundle(&root.join("local"), "<html>x</html>", "1");
        let reply = try_mount(local_build.clone(), json!({"minCoreLevel": 99})).await;
        assert_eq!(reply["code"], "bundle_incompatible", "{reply}");
        let reply = try_mount(
            local_build,
            json!({"minCoreLevel": null, "clientApiLevel": null}),
        )
        .await;
        assert_eq!(reply["code"], "bundle_invalid", "{reply}");
        assert_eq!(harness.home().await.0, StatusCode::SERVICE_UNAVAILABLE);
    }

    /// 兩條租約同時在：建置號較新的提供，關掉一條就換回另一條；一樣新時取先掛上的，後來的只登記。
    #[tokio::test]
    async fn concurrent_leases_fall_back_to_the_remaining_one() {
        let harness = Harness::start().await;
        let root = harness.root.path();
        let older = make_bundle(&root.join("older"), "<html>older</html>", "900");
        let newer = make_bundle(&root.join("newer"), "<html>newer</html>", "901");

        let (ws_old, reply) = harness.lease(&older).await;
        assert_eq!(reply["active"], true);
        let (ws_new, reply) = harness.lease(&newer).await;
        assert_eq!(reply["active"], true, "建置号较新的优先");
        assert_eq!(harness.home().await.1, "<html>newer</html>");
        drop(ws_new);
        let mut body = String::new();
        for _ in 0..150 {
            body = harness.home().await.1;
            if body == "<html>older</html>" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(body, "<html>older</html>", "关掉较新的那条后换回仍在的租约");
        drop(ws_old);
        harness.wait_home(StatusCode::SERVICE_UNAVAILABLE).await;

        // 一樣新：先掛上的提供；它關掉後，後掛上的那條收到 state 通知並接手。
        let first_dir = make_bundle(&root.join("first"), "<html>first</html>", "900");
        let second_dir = make_bundle(&root.join("second"), "<html>second</html>", "900");
        let (first, reply) = harness.lease(&first_dir).await;
        assert_eq!(reply["active"], true);
        let (mut second, reply) = harness.lease(&second_dir).await;
        assert_eq!(reply["active"], false);
        assert_eq!(harness.home().await.1, "<html>first</html>");
        drop(first);
        let state = lease_recv(&mut second).await;
        assert_eq!(state, json!({"type": "state", "active": true}));
        assert_eq!(harness.home().await.1, "<html>second</html>");
        lease_send(&mut second, json!({"type": "unmount"})).await;
        assert_eq!(lease_recv(&mut second).await["type"], "unmounted");
        harness.wait_home(StatusCode::SERVICE_UNAVAILABLE).await;
    }

    /// 明確指定的 `--app-dir` 與 Linux 獨立網頁端優先於租約；租約在時磁碟換新版照樣生效，磁碟來源不見了才由租約接手。
    #[tokio::test]
    async fn disk_sources_win_over_desktop_leases() {
        let harness = Harness::start().await;
        let root = harness.root.path();
        let explicit = root.join("explicit");
        std::fs::create_dir_all(&explicit).unwrap();
        std::fs::write(explicit.join("index.html"), "<html>explicit</html>").unwrap();
        harness.state.hosted_web.mount_explicit(explicit);
        let bundle = make_bundle(&root.join("desktop"), "<html>desktop</html>", "901");
        let (_ws, reply) = harness.lease(&bundle).await;
        assert_eq!(reply["type"], "mounted", "{reply}");
        assert_eq!(reply["active"], false, "{reply}");
        assert_eq!(harness.home().await.1, "<html>explicit</html>");
        assert_eq!(harness.state.hosted_web.web_mode(false), "static");

        // Linux 獨立網頁端：租約掛著時安裝網頁端 → 換成網頁端；網頁端被移走 → 租約接手。
        let data = root.join("disk-data");
        let app_root = root.join("app-root");
        std::fs::create_dir_all(&app_root).unwrap();
        let hosted = HostedWeb::open(&data, None, None, None, Some(&app_root));
        assert!(hosted.active().is_none());
        let mounted = hosted
            .mount_desktop_lease(
                7,
                &bundle.to_string_lossy(),
                &LeaseClient {
                    client_api_level: Some(1),
                    min_core_level: Some(1),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(mounted.active);
        let web_client = app_root.join("web-client/current/app-web");
        std::fs::create_dir_all(&web_client).unwrap();
        std::fs::write(web_client.join("index.html"), "<html>standalone</html>").unwrap();
        let reloaded = hosted.reload().unwrap();
        assert_eq!(reloaded.source, WebBundleSource::LinuxWebClient);
        assert!(!hosted.lease_is_active(7));
        std::fs::remove_dir_all(app_root.join("web-client")).unwrap();
        hosted.reload_if_disk_changed();
        assert!(hosted.lease_is_active(7));
        hosted.release_lease(7);
        assert!(hosted.active().is_none());
    }

    /// 快取中介層選定的資源包會跟著請求走到靜態檔 fallback，切換的瞬間 ETag 與內容不會分屬兩份。
    #[tokio::test]
    async fn fallback_serves_the_bundle_pinned_by_the_cache_layer() {
        let dir = tempfile::tempdir().unwrap();
        let app_a = dir.path().join("a");
        std::fs::create_dir_all(&app_a).unwrap();
        std::fs::write(app_a.join("index.html"), "<html>a</html>").unwrap();
        let hosted = HostedWeb::unmounted(dir.path());
        let mut request = Request::builder().uri("/").body(Body::empty()).unwrap();
        request.extensions_mut().insert(PinnedBundle(Some(Arc::new(
            ActiveWebBundle::from_explicit_app_dir(app_a),
        ))));
        let response = serve_hosted_fallback(&hosted, request).await;
        assert_eq!(response.status(), StatusCode::OK);
        let body = axum::body::to_bytes(response.into_body(), 1024)
            .await
            .unwrap();
        assert_eq!(&body[..], b"<html>a</html>");
        // 選定的是「未掛載」時，即使之後掛上了也照那一刻回 503。
        let explicit = dir.path().join("b");
        std::fs::create_dir_all(&explicit).unwrap();
        std::fs::write(explicit.join("index.html"), "<html>b</html>").unwrap();
        hosted.mount_explicit(explicit);
        let mut request = Request::builder().uri("/").body(Body::empty()).unwrap();
        request.extensions_mut().insert(PinnedBundle(None));
        let response = serve_hosted_fallback(&hosted, request).await;
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
    }

    /// 用戶端掛著不回應（半開的連線）：執行內核在閒置時限後卸下；持續回應 Ping 的不會被卸下。
    #[tokio::test]
    async fn silent_leases_are_released_after_the_idle_timeout() {
        let harness = Harness::start().await;
        harness.state.hosted_web.set_lease_timing(LeaseTiming {
            handshake: Duration::from_secs(5),
            ping: Duration::from_millis(50),
            idle: Duration::from_millis(300),
        });
        let bundle = make_bundle(harness.root.path(), "<html>alive</html>", "1");
        let (mut ws, reply) = harness.lease(&bundle).await;
        assert_eq!(reply["active"], true);
        // 一直讀（tungstenite 讀到 Ping 會自動回 Pong）：超過閒置時限的三倍仍掛著。
        let _ = tokio::time::timeout(Duration::from_millis(900), async {
            while let Some(Ok(_)) = ws.next().await {}
        })
        .await;
        assert_eq!(harness.home().await.1, "<html>alive</html>");
        // 不再讀也不回應：閒置時限過後卸下。
        tokio::time::sleep(Duration::from_millis(600)).await;
        assert_eq!(harness.home().await.0, StatusCode::SERVICE_UNAVAILABLE);
        drop(ws);
    }
}
