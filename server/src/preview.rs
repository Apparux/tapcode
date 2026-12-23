//! 檔案預覽：以有時效的能力網址（capability URL）讓 `<img>`、`<iframe>` 載入會話專案裡的檔案。
//!
//! - 建立：`POST /api/v1/sessions/{id}/preview`（需要 bearer token），body 為 `{"path": …}`，
//!   路徑可為絕對路徑、`~/` 開頭，或相對於會話的專案目錄。回傳
//!   `/api/v1/preview/<nonce>/<編碼後的檔名>`；nonce 是 128 位元的隨機值，30 分鐘後失效。
//! - 讀取：`GET /api/v1/preview/<nonce>/<路徑>` 不需要 token（`<img>`、`<iframe>` 帶不了標頭），
//!   只憑 nonce。HTML 與 Markdown 可以再讀同一目錄下的相對資源（限網頁常用類型、不含點開頭的
//!   檔案或目錄；放在根目錄、第一層目錄或家目錄時除外）；其他檔案只開放它自己。
//! - 下載：建立時帶 `"download": true`（預覽的「下载」），網址只送檔案本身的原始位元組（不加標注腳本、
//!   不開放相對資源），回應帶 `Content-Disposition: attachment`；沒有預覽的大小上限，一律串流送出。
//!
//! 前端把 token 存在同源的 localStorage，預覽內容絕不能以前端的來源執行：每個讀取回應
//! （包括錯誤）都帶 `Content-Security-Policy: sandbox …`（沒有 allow-same-origin），
//! 即使使用者直接開啟網址，頁面也只在不透明來源（opaque origin）裡執行，讀不到 token。
//! 刻意不送 CORS 標頭：沙盒頁面的 `Origin` 是 `null`，任何網站的沙盒 iframe 也是 `null`，
//! 開放它等於讓任何網頁都能讀取外流的預覽網址。

use crate::storage::Store;
use axum::{
    body::{Body, Bytes},
    extract::{
        rejection::{JsonRejection, PathRejection},
        Path as UrlPath, State,
    },
    http::{header, HeaderValue, StatusCode},
    middleware,
    response::{IntoResponse, Response},
    routing::get,
    Json, Router,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::HashMap,
    fs::File,
    io::{self, Read},
    path::{Component, Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::io::AsyncReadExt;
use uuid::Uuid;

/// 單一檔案的大小上限（建立預覽與讀取相對資源都適用）。
pub const MAX_SIZE: u64 = 20 * 1024 * 1024;
/// 預覽網址的有效時間。
pub const TTL: Duration = Duration::from_secs(30 * 60);
/// 同時保留的預覽網址上限；超過時淘汰最早到期的那個。
pub const CAPACITY: usize = 256;
/// 預覽網址的路徑前綴：`router()` 合併在 `/api/v1` 之下。
pub const URL_PREFIX: &str = "/api/v1/preview";
/// 每個讀取回應都帶的 CSP。刻意不給 allow-same-origin：頁面落在不透明來源。
pub const CSP: &str = "sandbox allow-scripts allow-forms allow-popups allow-modals";
/// 開了標注的網頁從這裡載入標注腳本（相對於網頁自己，見 [`serve`]）。
pub const BRIDGE_PATH: &str = "__tap/bridge.js";
/// 插在標注腳本前面、一載入就記報錯的記錄腳本（見 devproxy.rs 的 `inject_script`）。
pub const EARLY_PATH: &str = "__tap/early.js";
/// 開了標注的網頁最多讀這麼多來加標注腳本（再大的照原樣送，不能標注）。
const PAGE_LIMIT: u64 = 8 * 1024 * 1024;

const TEXT_PLAIN: &str = "text/plain; charset=utf-8";
const BINARY: &str = "application/octet-stream";
const CHUNK: usize = 64 * 1024;
const SNIFF: usize = 8 * 1024;
const MAX_PATH: usize = 4096;

/// 前端依此選擇呈現方式。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Image,
    Html,
    Pdf,
    Text,
    Other,
}

/// `POST …/preview` 的回應。
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Preview {
    /// 同源的相對網址，不含 token。
    pub url: String,
    pub kind: Kind,
    pub name: String,
    pub size: u64,
    pub mime: String,
    /// 網址失效的時間（Unix 毫秒）。
    pub expires_at: u64,
}

#[derive(Deserialize)]
pub struct CreateRequest {
    pub path: String,
    /// 連結所在的那一行紀錄（Claude 是 uuid，Codex 是 `@位置`）：相對路徑先照 CLI 寫下
    /// 那一行時的工作目錄找（CLI 可能 cd 到了子目錄或 worktree）。
    #[serde(default)]
    pub uuid: Option<String>,
    /// 寫下連結時 CLI 的工作目錄（紀錄的事件帶著）：有它就不必再從紀錄裡找。
    #[serde(default)]
    pub cwd: Option<String>,
    /// 標注這個網頁（「标注」）：網頁多載入標注腳本，只跟打開它的 Tap-Code 頁面（請求的 Origin）說話。
    #[serde(default)]
    pub bridge: bool,
    /// 下載原檔（預覽的「下载」）：網址只送這個檔案本身、當成附件，不限大小（見 [`Previews::create_download`]）。
    /// 舊的後端不認得這個欄位，照一般的預覽建立（20 MB 以內的檔案一樣下載得到原檔）。
    #[serde(default)]
    pub download: bool,
}

impl CreateRequest {
    /// 相對路徑的基準：前端帶來的工作目錄（絕對路徑），沒有時照紀錄行的 uuid 去找（大的紀錄檔要讀一陣子）。
    pub(crate) fn base(&self, at: impl FnOnce(&str) -> Option<PathBuf>) -> Option<PathBuf> {
        self.cwd
            .as_deref()
            .map(Path::new)
            .filter(|cwd| cwd.is_absolute())
            .map(Path::to_path_buf)
            .or_else(|| self.uuid.as_deref().and_then(at))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// 會話不存在。
    Session,
    /// 會話所屬的專案已不存在，相對路徑無從解析。
    Project,
    /// 預覽網址不存在或已過期。
    Expired,
    /// 檔案不存在，或不在這個預覽網址開放的範圍內。
    Missing,
    /// 路徑格式不合法：空白、`..`、絕對路徑、點開頭的名稱等。
    Path,
    /// 不是一般檔案（目錄、裝置、具名管線）。
    NotFile,
    /// 超過大小上限。
    TooLarge,
    /// 沒有讀取權限。
    Denied,
    /// 檔名不是 UTF-8，無法放進網址。
    Name,
    /// 其他讀取錯誤。
    Io,
}

impl Error {
    fn from_io(error: &io::Error) -> Self {
        match error.kind() {
            io::ErrorKind::NotFound | io::ErrorKind::NotADirectory => Self::Missing,
            io::ErrorKind::PermissionDenied => Self::Denied,
            _ => Self::Io,
        }
    }

    pub fn status(self) -> StatusCode {
        match self {
            Self::Session | Self::Project | Self::Expired | Self::Missing => StatusCode::NOT_FOUND,
            Self::Path | Self::NotFile | Self::Name => StatusCode::BAD_REQUEST,
            Self::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
            Self::Denied => StatusCode::FORBIDDEN,
            Self::Io => StatusCode::INTERNAL_SERVER_ERROR,
        }
    }

    pub fn message(self) -> &'static str {
        match self {
            Self::Session => "会话不存在",
            Self::Project => "会话所属的项目不存在，请改用绝对路径",
            Self::Expired => "预览链接不存在或已过期，请重新打开预览",
            Self::Missing => "文件不存在",
            Self::Path => "文件路径无效",
            Self::NotFile => "只能预览文件，不能预览文件夹或设备",
            Self::TooLarge => "文件超过 20 MB，无法预览",
            Self::Denied => "没有权限读取这个文件",
            Self::Name => "文件名含有无法识别的字符，无法预览",
            Self::Io => "读取文件失败",
        }
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.message())
    }
}

impl std::error::Error for Error {}

/// 已開啟、可以送出的檔案。
pub struct Opened {
    pub file: File,
    pub mime: &'static str,
    pub len: u64,
    /// 開了標注的網頁本身（不是它的相對資源）：送出前加上標注腳本，只跟這個來源說話。
    pub bridge: Option<String>,
    /// 下載的檔名：有的話回應帶 `Content-Disposition: attachment`（見 [`attachment`]）。
    pub attachment: Option<String>,
}

#[derive(Clone)]
struct Entry {
    /// 已 canonicalize 的上層目錄。
    root: PathBuf,
    /// 已 canonicalize 的預覽檔案。
    file: PathBuf,
    name: String,
    mime: &'static str,
    /// 是否開放同一目錄下的相對資源（HTML、Markdown）。
    tree: bool,
    /// 開了標注的網頁：打開它的 Tap-Code 頁面的來源（標注腳本只跟它說話）。
    bridge: Option<String>,
    /// 下載用的網址：只送檔案本身、當成附件，不限大小。
    download: bool,
    expires: Instant,
}

/// 預覽網址的記憶體登記表；放進 `AppState`。
pub struct Previews {
    entries: Mutex<HashMap<String, Entry>>,
    ttl: Duration,
    capacity: usize,
}

impl Default for Previews {
    fn default() -> Self {
        Self::new(TTL, CAPACITY)
    }
}

impl Previews {
    pub fn new(ttl: Duration, capacity: usize) -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            ttl,
            capacity: capacity.max(1),
        }
    }

    /// 為一個檔案建立預覽網址。路徑由呼叫端解析好（見 [`locate`]）；這裡解開符號連結，
    /// 確認是不超過上限、可以讀取的一般檔案。
    pub fn create(&self, path: &Path) -> Result<Preview, Error> {
        self.create_with(path, None)
    }

    /// 同上；`bridge` 是打開它的 Tap-Code 頁面的來源時，網頁（只有網頁）開標注。
    pub fn create_with(&self, path: &Path, bridge: Option<String>) -> Result<Preview, Error> {
        self.register(path, bridge, false)
    }

    /// 下載原檔的網址（預覽的「下载」）：範圍與預覽相同（同一個 [`locate`] 找到的檔案），但只送檔案本身的原始位元組、
    /// 當成附件（不加標注腳本、不開放相對資源）。沒有預覽的 20 MB 上限：一律串流送出，不整份讀進記憶體。
    pub fn create_download(&self, path: &Path) -> Result<Preview, Error> {
        self.register(path, None, true)
    }

    fn register(
        &self,
        path: &Path,
        bridge: Option<String>,
        download: bool,
    ) -> Result<Preview, Error> {
        let file = canonical(path)?;
        // 先用 stat 判斷：開啟具名管線會一直等到有人寫入。
        let metadata = std::fs::metadata(&file).map_err(|error| Error::from_io(&error))?;
        if !metadata.is_file() {
            return Err(Error::NotFile);
        }
        if !download && metadata.len() > MAX_SIZE {
            return Err(Error::TooLarge);
        }
        let mut handle = File::open(&file).map_err(|error| Error::from_io(&error))?;
        let name = file
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or(Error::Name)?
            .to_owned();
        let root = file.parent().ok_or(Error::NotFile)?.to_path_buf();
        let mut kind = kind_of(&name);
        // 不認得的副檔名（含 LICENSE、Makefile 以外的無副檔名檔案）讀開頭判斷是不是文字。
        if kind == Kind::Other && looks_like_text(&mut handle) {
            kind = Kind::Text;
        }
        let mime = web_mime(&name).unwrap_or(if kind == Kind::Text {
            TEXT_PLAIN
        } else {
            BINARY
        });
        let tree = !download && (kind == Kind::Html || is_markdown(&name)) && !broad(&root);
        let nonce = nonce();
        let now = Instant::now();
        {
            let mut entries = self.entries.lock().unwrap();
            entries.retain(|_, entry| entry.expires > now);
            while entries.len() >= self.capacity {
                let Some(oldest) = entries
                    .iter()
                    .min_by_key(|(_, entry)| entry.expires)
                    .map(|(nonce, _)| nonce.clone())
                else {
                    break;
                };
                entries.remove(&oldest);
            }
            entries.insert(
                nonce.clone(),
                Entry {
                    root,
                    file,
                    name: name.clone(),
                    mime,
                    tree,
                    bridge: bridge.filter(|_| !download && kind == Kind::Html),
                    download,
                    expires: now + self.ttl,
                },
            );
        }
        Ok(Preview {
            url: format!("{URL_PREFIX}/{nonce}/{}", encode_segment(&name)),
            kind,
            name,
            size: metadata.len(),
            mime: mime.into(),
            expires_at: crate::storage::now()
                .saturating_add(u64::try_from(self.ttl.as_millis()).unwrap_or(u64::MAX)),
        })
    }

    /// 依 nonce 與網址中 nonce 之後的路徑（已解碼）找出要送出的檔案。
    pub fn open(&self, nonce: &str, path: &str) -> Result<Opened, Error> {
        let entry = self.entry(nonce).ok_or(Error::Expired)?;
        let root = path == entry.name;
        let (target, mime) = if root {
            // 建立之後若被換成指向別處的符號連結，就不再提供。
            let target = canonical(&entry.root.join(&entry.name))?;
            if target != entry.file {
                return Err(Error::Missing);
            }
            (target, entry.mime)
        } else {
            if !entry.tree {
                return Err(Error::Missing);
            }
            let relative = relative_path(path).ok_or(Error::Path)?;
            let target = canonical(&entry.root.join(relative))?;
            // canonicalize 已解開符號連結：結果必須仍在目錄內，也不能是點開頭的檔案或目錄。
            let inside = target
                .strip_prefix(&entry.root)
                .map_err(|_| Error::Missing)?;
            if inside.as_os_str().is_empty() || hidden(inside) {
                return Err(Error::Missing);
            }
            // 相對資源只開放網頁常用類型，私鑰、資料庫、原始碼等不在此列。
            let mime = target
                .file_name()
                .and_then(|name| name.to_str())
                .and_then(web_mime)
                .ok_or(Error::Missing)?;
            (target, mime)
        };
        let metadata = std::fs::metadata(&target).map_err(|error| Error::from_io(&error))?;
        if !metadata.is_file() {
            return Err(Error::NotFile);
        }
        // 下載不限大小（串流送出）；預覽與它的相對資源照上限。
        let limit = if entry.download { u64::MAX } else { MAX_SIZE };
        if metadata.len() > limit {
            return Err(Error::TooLarge);
        }
        let file = File::open(&target).map_err(|error| Error::from_io(&error))?;
        let len = file
            .metadata()
            .map_err(|error| Error::from_io(&error))?
            .len()
            .min(limit);
        Ok(Opened {
            file,
            mime,
            len,
            bridge: entry.bridge.clone().filter(|_| root),
            attachment: entry.download.then(|| entry.name.clone()),
        })
    }

    /// 這個預覽開了標注（標注腳本要給它）。
    pub fn bridged(&self, nonce: &str) -> bool {
        self.entry(nonce)
            .is_some_and(|entry| entry.bridge.is_some())
    }

    /// 取出仍有效的登記；順便清掉過期的。
    fn entry(&self, nonce: &str) -> Option<Entry> {
        if !valid_nonce(nonce) {
            return None;
        }
        let now = Instant::now();
        let mut entries = self.entries.lock().unwrap();
        entries.retain(|_, entry| entry.expires > now);
        entries.get(nonce).cloned()
    }
}

/// 預覽路由需要的後端狀態；`AppState` 實作它。
pub trait Host: Send + Sync + 'static {
    fn store(&self) -> &Store;
    fn previews(&self) -> &Previews;
    /// 紀錄行 `uuid` 寫下時 CLI 的工作目錄；不知道時是 None。
    fn cwd_of(&self, _session: &str, _uuid: &str) -> Option<PathBuf> {
        None
    }
    /// 這個會話裡 CLI 待過的工作目錄（最近的在前）：不知道連結出自哪一行時，最後才試。
    fn cwds_of(&self, _session: &str) -> Vec<PathBuf> {
        Vec::new()
    }
}

/// 公開的讀取路由 `GET /preview/{nonce}/{*path}`：合併到 `/api/v1` 之下、`protected` 的
/// 驗證 route_layer 之外（`<img>`、`<iframe>` 帶不了 bearer token）。
pub fn router<H: Host>() -> Router<Arc<H>> {
    Router::new()
        .route("/preview/{nonce}/{*path}", get(serve::<H>))
        // 405 等由框架產生的回應也要帶上沙盒標頭。
        .route_layer(middleware::map_response(harden_response))
}

/// `POST /sessions/{id}/preview`：必須掛在 `protected` 之內（需要 bearer token）。
pub async fn create<H: Host>(
    State(host): State<Arc<H>>,
    UrlPath(id): UrlPath<String>,
    headers: axum::http::HeaderMap,
    body: Result<Json<CreateRequest>, JsonRejection>,
) -> Response {
    let Ok(Json(request)) = body else {
        return failure(StatusCode::BAD_REQUEST, "请求格式无效");
    };
    // 標注：標注腳本只跟打開它的那個 Tap-Code 頁面說話（看不出來源時不開；經「服务器」轉過來的照轉過來的
    // 頁面來源，見 devproxy.rs 的 opener_of）。
    let bridge = request
        .bridge
        .then(|| crate::devproxy::opener_of(&headers))
        .flatten();
    let created = tokio::task::spawn_blocking(move || {
        let base = request.base(|uuid| host.cwd_of(&id, uuid));
        let path = locate(host.store(), &id, &request.path, base.as_deref(), || {
            host.cwds_of(&id)
        })?;
        if request.download {
            host.previews().create_download(&path)
        } else {
            host.previews().create_with(&path, bridge)
        }
    })
    .await;
    let mut response = match created {
        Ok(Ok(preview)) => Json(preview).into_response(),
        Ok(Err(error)) => failure(error.status(), error.message()),
        Err(_) => failure(StatusCode::INTERNAL_SERVER_ERROR, Error::Io.message()),
    };
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    response
}

/// `POST /sessions/{id}/locate`：回覆裡的檔案連結實際指到哪裡（絕對路徑），規則同 `locate`。
/// 前端先換成絕對路徑再打開預覽與「文件」面板，相對路徑才不會對錯目錄。
pub async fn resolve<H: Host>(
    State(host): State<Arc<H>>,
    UrlPath(id): UrlPath<String>,
    body: Result<Json<CreateRequest>, JsonRejection>,
) -> Response {
    let Ok(Json(request)) = body else {
        return failure(StatusCode::BAD_REQUEST, "请求格式无效");
    };
    let found = tokio::task::spawn_blocking(move || {
        let base = request.base(|uuid| host.cwd_of(&id, uuid));
        locate(host.store(), &id, &request.path, base.as_deref(), || {
            host.cwds_of(&id)
        })
    })
    .await;
    match found {
        // 存在的檔案換成正規的路徑（`web/../docs/a.md` 寫成 `docs/a.md`），面板上比較好讀。
        Ok(Ok(path)) => {
            let path = path.canonicalize().unwrap_or(path);
            Json(json!({ "path": path.to_string_lossy() })).into_response()
        }
        Ok(Err(error)) => failure(error.status(), error.message()),
        Err(_) => failure(StatusCode::INTERNAL_SERVER_ERROR, Error::Io.message()),
    }
}

/// 讀取預覽檔案；所有回應（包括錯誤）都帶沙盒標頭。
pub async fn serve<H: Host>(
    State(host): State<Arc<H>>,
    params: Result<UrlPath<(String, String)>, PathRejection>,
) -> Response {
    let Ok(UrlPath((nonce, path))) = params else {
        return harden(plain(Error::Path));
    };
    // 開了標注的網頁載入標注腳本與它前面的記錄腳本（只給開了標注的預覽）。
    if let Some(file) = path
        .strip_prefix("__tap/")
        .and_then(crate::devproxy::bridge_file)
    {
        return harden(crate::devproxy::bridge_script(
            file,
            host.previews().bridged(&nonce),
        ));
    }
    let opened = tokio::task::spawn_blocking(move || {
        let opened = host.previews().open(&nonce, &path)?;
        Ok::<_, Error>(match opened.bridge.clone() {
            Some(parent) if opened.len <= PAGE_LIMIT => Served::Page(with_bridge(opened, &parent)?),
            _ => Served::File(opened),
        })
    })
    .await;
    harden(match opened {
        Ok(Ok(Served::File(opened))) => stream(opened),
        Ok(Ok(Served::Page(page))) => page,
        Ok(Err(error)) => plain(error),
        Err(_) => plain(Error::Io),
    })
}

enum Served {
    File(Opened),
    Page(Response),
}

/// 開了標注的網頁：整份讀進來，在 `<head>` 最前面加上記錄腳本與標注腳本（相對於網頁自己的 `__tap/early.js`、
/// `__tap/bridge.js`）。
fn with_bridge(mut opened: Opened, parent: &str) -> Result<Response, Error> {
    let mut html = Vec::with_capacity(usize::try_from(opened.len).unwrap_or(0));
    (&mut opened.file)
        .take(opened.len)
        .read_to_end(&mut html)
        .map_err(|error| Error::from_io(&error))?;
    let page = crate::devproxy::inject_script(&html, EARLY_PATH, BRIDGE_PATH, parent);
    Ok((
        [
            (header::CONTENT_TYPE, HeaderValue::from_static(opened.mime)),
            (header::CONTENT_LENGTH, HeaderValue::from(page.len())),
        ],
        page,
    )
        .into_response())
}

/// 把請求裡的路徑解析成絕對路徑：絕對路徑照用，`~/` 從服務使用者的家目錄起算，相對路徑
/// 依序試 `base`（CLI 寫下連結時的工作目錄）、會話自己的 worktree、專案目錄，用第一個存在的。
/// 結尾的行號（`:12`、`:12-20`、`#L12`）在原路徑不存在時去掉再試；`file://` 當成絕對路徑。
/// 都不存在時再試 `more`（會話裡 CLI 待過的其他工作目錄，要讀紀錄，所以最後才算）。
/// 不限制在專案之內：能呼叫這個 API 的 token 本來就能在執行機器上開終端。
pub fn locate(
    store: &Store,
    session: &str,
    path: &str,
    base: Option<&Path>,
    more: impl FnOnce() -> Vec<PathBuf>,
) -> Result<PathBuf, Error> {
    if Uuid::parse_str(session).is_err() {
        return Err(Error::Session);
    }
    let info = store.session(session).map_err(|_| Error::Session)?;
    let path = path.trim();
    if path.is_empty() || path.len() > MAX_PATH || path.contains('\0') {
        return Err(Error::Path);
    }
    let path = path.strip_prefix("file://").unwrap_or(path);
    let variants: Vec<&str> = std::iter::once(path).chain(without_line(path)).collect();
    let pick = |candidates: Vec<PathBuf>| {
        candidates
            .iter()
            .find(|candidate| candidate.exists())
            .cloned()
            .unwrap_or_else(|| candidates[0].clone())
    };
    if let Some(rest) = path.strip_prefix("~/") {
        let home = std::env::var_os("HOME")
            .filter(|home| !home.is_empty())
            .ok_or(Error::Path)?;
        let home = PathBuf::from(home);
        return Ok(pick(
            variants
                .iter()
                .map(|variant| home.join(variant.strip_prefix("~/").unwrap_or(rest)))
                .collect(),
        ));
    }
    if Path::new(path).is_absolute() {
        return Ok(pick(variants.iter().map(PathBuf::from).collect()));
    }
    let mut bases: Vec<PathBuf> = base.map(Path::to_path_buf).into_iter().collect();
    if let Some(directory) = &info.directory {
        bases.push(PathBuf::from(directory));
    }
    if let Some(worktree) = info.worktree.as_ref().filter(|worktree| worktree.live()) {
        bases.push(worktree.dir());
    }
    let project = store
        .projects()
        .map_err(|_| Error::Io)?
        .into_iter()
        .find(|project| project.id == info.project_id);
    match project {
        Some(project) => bases.push(PathBuf::from(project.path)),
        None if bases.is_empty() => return Err(Error::Project),
        None => {}
    }
    let join = |bases: &[PathBuf]| -> Vec<PathBuf> {
        bases
            .iter()
            .flat_map(|base| variants.iter().map(move |variant| base.join(variant)))
            .collect()
    };
    let first = join(&bases);
    if let Some(found) = first.iter().find(|candidate| candidate.exists()) {
        return Ok(found.clone());
    }
    let others: Vec<PathBuf> = more()
        .into_iter()
        .filter(|cwd| !bases.contains(cwd))
        .collect();
    Ok(join(&others)
        .into_iter()
        .find(|candidate| candidate.exists())
        .unwrap_or_else(|| first[0].clone()))
}

/// 路徑結尾的行號（`:12`、`:12:3`、`:12-20`、`:L12`、`#L12`、`#L12-L20`）去掉後的樣子；
/// 沒有行號時是 None。
fn without_line(path: &str) -> Option<&str> {
    let line = |rest: &str| {
        !rest.is_empty()
            && rest.split(['-', ':']).all(|part| {
                let part = part.strip_prefix('L').unwrap_or(part);
                !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit())
            })
    };
    if let Some((head, rest)) = path.rsplit_once('#') {
        if !head.is_empty() && line(rest) {
            return Some(head);
        }
    }
    path.match_indices(':')
        .map(|(index, _)| index)
        .find(|&index| index > 0 && line(&path[index + 1..]))
        .map(|index| &path[..index])
}

/// 依副檔名（或少數慣用檔名）判斷種類；不看檔案內容。
pub fn kind_of(name: &str) -> Kind {
    match extension(name).as_deref() {
        Some(
            "png" | "apng" | "jpg" | "jpeg" | "jfif" | "pjpeg" | "pjp" | "gif" | "webp" | "svg"
            | "avif" | "bmp" | "ico" | "cur",
        ) => Kind::Image,
        Some("html" | "htm" | "xhtml") => Kind::Html,
        Some("pdf") => Kind::Pdf,
        Some(extension) if listed(TEXT_EXTENSIONS, extension) => Kind::Text,
        None if listed(TEXT_NAMES, &name.to_ascii_lowercase()) => Kind::Text,
        _ => Kind::Other,
    }
}

/// 網頁會用到的檔案類型與 Content-Type；不在表上的檔案不提供給 HTML 當相對資源。
pub fn web_mime(name: &str) -> Option<&'static str> {
    Some(match extension(name)?.as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "xhtml" => "application/xhtml+xml; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" | "cjs" => "text/javascript; charset=utf-8",
        "json" | "map" | "geojson" => "application/json; charset=utf-8",
        "webmanifest" => "application/manifest+json; charset=utf-8",
        "wasm" => "application/wasm",
        "xml" => "text/xml; charset=utf-8",
        // Markdown、CSV 等以純文字送出：直接開啟時顯示原文，而不是被瀏覽器下載。
        "txt" | "text" | "log" | "md" | "markdown" | "csv" | "tsv" => TEXT_PLAIN,
        "vtt" => "text/vtt; charset=utf-8",
        "png" => "image/png",
        "apng" => "image/apng",
        "jpg" | "jpeg" | "jfif" | "pjpeg" | "pjp" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        // SVG 直接開啟時可以執行腳本，同樣受 CSP 沙盒限制。
        "svg" => "image/svg+xml",
        "avif" => "image/avif",
        "bmp" => "image/bmp",
        "ico" | "cur" => "image/x-icon",
        "pdf" => "application/pdf",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "ogg" | "oga" | "opus" => "audio/ogg",
        "m4a" => "audio/mp4",
        "aac" => "audio/aac",
        "flac" => "audio/flac",
        "mp4" | "m4v" => "video/mp4",
        "webm" => "video/webm",
        "ogv" => "video/ogg",
        "mov" => "video/quicktime",
        "glb" => "model/gltf-binary",
        "gltf" => "model/gltf+json",
        _ => return None,
    })
}

/// 網址路徑的一段：除了不需跳脫的字元，其餘位元組一律百分比編碼。
pub fn encode_segment(name: &str) -> String {
    let mut encoded = String::with_capacity(name.len());
    for byte in name.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                encoded.push(char::from(byte))
            }
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    encoded
}

/// 以文字顯示的副檔名（以空白分隔）。
const TEXT_EXTENSIONS: &str = "\
    txt text md markdown mdx rst adoc org tex log out csv tsv json jsonc json5 jsonl ndjson \
    geojson ipynb yaml yml toml ini cfg conf config properties env xml plist css scss sass less \
    styl js mjs cjs jsx ts mts cts tsx vue svelte astro rs go py pyi rb php java kt kts scala \
    groovy gradle swift m mm c h cc cpp cxx hpp hh hxx cs fs fsx vb dart lua pl pm r jl ex exs \
    erl hrl hs elm clj cljs edn ml mli nim zig sol sql graphql gql proto sh bash zsh fish ps1 \
    psm1 bat cmd mk cmake dockerfile tf tfvars hcl nix diff patch srt vtt lock map webmanifest";

/// 沒有副檔名、但慣例上是文字檔的名稱（小寫）。
const TEXT_NAMES: &str = "\
    makefile dockerfile containerfile license licence copying readme changelog authors \
    contributors notice procfile gemfile rakefile brewfile vagrantfile jenkinsfile justfile \
    codeowners .gitignore .gitattributes .gitmodules .editorconfig .npmrc .nvmrc .prettierrc \
    .eslintrc .babelrc .dockerignore .env";

/// 小寫副檔名；`.env` 這種只有點開頭的檔名視為沒有副檔名。
fn extension(name: &str) -> Option<String> {
    let (stem, extension) = name.rsplit_once('.')?;
    (!stem.is_empty() && !extension.is_empty()).then(|| extension.to_ascii_lowercase())
}

fn listed(list: &str, word: &str) -> bool {
    list.split_ascii_whitespace().any(|item| item == word)
}

/// 範圍太大的目錄（根目錄、第一層目錄如 `/tmp`、`/root`，以及服務使用者的家目錄）：
/// 放在這裡的 HTML、Markdown 也只開放檔案本身，不開放整棵目錄的相對資源。
fn broad(root: &Path) -> bool {
    root.components()
        .filter(|component| matches!(component, Component::Normal(_)))
        .count()
        < 2
        || std::env::var_os("HOME")
            .and_then(|home| std::fs::canonicalize(home).ok())
            .is_some_and(|home| home == root)
}

fn is_markdown(name: &str) -> bool {
    matches!(extension(name).as_deref(), Some("md" | "markdown"))
}

fn canonical(path: &Path) -> Result<PathBuf, Error> {
    std::fs::canonicalize(path).map_err(|error| Error::from_io(&error))
}

/// 網址中 nonce 之後的相對路徑：每一段都必須是一般名稱，不能是空段、`.`、`..`、
/// 點開頭的名稱，也不能含反斜線或 NUL。
fn relative_path(path: &str) -> Option<PathBuf> {
    if path.is_empty() || path.len() > MAX_PATH {
        return None;
    }
    let mut relative = PathBuf::new();
    for part in path.split('/') {
        if part.is_empty() || part.starts_with('.') || part.contains(['\\', '\0']) {
            return None;
        }
        relative.push(part);
    }
    // 再確認一次拆解結果沒有根目錄或磁碟機代號之類的元件。
    relative
        .components()
        .all(|component| matches!(component, Component::Normal(_)))
        .then_some(relative)
}

fn hidden(path: &Path) -> bool {
    path.components().any(|component| match component {
        Component::Normal(name) => name.to_string_lossy().starts_with('.'),
        _ => true,
    })
}

/// 開頭 8 KiB 沒有 NUL、而且是有效（或只在結尾被截斷）的 UTF-8，就當成文字。
fn looks_like_text(file: &mut File) -> bool {
    let mut buffer = vec![0u8; SNIFF];
    let mut filled = 0;
    while filled < buffer.len() {
        match file.read(&mut buffer[filled..]) {
            Ok(0) => break,
            Ok(read) => filled += read,
            Err(_) => return false,
        }
    }
    let sample = &buffer[..filled];
    !sample.contains(&0)
        && match std::str::from_utf8(sample) {
            Ok(_) => true,
            Err(error) => error.error_len().is_none(),
        }
}

fn nonce() -> String {
    let mut bytes = [0u8; 16];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn valid_nonce(nonce: &str) -> bool {
    nonce.len() == 32
        && nonce
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn failure(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

fn plain(error: Error) -> Response {
    (
        error.status(),
        [(header::CONTENT_TYPE, TEXT_PLAIN)],
        error.message(),
    )
        .into_response()
}

/// 加上沙盒與防快取標頭。`Referrer-Policy` 讓預覽頁載入外部資源時不會把含 nonce 的網址送出去。
fn harden(mut response: Response) -> Response {
    let headers = response.headers_mut();
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(CSP),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    response
}

async fn harden_response(response: Response) -> Response {
    harden(response)
}

/// 下載的 `Content-Disposition`：`filename` 給只認 ASCII 的舊用戶端（其他字元換成 `_`），`filename*` 照 RFC 5987
/// 寫 UTF-8 的原名（中文檔名），認得的瀏覽器優先用它。
pub fn attachment(name: &str) -> HeaderValue {
    let fallback: String = name
        .chars()
        .map(|ch| match ch {
            ' ' => ' ',
            '"' | '\\' | '%' => '_',
            ch if ch.is_ascii_graphic() => ch,
            _ => '_',
        })
        .collect();
    let mut encoded = String::with_capacity(name.len());
    for byte in name.bytes() {
        match byte {
            // RFC 5987 的 attr-char：其餘位元組一律百分比編碼。
            b'A'..=b'Z'
            | b'a'..=b'z'
            | b'0'..=b'9'
            | b'!'
            | b'#'
            | b'$'
            | b'&'
            | b'+'
            | b'-'
            | b'.'
            | b'^'
            | b'_'
            | b'`'
            | b'|'
            | b'~' => encoded.push(char::from(byte)),
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    HeaderValue::from_str(&format!(
        "attachment; filename=\"{fallback}\"; filename*=UTF-8''{encoded}"
    ))
    .unwrap_or_else(|_| HeaderValue::from_static("attachment"))
}

/// 以固定大小的區塊串流送出，最多送出開檔時的長度；下載另帶 `Content-Disposition: attachment`。
fn stream(opened: Opened) -> Response {
    let reader = tokio::fs::File::from_std(opened.file).take(opened.len);
    let chunks = futures_util::stream::try_unfold(reader, |mut reader| async move {
        let mut buffer = vec![0u8; CHUNK];
        let read = reader.read(&mut buffer).await?;
        if read == 0 {
            return Ok::<_, io::Error>(None);
        }
        buffer.truncate(read);
        Ok(Some((Bytes::from(buffer), reader)))
    });
    let mut response = Response::new(Body::from_stream(chunks));
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(opened.mime));
    headers.insert(header::CONTENT_LENGTH, HeaderValue::from(opened.len));
    if let Some(name) = &opened.attachment {
        headers.insert(header::CONTENT_DISPOSITION, attachment(name));
    }
    response
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relative_links_follow_the_cli_directory_and_drop_line_numbers() {
        let data = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(project.path().join("web/src")).unwrap();
        std::fs::write(project.path().join("web/src/App.tsx"), "x").unwrap();
        std::fs::write(project.path().join("README.md"), "x").unwrap();
        let store = Store::open(data.path()).unwrap();
        let added = store
            .add_project("p", project.path().to_str().unwrap())
            .unwrap();
        let id = Uuid::new_v4().to_string();
        store
            .save_session(&crate::storage::SessionInfo {
                context_window: None,
                directory: None,
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                hibernated: false,
                team_id: None,
                team_name: None,
                member_name: None,
                owner_backend_id: None,
                owner_project_id: None,
                pool_share_id: None,
                pool_replica_id: None,
                id: id.clone(),
                project_id: added.id.clone(),
                title: "t".into(),
                agent: "claude".into(),
                executable: "claude".into(),
                args: vec![],
                created_at: 1,
                status: "running".into(),
                exit_code: None,
                terminal_title: None,
                agent_session_id: None,
                replaces: None,
                worktree: None,
                parent: None,
                compare: None,
                profile: None,
                interrupted_at: None,
            })
            .unwrap();
        let cli = project.path().join("web");
        // 比較時兩邊都解開連結：專案存的是真實路徑（macOS 的暫存目錄 /var 是 /private/var 的連結）。
        let real = |path: PathBuf| std::fs::canonicalize(&path).unwrap_or(path);
        // CLI 在 web/ 裡寫下的 src/App.tsx：照它當時的工作目錄找，行號去掉。
        assert_eq!(
            real(locate(&store, &id, "src/App.tsx:12", Some(&cli), Vec::new).unwrap()),
            real(cli.join("src/App.tsx"))
        );
        // 那裡沒有的檔案退回專案目錄。
        assert_eq!(
            real(locate(&store, &id, "./README.md#L3-L9", Some(&cli), Vec::new).unwrap()),
            real(project.path().join("README.md"))
        );
        // 不知道 CLI 的工作目錄時照舊從專案目錄找。
        assert_eq!(
            real(locate(&store, &id, "web/src/App.tsx", None, Vec::new).unwrap()),
            real(project.path().join("web/src/App.tsx"))
        );
        // 都找不到：回傳第一個候選，之後報「文件不存在」。
        assert_eq!(
            real(locate(&store, &id, "nope.md", Some(&cli), Vec::new).unwrap()),
            real(cli.join("nope.md"))
        );
        let absolute = format!("file://{}", project.path().join("README.md:4").display());
        assert_eq!(
            real(locate(&store, &id, &absolute, None, Vec::new).unwrap()),
            real(project.path().join("README.md"))
        );
        // 切換會話目錄後，沒有逐行 cwd 的相對引用也從新目錄讀取。
        let mut changed = store.session(&id).unwrap();
        changed.directory = Some(cli.to_string_lossy().into_owned());
        store.save_session(&changed).unwrap();
        assert_eq!(
            real(locate(&store, &id, "src/App.tsx", None, Vec::new).unwrap()),
            real(cli.join("src/App.tsx"))
        );
        // 不知道出自哪一行：專案目錄找不到時，試 CLI 待過的其他目錄。
        assert_eq!(
            real(locate(&store, &id, "src/App.tsx", None, || vec![cli.clone()]).unwrap()),
            real(cli.join("src/App.tsx"))
        );
        assert_eq!(without_line("a/b.rs:12:3"), Some("a/b.rs"));
        assert_eq!(without_line("a/b.rs:12-20"), Some("a/b.rs"));
        assert_eq!(without_line("a/b.rs:L12"), Some("a/b.rs"));
        assert_eq!(without_line("a/b.md#L12-L20"), Some("a/b.md"));
        assert_eq!(without_line("a/b.rs"), None);
        assert_eq!(without_line("a/b:c.rs"), None);
    }

    #[test]
    fn relative_paths_reject_every_escape() {
        for path in [
            "",
            "/etc/passwd",
            "../secret",
            "a/../b",
            "./a",
            "a//b",
            "a/",
            ".env",
            "assets/.git/config",
            "a\\..\\b",
            "a\0b",
        ] {
            assert_eq!(relative_path(path), None, "{path:?}");
        }
        assert_eq!(
            relative_path("assets/app.js"),
            Some(PathBuf::from("assets").join("app.js"))
        );
        assert_eq!(relative_path("..."), None);
    }

    #[test]
    fn broad_directories_do_not_open_their_tree() {
        assert!(broad(Path::new("/")));
        assert!(broad(Path::new("/tmp")));
        assert!(broad(Path::new("/root")));
        assert!(!broad(Path::new("/tmp/report")));
        assert!(!broad(Path::new("/srv/app/site")));
        if let Some(home) =
            std::env::var_os("HOME").and_then(|home| std::fs::canonicalize(home).ok())
        {
            assert!(broad(&home));
            assert!(!broad(&home.join("project/site")));
        }
    }

    #[test]
    fn names_are_encoded_as_one_segment() {
        assert_eq!(encode_segment("a b/c%.html"), "a%20b%2Fc%25.html");
        assert_eq!(encode_segment("报告.md"), "%E6%8A%A5%E5%91%8A.md");
        assert_eq!(encode_segment("v1.2_final-~.png"), "v1.2_final-~.png");
    }

    #[test]
    fn attachments_name_the_file_in_ascii_and_utf8() {
        assert_eq!(
            attachment("report.html"),
            "attachment; filename=\"report.html\"; filename*=UTF-8''report.html"
        );
        // 中文、空白、引號與百分號：舊用戶端看到換成 `_` 的名稱，filename* 是 UTF-8 的原名。
        assert_eq!(
            attachment("报告 \"v1\" 100%.md"),
            "attachment; filename=\"__ _v1_ 100_.md\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20%22v1%22%20100%25.md"
        );
        // 換行這類控制字元不會進到標頭裡。
        assert_eq!(
            attachment("a\nb;c.txt"),
            "attachment; filename=\"a_b;c.txt\"; filename*=UTF-8''a%0Ab%3Bc.txt"
        );
    }

    #[test]
    fn nonces_are_128_bit_hex() {
        let first = nonce();
        assert!(valid_nonce(&first));
        assert_ne!(first, nonce());
        assert!(!valid_nonce("0123456789ABCDEF0123456789abcdef"));
        assert!(!valid_nonce("../../etc"));
    }
}
