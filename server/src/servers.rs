//! 連到其他 Tap-Code 伺服器（設定的「服务器」）：本機後端扮演一台新裝置，用那台伺服器「扫码登录新设备」
//! 的配對碼登入（見 pairing.rs），拿到它發給本機的裝置憑據，加密存在本機（頁面拿不到）。頁面的會話欄
//! 列出那台的專案與會話，那台的請求與兩條 WebSocket 經這裡轉過去（`/api/v1/servers/<id>/api/…` → 那台的
//! `/api/v1/…`）：能登入本機的裝置都能用，不必各自配對，手機也不必連得到那台伺服器。
//!
//! 那台回的 401、WebSocket 的 `unauthorized` 改成 `server_unauthorized`：頁面照 401 會以為本機的憑據
//! 失效而登出。轉過來的內容在本機的網頁來源下打開：沒有 Content-Security-Policy 的回應補上 `sandbox`，
//! 那台的預覽照它自己的沙盒（見 preview.rs），都讀不到本機存著的憑據。

use crate::{auth, http::ApiError, storage::now, AppState};
use anyhow::{anyhow, bail, Result};
use axum::{
    body::Body,
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        FromRequestParts, OriginalUri, Path, Request, State,
    },
    http::{header, HeaderName, Method, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use futures_util::{SinkExt, StreamExt};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::Read as _,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::time::{timeout, Instant};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as Remote};

pub(crate) mod device;

/// 最多連幾台（含正在配對的）。
const LIMIT: usize = 16;
/// 名稱最多幾個字。
const NAME_LIMIT: usize = 40;
/// 領取憑據多久問一次（跟手機的配對頁一樣）。
const COLLECT_EVERY: Duration = Duration::from_millis(1500);
/// 清單裡的狀態多久內不必再問一次那台。
const FRESH_MS: u64 = 5_000;
/// 解壓縮遠端 JSON 回應的位元組上限，防止異常壓縮內容耗盡本機記憶體。
const JSON_DECODE_LIMIT: u64 = 16 * 1024 * 1024;
/// 尚未取得後端識別或反向通道能力的舊條目，按需重讀 `/info` 的最小間隔。
const INFO_REFRESH_MS: u64 = 10_000;
/// 背景清單與通知不算開啟會話；最後一個使用中的頁面離開後，最多保留五分鐘。
const IDLE_AFTER: Duration = Duration::from_secs(5 * 60);
const IDLE_TEXT: &str = "连续5分钟未打开此服务器的会话，已自动断开连接";

fn idle_after() -> Duration {
    std::env::var("TAP_CODE_RELAY_IDLE_SECS")
        .ok()
        .and_then(|raw| raw.trim().parse::<u64>().ok())
        .filter(|secs| *secs > 0)
        .map(Duration::from_secs)
        .unwrap_or(IDLE_AFTER)
}

struct RelayUse {
    last_used: Instant,
    idle: bool,
}

/// 頁面的請求帶過去的標頭。憑據換成那台發的；Cookie、Origin 不帶（Origin 驗證過之後改寫在
/// `devproxy::RELAYED_ORIGIN`，見 `forward`）；轉發 `Accept-Encoding`、`Content-Encoding` 與 `Vary`，
/// 讓目標端壓縮一次即原樣串流至用戶端，本機壓縮層見已有 `Content-Encoding` 會自動略過不重壓。
const REQUEST_HEADERS: [HeaderName; 9] = [
    header::CONTENT_TYPE,
    header::CONTENT_LENGTH,
    header::ACCEPT,
    header::ACCEPT_ENCODING,
    header::ACCEPT_LANGUAGE,
    header::IF_MATCH,
    header::IF_NONE_MATCH,
    header::IF_MODIFIED_SINCE,
    header::RANGE,
];
/// 那台的回應帶回來的標頭。不帶 Set-Cookie：不讓那台在本機的網頁來源下存東西。
const RESPONSE_HEADERS: [HeaderName; 14] = [
    header::CONTENT_TYPE,
    header::CONTENT_LENGTH,
    header::CONTENT_ENCODING,
    header::CONTENT_DISPOSITION,
    header::CONTENT_RANGE,
    header::ACCEPT_RANGES,
    header::CACHE_CONTROL,
    header::EXPIRES,
    header::ETAG,
    header::LAST_MODIFIED,
    header::VARY,
    header::CONTENT_SECURITY_POLICY,
    header::X_CONTENT_TYPE_OPTIONS,
    header::REFERRER_POLICY,
];

/// 存在資料庫的一台伺服器（那台發的憑據另外加密存放，見 storage.rs 的 servers 表）。
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Server {
    pub id: String,
    pub name: String,
    /// 正規化過的網址：只有 scheme、主機、連接埠與路徑，結尾是 /。
    pub url: String,
    /// 那台的主機名稱、版本與後端 ID（連上時問 /info 記下的）。
    #[serde(default)]
    pub host: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub backend_id: Option<String>,
    /// 那台發給本機的裝置 ID：移除、重新連接時撤銷。
    #[serde(default)]
    pub device: Option<String>,
    pub created_at: u64,
    /// 使用者主動斷開了：不轉發、不聽通知串流、不問會話清單（憑據照樣存著），按「连接」才恢復。
    #[serde(default)]
    pub disconnected: bool,
    /// 在本機給它選的圖示（設定的「服务器」裡那台的一頁）；沒選時照那台自己的，再沒有照系統。
    #[serde(default)]
    pub icon: Option<String>,
    /// 那台的系統與架構（`std::env::consts` 的寫法：linux、macos；x86_64、aarch64）。
    #[serde(default)]
    pub os: Option<String>,
    #[serde(default)]
    pub arch: Option<String>,
    /// 那台給自己取的名稱與圖示（它的「本机」那一頁改的）：添加時當預設的名稱，頁面照它挑預設的圖示。
    #[serde(default)]
    pub remote_name: Option<String>,
    #[serde(default)]
    pub remote_icon: Option<String>,
    #[serde(default)]
    pub kernel_pool: Option<bool>,
    #[serde(default)]
    pub kernel_pool_reverse: Option<bool>,
    #[serde(default)]
    pub relay_admin: Option<bool>,
}

impl Server {
    /// 照那台的 /info 換上它現在的主機名稱、版本、系統與它自己的名稱、圖示（本機給的名稱、圖示不動）。
    fn learn(&mut self, info: &Value) {
        let text = |value: &Value| value.as_str().map(str::to_string);
        if let Some(host) = text(&info["host"]) {
            self.host = Some(host);
        }
        if self.backend_id.is_none() {
            self.backend_id = text(&info["backendId"]);
        }
        self.version = text(&info["version"]);
        self.os = text(&info["system"]["os"]);
        self.arch = text(&info["system"]["arch"]);
        self.remote_name = text(&info["name"]);
        self.remote_icon =
            text(&info["icon"]).filter(|icon| crate::identity::ICONS.contains(&icon.as_str()));
        self.kernel_pool = info["capabilities"]["kernelPool"].as_bool();
        self.kernel_pool_reverse = info["capabilities"]["kernelPoolReverse"].as_bool();
        self.relay_admin = info["capabilities"]["relayAdmin"].as_bool();
    }
}

/// 正在配對的一台（只在記憶體裡；配對碼在那台 5 分鐘內有效）。
struct Pending {
    url: String,
    code: String,
    secret: String,
    check: String,
    /// 開配對的那台裝置（那台回的 `by`）。
    by: Option<String>,
    expires_at: u64,
    /// 重新連接的是哪一台：成功時換掉它的憑據，撤銷原本的那台裝置。
    replaces: Option<String>,
    /// 沒成功的原因（拒絕、過期）：頁面寫出來，使用者關掉時才刪。
    error: Option<String>,
}

/// 最近一次跟那台往來的結果：`online`、`offline`、`unauthorized`（主動斷開的另外寫 `disconnected`，見 describe）。
#[derive(Clone)]
struct Health {
    state: &'static str,
    error: Option<String>,
}

const DEFAULT_PROBE_TIMEOUT_MS: u64 = 5_000;
/// 背景通知短時間內連續到達時的合併等待視窗；主動查詢會立即喚醒，不增加頁面延遲。
const NOTICE_PROBE_COALESCE: Duration = Duration::from_millis(40);

#[derive(Clone)]
struct ProbeSnapshot {
    completed_gen: u64,
    health: Health,
}

struct ProbeEntry {
    /// 最新要求的探測世代；在途期間收到通知或憑據變更時推進到 `active_gen + 1`。
    requested_gen: u64,
    /// 目前正在發送網路請求的世代；`0` 表示尚未發出（例如在通知合併視窗內）或無工作在跑。
    active_gen: u64,
    /// 最新已完成並發布結果的世代。
    completed_gen: u64,
    worker_running: bool,
    coalesce_notice: bool,
    urgent: Arc<tokio::sync::Notify>,
    tx: tokio::sync::watch::Sender<ProbeSnapshot>,
    rx: tokio::sync::watch::Receiver<ProbeSnapshot>,
}

impl ProbeEntry {
    fn new() -> Self {
        let (tx, rx) = tokio::sync::watch::channel(ProbeSnapshot {
            completed_gen: 0,
            health: Health {
                state: "unknown",
                error: None,
            },
        });
        Self {
            requested_gen: 0,
            active_gen: 0,
            completed_gen: 0,
            worker_running: false,
            coalesce_notice: false,
            urgent: Arc::new(tokio::sync::Notify::new()),
            tx,
            rx,
        }
    }
}

pub struct Servers {
    pending: Mutex<HashMap<String, Pending>>,
    health: Mutex<HashMap<String, Health>>,
    /// 轉發用的快取：每台的資料與憑據（每個請求都要，不必每次讀資料庫、解密）。存、改、刪時清掉。
    known: Mutex<Option<HashMap<String, (Server, String)>>>,
    /// 每台卡在你身上的會話數（設定的清單、App 圖示上的數字）：問那台的會話清單時算（那台推來提醒時馬上重問）。
    waiting: Mutex<HashMap<String, usize>>,
    /// 上次問每台的會話清單是什麼時候（見 probe）：轉發的請求也會記下狀態，但算不出等你的數量，不算。
    probed: Mutex<HashMap<String, u64>>,
    /// 每台的背景探測協調狀態：獨立工作執行探測（不受單一呼叫端斷線影響），並以世代號銜接在途期間收到的新通知。
    probing: Mutex<HashMap<String, ProbeEntry>>,
    probe_timeout_ms: AtomicU64,
    /// 按需重讀每台 `/info` 補齊核心池能力的最近時間（毫秒），避免對離線或舊版伺服器密集請求。
    info_probed: Mutex<HashMap<String, u64>>,
    /// 加了、移除了一台：聽通知串流的那一份清單重對一次（見 spawn）。
    changed: tokio::sync::Notify,
    /// 閒置只影響本次連線，不覆寫使用者的主動斷開設定。
    usage: Mutex<HashMap<String, RelayUse>>,
    connection_changes: tokio::sync::watch::Sender<()>,
    /// 用訪問凭据添加的換成獨立裝置（見 device）：同一台同時只換一次，換不成的不一直重試。
    upgrades: device::Upgrades,
    /// 伺服器清單、配對或連線狀態變動修訂號：事件連線據此即時推送。
    revision: AtomicU64,
    /// 修訂號變了就喚醒（核心池的登記等它，不必每秒查一次，見 subscribe）。
    revisions: tokio::sync::watch::Sender<u64>,
    client: reqwest::Client,
    forward_client: reqwest::Client,
}

impl Default for Servers {
    fn default() -> Self {
        let client = || {
            crate::net_proxy::apply_env_proxy(
                reqwest::Client::builder()
                    .connect_timeout(Duration::from_secs(10))
                    // 回應照原樣串流：只限制多久沒有新的資料，不限制整個回應的時間。
                    .read_timeout(Duration::from_secs(90))
                    .user_agent(format!("Tap-Code/{}", crate::VERSION)),
            )
        };
        // 可以從 HTTP 升到 HTTPS，但轉發的寫入不能從已核對的接口跳到另一個接口。
        let forward_client = client()
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if attempt.previous().len() >= 10 {
                    attempt.error("too many redirects")
                } else if attempt.previous().last().is_some_and(|previous| {
                    previous.path() == attempt.url().path()
                        && previous.host_str() == attempt.url().host_str()
                }) {
                    attempt.follow()
                } else {
                    attempt.stop()
                }
            }))
            .build()
            .expect("relay HTTP client");
        Self {
            pending: Mutex::default(),
            health: Mutex::default(),
            known: Mutex::default(),
            waiting: Mutex::default(),
            probed: Mutex::default(),
            probing: Mutex::default(),
            probe_timeout_ms: AtomicU64::new(DEFAULT_PROBE_TIMEOUT_MS),
            info_probed: Mutex::default(),
            changed: tokio::sync::Notify::new(),
            usage: Mutex::default(),
            connection_changes: tokio::sync::watch::channel(()).0,
            upgrades: device::Upgrades::default(),
            revision: AtomicU64::new(0),
            revisions: tokio::sync::watch::channel(0).0,
            client: client().build().unwrap_or_default(),
            forward_client,
        }
    }
}

impl Servers {
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::Relaxed)
    }

    pub(crate) fn bump(&self) {
        let next = self
            .revision
            .fetch_add(1, Ordering::Relaxed)
            .wrapping_add(1);
        self.revisions.send_replace(next);
        crate::events::notify();
    }

    /// 修訂號變了時醒來；醒來後照 [`Servers::revision`] 讀目前的值。
    pub(crate) fn subscribe(&self) -> tokio::sync::watch::Receiver<u64> {
        self.revisions.subscribe()
    }
    fn track(&self, id: &str, at: Instant) {
        self.usage
            .lock()
            .unwrap()
            .entry(id.to_string())
            .or_insert(RelayUse {
                last_used: at,
                idle: false,
            });
    }

    fn used(&self, id: &str, at: Instant) {
        let mut usage = self.usage.lock().unwrap();
        if let Some(usage) = usage.get_mut(id).filter(|usage| !usage.idle) {
            usage.last_used = at;
        }
    }

    fn is_idle(&self, id: &str) -> bool {
        self.usage
            .lock()
            .unwrap()
            .get(id)
            .is_some_and(|usage| usage.idle)
    }

    fn resume(&self, id: &str, at: Instant) {
        self.usage.lock().unwrap().insert(
            id.to_string(),
            RelayUse {
                last_used: at,
                idle: false,
            },
        );
    }

    pub(crate) fn wake(&self, id: &str) {
        let was_idle = self.is_idle(id);
        self.resume(id, Instant::now());
        if was_idle {
            self.invalidate_probe(id);
            self.changed.notify_one();
            self.connection_changes.send_replace(());
            self.bump();
        }
    }

    fn probe_timeout(&self) -> Duration {
        Duration::from_millis(self.probe_timeout_ms.load(Ordering::Relaxed).max(1))
    }

    /// 作廢上次探測時間戳；若目前已有請求在途，推進目標世代讓後續查詢不沿用舊憑據或舊狀態的在途結果。
    fn invalidate_probe(&self, id: &str) {
        self.probed.lock().unwrap().remove(id);
        let mut probing = self.probing.lock().unwrap();
        if let Some(entry) = probing.get_mut(id) {
            if entry.worker_running
                && entry.active_gen > 0
                && entry.requested_gen <= entry.active_gen
            {
                entry.requested_gen = entry.active_gen + 1;
            }
        }
    }

    /// 遠端推送通知表示會話狀態有變：作廢近期快取並排入背景探測；若已有探測在途則排定在途完成後補問一次，
    /// 短時間內連續到達的多筆通知合併為同一次補問。
    fn schedule_notice_probe(&self, state: &Arc<AppState>, id: &str) {
        self.probed.lock().unwrap().remove(id);
        let spawn_worker = {
            let mut probing = self.probing.lock().unwrap();
            let entry = probing
                .entry(id.to_string())
                .or_insert_with(ProbeEntry::new);
            if entry.worker_running {
                if entry.active_gen > 0 && entry.requested_gen <= entry.active_gen {
                    entry.requested_gen = entry.active_gen + 1;
                    entry.coalesce_notice = true;
                }
                false
            } else {
                entry.requested_gen += 1;
                entry.active_gen = 0;
                entry.coalesce_notice = true;
                entry.worker_running = true;
                true
            }
        };
        if spawn_worker {
            tokio::spawn(run_probe_worker(Arc::clone(state), id.to_string()));
        }
    }

    pub(crate) fn wake_authorized_pool(&self, state: &AppState) {
        if let Ok(servers) = stored(state) {
            for server in servers {
                if !server.disconnected
                    && self.is_idle(&server.id)
                    && has_pool_grants(&state.store, server.backend_id.as_deref())
                {
                    self.wake(&server.id);
                }
            }
        }
    }

    pub(crate) fn is_unauthorized(&self, id: &str) -> bool {
        self.health
            .lock()
            .unwrap()
            .get(id)
            .is_some_and(|h| h.state == "unauthorized")
    }

    fn idle_deadline(&self) -> Option<Instant> {
        let after = idle_after();
        self.usage
            .lock()
            .unwrap()
            .values()
            .filter(|usage| !usage.idle)
            .map(|usage| usage.last_used + after)
            .min()
    }

    fn expire_idle(&self, at: Instant) -> Vec<String> {
        let after = idle_after();
        let mut usage = self.usage.lock().unwrap();
        let mut expired = Vec::new();
        for (id, usage) in usage.iter_mut() {
            if !usage.idle && at.saturating_duration_since(usage.last_used) >= after {
                usage.idle = true;
                expired.push(id.clone());
            }
        }
        expired
    }

    fn idle_health(&self, id: &str) -> Option<Health> {
        self.is_idle(id).then(|| Health {
            state: "disconnected",
            error: Some(IDLE_TEXT.into()),
        })
    }

    /// 記下跟那台往來的結果；狀態變了才記日誌（連不上時每個請求都會失敗，不必每次都記）。
    fn note(&self, server: &Server, state: &'static str, error: Option<String>) {
        if self.is_idle(&server.id) {
            return;
        }
        let health = Health {
            state,
            error: error.clone(),
        };
        let prev = self
            .health
            .lock()
            .unwrap()
            .insert(server.id.clone(), health);
        let changed =
            prev.as_ref().map(|h| (h.state, h.error.as_deref())) != Some((state, error.as_deref()));
        let before = prev.map(|health| health.state);
        if changed {
            self.bump();
        }
        if before == Some(state) {
            return;
        }
        let name = &server.name;
        match state {
            "online" if before.is_some() => crate::log_info!("已重新连接服务器「{name}」"),
            "offline" => crate::log_warn!(
                "无法连接服务器「{name}」（{}）：{}",
                server.url,
                error.unwrap_or_default()
            ),
            "unauthorized" => {
                crate::log_warn!("服务器「{name}」的登录已失效，需要在设置的「服务器」中重新连接")
            }
            _ => {}
        }
    }

    /// 5 秒內問過那台的會話清單：照記下的狀態（轉發的請求記下的比較新也照它）。
    fn recent(&self, id: &str) -> Option<Health> {
        let probed = *self.probed.lock().unwrap().get(id)?;
        if now().saturating_sub(probed) >= FRESH_MS {
            return None;
        }
        self.health.lock().unwrap().get(id).cloned()
    }

    fn forget(&self) {
        *self.known.lock().unwrap() = None;
    }

    /// 各台卡在你身上的會話數加起來（App 圖示上的數字算進去，見 push.rs 的 badge）。
    pub fn waiting_total(&self) -> usize {
        self.waiting.lock().unwrap().values().sum()
    }
}

/// 使用者輸入的網址：只留 scheme、主機、連接埠與路徑（結尾補 /）。也可以貼上配對連結（「扫码登录新设备」
/// 二維碼的內容 `https://…/#/pair/<配對碼>`）：配對碼從 # 後面取。
pub fn parse_address(input: &str) -> Result<(String, Option<String>)> {
    let invalid = || anyhow!("网址格式有误，请输入以 http:// 或 https:// 开头的完整网址");
    let input = input.trim();
    if input.is_empty() {
        bail!("请输入服务器的网址");
    }
    let mut url = reqwest::Url::parse(input).map_err(|_| invalid())?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(invalid());
    }
    let code = url
        .fragment()
        .and_then(|fragment| fragment.strip_prefix("/pair/"))
        .filter(|code| !code.is_empty())
        .map(str::to_string);
    url.set_fragment(None);
    url.set_query(None);
    if !url.path().ends_with('/') {
        let path = format!("{}/", url.path());
        url.set_path(&path);
    }
    Ok((url.into(), code))
}

/// 原始路徑 `/api/v1/servers/<id>/api/<其餘>` 的其餘部分（照原樣，不解碼）。不能有 `.`、`..` 這種會跳到
/// 那台 /api/v1/ 以外的段。
fn raw_relay_parts(path: &str) -> Option<(&str, &str)> {
    let (_, after) = path.split_once("/servers/")?;
    after.split_once("/api/")
}

fn remote_path(path: &str) -> Option<String> {
    let (_, rest) = raw_relay_parts(path)?;
    if rest.is_empty() {
        return None;
    }
    let escapes = rest.split('/').any(|segment| {
        let segment = segment.replace("%2e", ".").replace("%2E", ".");
        segment == "." || segment == ".."
    });
    (!escapes).then(|| rest.to_string())
}

/// 版本可經中轉查看；維運預設只提供直連。當單跳目標伺服器顯式開啟 `allow_relay_admin` 時，
/// 允許經單跳中轉執行更新與重啟，但停止、卸載、原生安裝包預簽名與 `relay-admin` 開關本身永遠只限直連。
fn is_secret_env_path(path: &str) -> bool {
    let mut parts = path.split(['/', '\\']).filter(|part| !part.is_empty());
    loop {
        match parts.next() {
            Some("servers") if parts.next().is_some() && parts.next() == Some("api") => continue,
            Some("sessions") => {
                return parts.next().is_some_and(|id| !id.is_empty())
                    && parts.next() == Some("secret-env")
                    && parts.next().is_none();
            }
            _ => return false,
        }
    }
}

fn allows_service_operation(method: &Method, path: &str, allow_relay_admin: bool) -> bool {
    let mut parts = path.split(['/', '\\']).filter(|part| !part.is_empty());
    let mut nested = false;
    loop {
        match parts.next() {
            Some("servers") if parts.next().is_some() && parts.next() == Some("api") => {
                nested = true;
                continue;
            }
            Some("system") => {
                let group = parts.next();
                if matches!(group, Some("hosted-web" | "web-update")) {
                    return false;
                }
                if group == Some("service")
                    && matches!(parts.next(), Some("impact" | "stop" | "uninstall"))
                {
                    return false;
                }
                if group == Some("update") && parts.next() == Some("client-download") {
                    return false;
                }
                if group == Some("relay-admin") && !matches!(*method, Method::GET | Method::HEAD) {
                    return false;
                }
                if matches!(*method, Method::GET | Method::HEAD)
                    || !matches!(group, Some("update" | "service"))
                {
                    return true;
                }
                return allow_relay_admin && !nested;
            }
            _ => return true,
        }
    }
}

/// 解碼後的多層中轉不能改記憶體保護設定；單跳僅在目標開啟 `allow_relay_admin` 時放行。
fn memory_guard_patch_blocked(path: &str, allow_relay_admin: bool) -> bool {
    let mut parts = path.split(['/', '\\']).filter(|part| !part.is_empty());
    let mut nested = false;
    loop {
        match parts.next() {
            Some("servers") if parts.next().is_some() && parts.next() == Some("api") => {
                nested = true;
                continue;
            }
            Some("system") => {
                let is_guard = parts.next() == Some("memory-guard") && parts.next().is_none();
                return is_guard && (nested || !allow_relay_admin);
            }
            _ => return false,
        }
    }
}

/// 那台的 WebSocket 網址（http → ws、https → wss）。
fn socket_url(base: &str, rest: &str, query: Option<&str>) -> Result<String> {
    let mut url = reqwest::Url::parse(&format!("{base}api/v1/{rest}"))?;
    url.set_query(query);
    let scheme = if url.scheme() == "https" { "wss" } else { "ws" };
    url.set_scheme(scheme)
        .map_err(|_| anyhow!("服务器的网址无效"))?;
    Ok(url.into())
}

/// 那台說憑據無效（本機這台裝置被撤銷了、過期了）的錯誤訊息。
fn says_unauthorized(text: &str) -> bool {
    text.contains("\"unauthorized\"")
        && serde_json::from_str::<Value>(text)
            .is_ok_and(|message| message["type"] == "error" && message["code"] == "unauthorized")
}

/// 主機名稱只取第一段（`macbook.tail1a2b3c.ts.net` → `macbook`）：完整的網域太長，截斷了又看不出是哪台。
fn short_host(host: &str) -> &str {
    host.split('.')
        .next()
        .filter(|first| !first.is_empty())
        .unwrap_or(host)
}

/// 那台的「设备与登录」裡本機的名稱（裝置名稱最多 60 字，憑據名稱最多 100 位元組）。
fn device_name() -> String {
    let host = crate::system::hostname().unwrap_or_else(|| "另一台服务器".into());
    let host: String = short_host(&host).chars().take(24).collect();
    format!("{host} 上的 Tap-Code")
}

/// 較舊的中轉不帶標頭；既有的配對裝置名稱提供唯讀的相容判斷。
pub(crate) fn legacy_relay_credential(
    store: &crate::storage::Store,
    credential: &crate::storage::Credential,
) -> bool {
    credential.device
        && store
            .credential_name(credential)
            .is_some_and(|name| name.ends_with(" 上的 Tap-Code"))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn clip(name: &str) -> String {
    name.trim().chars().take(NAME_LIMIT).collect()
}

fn host_of(url: &str) -> String {
    reqwest::Url::parse(url)
        .ok()
        .and_then(|url| url.host_str().map(str::to_string))
        .unwrap_or_else(|| url.to_string())
}

/// 連不上的原因（給人看的）。
fn reason(error: &reqwest::Error) -> String {
    if error.is_timeout() {
        return "连接超时".into();
    }
    if error.is_connect() {
        // 憑證不對也算連線錯誤，原因在 source 那一串裡。
        if format!("{error:?}").to_lowercase().contains("certificate") {
            return "证书无效".into();
        }
        return "无法建立连接".into();
    }
    "连接中断".into()
}

fn decode_json_bytes(bytes: &[u8], content_encoding: Option<&str>) -> Result<Value> {
    if content_encoding.is_some_and(|encoding| encoding.trim().eq_ignore_ascii_case("gzip")) {
        let decoder = flate2::read::GzDecoder::new(bytes);
        let mut limited = decoder.take(JSON_DECODE_LIMIT + 1);
        let mut decoded = Vec::new();
        limited.read_to_end(&mut decoded)?;
        if decoded.len() as u64 > JSON_DECODE_LIMIT {
            bail!("服务器响应过大");
        }
        return Ok(serde_json::from_slice(&decoded)?);
    }
    Ok(serde_json::from_slice(bytes)?)
}

async fn read_json(response: reqwest::Response) -> Result<Value> {
    let encoding = response
        .headers()
        .get(header::CONTENT_ENCODING)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    let bytes = response.bytes().await?;
    decode_json_bytes(&bytes, encoding.as_deref())
}

fn not_found() -> ApiError {
    ApiError(StatusCode::NOT_FOUND, "未找到该服务器".into())
}

/// 資料庫裡的伺服器（讀不懂的列略過）。
fn stored(state: &AppState) -> Result<Vec<Server>, ApiError> {
    Ok(state
        .store
        .servers()
        .map_err(ApiError::bad)?
        .iter()
        .filter_map(|data| serde_json::from_str(data).ok())
        .collect())
}

/// 轉發用：那台伺服器與它發的憑據。
fn lookup(state: &AppState, id: &str) -> Option<(Server, String)> {
    let mut known = state.servers.known.lock().unwrap();
    if known.is_none() {
        let mut all = HashMap::new();
        for server in stored(state).ok()? {
            if let Ok(Some(secret)) = state.store.server_secret(&server.id) {
                all.insert(server.id.clone(), (server, secret));
            }
        }
        *known = Some(all);
    }
    known.as_ref()?.get(id).cloned()
}

/// 核心池直連用；憑據只由 Core 組裝 Authorization，不透過頁面中轉。
pub(crate) fn pool_server(state: &AppState, id: &str) -> Option<(Server, String)> {
    lookup(state, id)
}

/// 所有已保存且具備 `backend_id` 的遠端伺服器（供核心池對象清單與授權核對使用）。
pub(crate) fn pool_candidates(state: &AppState) -> Vec<Server> {
    stored(state)
        .unwrap_or_default()
        .into_iter()
        .filter(|server| server.backend_id.is_some())
        .collect()
}

pub(crate) fn pool_all_stored(state: &AppState) -> Vec<Server> {
    stored(state).unwrap_or_default()
}

fn has_pool_grants(store: &crate::storage::Store, backend_id: Option<&str>) -> bool {
    let Some(bid) = backend_id else {
        return false;
    };
    store
        .0
        .lock()
        .unwrap()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pool_grants WHERE backend_id = ?1)",
            [bid],
            |row| row.get::<_, bool>(0),
        )
        .unwrap_or(false)
}

/// 開始連一台（「添加服务器」，或登入失效時「重新连接」）：向那台認領配對（本機是那台的新裝置），傳回
/// 兩邊要比對的核對數字；之後在背景領取，那台按了「允许」就存下來（見 `collect`）。
async fn start(
    state: &Arc<AppState>,
    input: &str,
    code: Option<&str>,
    replaces: Option<String>,
) -> Result<Value, ApiError> {
    let (url, linked) = parse_address(input).map_err(ApiError::bad)?;
    let code = code
        .map(str::trim)
        .filter(|code| !code.is_empty())
        .map(str::to_string)
        .or(linked)
        .ok_or_else(|| ApiError::bad("请输入配对码"))?;
    if replaces.is_none() {
        let stored = stored(state)?;
        if stored.len() + state.servers.pending.lock().unwrap().len() >= LIMIT {
            return Err(ApiError::bad(format!("最多连接 {LIMIT} 台服务器")));
        }
        if let Some(existing) = stored.iter().find(|server| server.url == url) {
            return Err(ApiError::bad(format!(
                "已添加该服务器（{}）",
                existing.name
            )));
        }
    }
    let mut key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut key);
    let secret = hex(&key);
    let verifier: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
    let check = crate::pairing::check_digits(&verifier);
    let response = state
        .servers
        .client
        .post(format!("{url}api/v1/pair/claim"))
        .header(header::CONTENT_TYPE, "application/json")
        .body(json!({"code":code,"name":device_name(),"verifier":hex(&verifier)}).to_string())
        .timeout(Duration::from_secs(15))
        .send()
        .await
        .map_err(|error| ApiError::bad(format!("无法连接该服务器：{}", reason(&error))))?;
    let status = response.status();
    let body = read_json(response).await.unwrap_or(Value::Null);
    if !status.is_success() {
        let message = body["error"]
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| {
                format!(
                    "该网址不是 Tap-Code 服务器，或其版本不支持连接（{}）",
                    status.as_u16()
                )
            });
        return Err(ApiError::bad(message));
    }
    let id = replaces
        .clone()
        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
    let expires_at = body["expiresAt"]
        .as_u64()
        .unwrap_or_else(|| now() + 5 * 60_000);
    let by = body["by"].as_str().map(str::to_string);
    state.servers.pending.lock().unwrap().insert(
        id.clone(),
        Pending {
            url: url.clone(),
            code,
            secret,
            check: check.clone(),
            by: by.clone(),
            expires_at,
            replaces,
            error: None,
        },
    );
    state.servers.bump();
    tokio::spawn(collect(Arc::clone(state), id.clone()));
    Ok(
        json!({"id":id,"url":url,"pairing":{"check":check,"by":by,"expiresAt":expires_at,"error":null}}),
    )
}

/// 背景領取那台發給本機的憑據：那台按了「允许」就存下來；拒絕、過期時記下原因，等頁面關掉。
async fn collect(state: Arc<AppState>, id: String) {
    let mut shutdown = state.shutdown.subscribe();
    loop {
        tokio::select! {
            _ = shutdown.changed() => return,
            _ = tokio::time::sleep(COLLECT_EVERY) => {}
        }
        let current = state
            .servers
            .pending
            .lock()
            .unwrap()
            .get(&id)
            .filter(|pending| pending.error.is_none())
            .map(|pending| {
                (
                    pending.url.clone(),
                    pending.code.clone(),
                    pending.secret.clone(),
                    pending.expires_at,
                )
            });
        // 頁面取消了。
        let Some((url, code, secret, expires_at)) = current else {
            return;
        };
        // 那台過期後自己會回「配对已过期」；那台連不上時本機也照時間停，不一直問下去。
        if now() > expires_at + 30_000 {
            fail(&state, &id, "配对已过期，请重新生成配对码后再试");
            return;
        }
        let reply = state
            .servers
            .client
            .post(format!("{url}api/v1/pair/collect"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(json!({"code":code,"secret":secret}).to_string())
            .timeout(Duration::from_secs(10))
            .send()
            .await;
        // 連不上、回應丟了：下一輪再問（同一把鑰匙重領拿到的是同一把憑據）。
        let Ok(reply) = reply else {
            continue;
        };
        let status = reply.status();
        let Ok(body) = read_json(reply).await else {
            continue;
        };
        if !status.is_success() {
            fail(&state, &id, body["error"].as_str().unwrap_or("配对失败"));
            return;
        }
        if body["state"] != "approved" {
            continue;
        }
        let (Some(device), Some(token)) = (body["device"].as_str(), body["token"].as_str()) else {
            fail(&state, &id, "服务器返回的凭据不完整");
            return;
        };
        if let Err(error) = finish(&state, &id, &url, device, token).await {
            fail(&state, &id, &error.to_string());
        }
        return;
    }
}

fn fail(state: &AppState, id: &str, reason: &str) {
    if let Some(pending) = state.servers.pending.lock().unwrap().get_mut(id) {
        pending.error = Some(reason.to_string());
        state.servers.bump();
    }
}

/// 驗證並儲存已取得憑據的目標伺服器：先以憑據問一次 `/api/v1/info`（配對模式同時算已領走），
/// 記下主機名稱與版本再加密保存。重新連接時沿用原名稱與圖示，並撤銷舊的裝置憑據。
async fn save_connected(
    state: &Arc<AppState>,
    id: &str,
    url: &str,
    device: Option<&str>,
    token: &str,
    replaces: Option<&str>,
) -> Result<Server> {
    let response = state
        .servers
        .client
        .get(format!("{url}api/v1/info"))
        .bearer_auth(token)
        .timeout(Duration::from_secs(15))
        .send()
        .await
        .map_err(|error| anyhow!("无法连接该服务器：{}", reason(&error)))?;
    let status = response.status();
    if matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) {
        bail!("访问凭据无效或已被撤销");
    }
    if !status.is_success() {
        bail!("无法读取服务器信息（{}）", status.as_u16());
    }
    let info = read_json(response).await?;
    let backend = info["backendId"].as_str().map(str::to_string);
    let stored = stored(state).map_err(|error| anyhow!(error.1))?;
    let previous = replaces
        .and_then(|replaced| stored.iter().find(|server| server.id == replaced))
        .cloned();
    let refusal = if backend.is_some() && backend == state.store.backend_id().ok() {
        Some("这是本机，无需添加".to_string())
    } else {
        stored
            .iter()
            .find(|server| {
                server.backend_id.is_some()
                    && server.backend_id == backend
                    && replaces != Some(server.id.as_str())
            })
            .map(|other| format!("已添加该服务器（{}）", other.name))
    };
    if let Some(refusal) = refusal {
        if let Some(dev) = device {
            revoke(state, url, dev, token).await;
        }
        bail!(refusal);
    }
    let host = info["host"].as_str().map(str::to_string);
    // 名稱：重新連接的照原本的；新加的用那台給自己取的名稱，沒有時用主機名稱的第一段。
    let name = previous
        .as_ref()
        .map(|previous| previous.name.clone())
        .or_else(|| info["name"].as_str().map(str::to_string))
        .or_else(|| host.as_deref().map(|host| short_host(host).to_string()))
        .unwrap_or_else(|| host_of(url));
    let mut server = Server {
        id: id.to_string(),
        name: clip(&name),
        url: url.to_string(),
        host,
        version: None,
        backend_id: backend,
        device: device.map(str::to_string),
        created_at: previous
            .as_ref()
            .map_or_else(now, |previous| previous.created_at),
        // 重新連接（填了新的配對碼或訪問憑據）就是要連上。
        disconnected: false,
        icon: previous.as_ref().and_then(|previous| previous.icon.clone()),
        os: None,
        arch: None,
        remote_name: None,
        remote_icon: None,
        kernel_pool: None,
        kernel_pool_reverse: None,
        relay_admin: None,
    };
    server.learn(&info);
    let data = serde_json::to_string(&server)?;
    let (store, key, secret) = (Arc::clone(&state.store), id.to_string(), token.to_string());
    tokio::task::spawn_blocking(move || store.put_server(&key, &data, &secret)).await??;
    state.servers.resume(id, Instant::now());
    state.servers.invalidate_probe(id);
    state.servers.info_probed.lock().unwrap().remove(id);
    state.servers.forget();
    state.servers.changed.notify_one();
    state.servers.pending.lock().unwrap().remove(id);
    state.servers.note(&server, "online", None);
    state.servers.bump();
    crate::pool::reverse_notify(state);
    // 重新連接：原本那台裝置的憑據已經失效或快過期，用新的撤銷掉，那台的「设备与登录」裡只留新的。
    if let Some(old) = previous.and_then(|previous| previous.device) {
        if Some(old.as_str()) != device {
            revoke(state, url, &old, token).await;
        }
    }
    crate::log_info!("已连接服务器「{}」（{}）", server.name, server.url);
    Ok(server)
}

/// 領到憑據：先問一次 /info（那台照它算本機已經領走，見 pairing.rs 的 seen），記下主機名稱與版本再存起來。
/// 重新連接的換掉原本那一筆，並撤銷原本的那台裝置。
async fn finish(
    state: &Arc<AppState>,
    id: &str,
    url: &str,
    device: &str,
    token: &str,
) -> Result<()> {
    let replaces = state
        .servers
        .pending
        .lock()
        .unwrap()
        .get(id)
        .and_then(|pending| pending.replaces.clone());
    save_connected(state, id, url, Some(device), token, replaces.as_deref())
        .await
        .map(|_| ())
}

/// 直接以目標伺服器生成的訪問憑據（`tap-code token create`）新增或重新連接中轉伺服器；驗證成功後換成那台另發的
/// 裝置憑據（見 device），不再保存訪問憑據。
async fn connect_with_token(
    state: &Arc<AppState>,
    input: &str,
    token: &str,
    replaces: Option<String>,
) -> Result<Value, ApiError> {
    let (url, _) = parse_address(input).map_err(ApiError::bad)?;
    let token = token.trim();
    if token.is_empty() {
        return Err(ApiError::bad("请输入访问凭据"));
    }
    if replaces.is_none() {
        let stored = stored(state)?;
        if stored.len() + state.servers.pending.lock().unwrap().len() >= LIMIT {
            return Err(ApiError::bad(format!("最多连接 {LIMIT} 台服务器")));
        }
        if let Some(existing) = stored.iter().find(|server| server.url == url) {
            return Err(ApiError::bad(format!(
                "已添加该服务器（{}）",
                existing.name
            )));
        }
    }
    let id = replaces
        .clone()
        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
    // 存好之後，核心池的登記會看到這一台只有訪問凭据、也想換成裝置：先拿著這一台的鎖，同一台只換一次。
    let turn = state.servers.upgrades.turn(&id).await;
    let server = save_connected(state, &id, &url, None, token, replaces.as_deref())
        .await
        .map_err(|error| ApiError::bad(error.to_string()))?;
    // 換成那台另發的獨立裝置（與配對碼添加的一樣）；換不成時照舊用訪問凭据，添加本身不失敗。
    let server = device::after_token(state, server, token).await;
    drop(turn);
    let health = state
        .servers
        .health
        .lock()
        .unwrap()
        .get(&server.id)
        .cloned();
    Ok(describe(&server, health.as_ref()))
}

/// 在那台撤銷一台裝置；連不上、已經撤銷過都算了（那台的「设备与登录」裡也能自己撤銷）。
async fn revoke(state: &AppState, url: &str, device: &str, secret: &str) {
    let _ = state
        .servers
        .client
        .delete(format!("{url}api/v1/devices/{device}"))
        .bearer_auth(secret)
        .timeout(Duration::from_secs(5))
        .send()
        .await;
}

struct ProbeWorkerGuard {
    state: Arc<AppState>,
    id: String,
    armed: bool,
}

impl Drop for ProbeWorkerGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let Ok(mut probing) = self.state.servers.probing.lock() else {
            return;
        };
        if let Some(entry) = probing.get_mut(&self.id) {
            entry.worker_running = false;
            entry.active_gen = 0;
            entry.coalesce_notice = false;
            let gen = entry.requested_gen.max(entry.completed_gen);
            entry.completed_gen = gen;
            let _ = entry.tx.send_replace(ProbeSnapshot {
                completed_gen: gen,
                health: Health {
                    state: "offline",
                    error: Some("探测已中断".into()),
                },
            });
        }
    }
}

async fn execute_single_probe(state: &AppState, id: &str, timeout: Duration) -> (Health, bool) {
    let Some(server) = stored(state)
        .ok()
        .and_then(|list| list.into_iter().find(|s| s.id == id))
    else {
        state.servers.waiting.lock().unwrap().remove(id);
        return (
            Health {
                state: "disconnected",
                error: None,
            },
            false,
        );
    };
    if server.disconnected {
        state.servers.waiting.lock().unwrap().remove(id);
        return (
            Health {
                state: "disconnected",
                error: None,
            },
            false,
        );
    }
    if let Some(health) = state.servers.idle_health(id) {
        state.servers.waiting.lock().unwrap().remove(id);
        return (health, false);
    }
    let secret = lookup(state, id).map(|(_, secret)| secret);
    let had_secret = secret.is_some();
    let (kind, error, decoded_waiting) = match secret {
        None => ("unauthorized", Some("保存的凭据无法读取".to_string()), None),
        Some(secret) => {
            let url = format!("{}api/v1/sessions", server.url);
            let client = state.servers.client.clone();
            let outcome = tokio::time::timeout(timeout, async move {
                let response = client
                    .get(url)
                    .bearer_auth(secret)
                    .header(header::ACCEPT_ENCODING, "gzip")
                    .timeout(timeout)
                    .send()
                    .await?;
                let status = response.status();
                if status == StatusCode::UNAUTHORIZED || !status.is_success() {
                    return Ok::<_, reqwest::Error>((status, None));
                }
                let encoding = response
                    .headers()
                    .get(header::CONTENT_ENCODING)
                    .and_then(|value| value.to_str().ok())
                    .map(str::to_string);
                let bytes = response.bytes().await?;
                Ok((status, Some((encoding, bytes))))
            })
            .await;

            match outcome {
                Err(_) => ("offline", Some("连接超时".to_string()), None),
                Ok(Err(error)) => ("offline", Some(reason(&error)), None),
                Ok(Ok((status, _))) if status == StatusCode::UNAUTHORIZED => {
                    ("unauthorized", None, None)
                }
                Ok(Ok((status, Some((encoding, bytes))))) if status.is_success() => {
                    let count = decode_json_bytes(&bytes, encoding.as_deref())
                        .ok()
                        .map(|sessions| count_waiting(&sessions));
                    ("online", None, count)
                }
                Ok(Ok((status, _))) => (
                    "offline",
                    Some(format!("服务器返回 {}", status.as_u16())),
                    None,
                ),
            }
        }
    };

    if had_secret && lookup(state, id).is_none_or(|(current, _)| current.disconnected) {
        state.servers.waiting.lock().unwrap().remove(id);
        return (
            Health {
                state: "disconnected",
                error: None,
            },
            false,
        );
    }
    if let Some(health) = state.servers.idle_health(id) {
        state.servers.waiting.lock().unwrap().remove(id);
        return (health, false);
    }
    if let Some(count) = decoded_waiting {
        let prev = state
            .servers
            .waiting
            .lock()
            .unwrap()
            .insert(id.to_string(), count);
        if prev != Some(count) {
            state.servers.bump();
        }
    }
    state.servers.note(&server, kind, error.clone());
    (Health { state: kind, error }, true)
}

async fn run_probe_worker(state: Arc<AppState>, id: String) {
    let mut guard = ProbeWorkerGuard {
        state: Arc::clone(&state),
        id: id.clone(),
        armed: true,
    };
    loop {
        let coalesce = {
            let mut probing = state.servers.probing.lock().unwrap();
            let Some(entry) = probing.get_mut(&id) else {
                guard.armed = false;
                return;
            };
            if entry.completed_gen >= entry.requested_gen {
                entry.worker_running = false;
                entry.active_gen = 0;
                entry.coalesce_notice = false;
                guard.armed = false;
                return;
            }
            if entry.coalesce_notice {
                entry.active_gen = 0;
                Some(Arc::clone(&entry.urgent))
            } else {
                None
            }
        };

        if let Some(urgent) = coalesce {
            tokio::select! {
                _ = tokio::time::sleep(NOTICE_PROBE_COALESCE) => {}
                _ = urgent.notified() => {}
            }
        }

        let run_gen = {
            let mut probing = state.servers.probing.lock().unwrap();
            let Some(entry) = probing.get_mut(&id) else {
                guard.armed = false;
                return;
            };
            if entry.completed_gen >= entry.requested_gen {
                entry.worker_running = false;
                entry.active_gen = 0;
                entry.coalesce_notice = false;
                guard.armed = false;
                return;
            }
            entry.coalesce_notice = false;
            entry.active_gen = entry.requested_gen;
            entry.active_gen
        };

        let timeout = state.servers.probe_timeout();
        let (health, cacheable) = execute_single_probe(&state, &id, timeout).await;

        let mark_fresh = {
            let mut probing = state.servers.probing.lock().unwrap();
            if let Some(entry) = probing.get_mut(&id) {
                let latest = entry.requested_gen == run_gen;
                entry.completed_gen = run_gen;
                entry.active_gen = 0;
                let _ = entry.tx.send_replace(ProbeSnapshot {
                    completed_gen: run_gen,
                    health,
                });
                if entry.completed_gen >= entry.requested_gen {
                    entry.worker_running = false;
                    entry.coalesce_notice = false;
                    guard.armed = false;
                }
                cacheable && latest
            } else {
                guard.armed = false;
                false
            }
        };

        if mark_fresh {
            state
                .servers
                .probed
                .lock()
                .unwrap()
                .insert(id.clone(), now());
        }
        if !guard.armed {
            return;
        }
    }
}

/// 問那台的會話清單（5 秒上限；近期剛問過的照上次的，同一台併發探測共用獨立背景工作）：憑據還能不能用，順便算出有幾個卡在你身上。
async fn probe(state: &Arc<AppState>, server: &Server) -> Health {
    if server.disconnected {
        return Health {
            state: "disconnected",
            error: None,
        };
    }
    state.servers.track(&server.id, Instant::now());
    if let Some(health) = state.servers.idle_health(&server.id) {
        return health;
    }
    let recent = state.servers.recent(&server.id);
    let (target_gen, mut rx, spawn_worker, urgent_to_wake) = {
        let mut probing = state.servers.probing.lock().unwrap();
        let entry = probing
            .entry(server.id.clone())
            .or_insert_with(ProbeEntry::new);
        if !entry.worker_running && entry.completed_gen == entry.requested_gen {
            if let Some(health) = recent {
                return health;
            }
        }
        let was_coalescing = entry.worker_running && entry.coalesce_notice;
        entry.coalesce_notice = false;
        let (target_gen, spawn_worker) = if entry.worker_running {
            (entry.requested_gen, false)
        } else {
            entry.requested_gen += 1;
            entry.active_gen = 0;
            entry.worker_running = true;
            (entry.requested_gen, true)
        };
        let urgent = was_coalescing.then(|| Arc::clone(&entry.urgent));
        (target_gen, entry.rx.clone(), spawn_worker, urgent)
    };
    if let Some(urgent) = urgent_to_wake {
        urgent.notify_one();
    }
    if spawn_worker {
        tokio::spawn(run_probe_worker(Arc::clone(state), server.id.clone()));
    }
    if let Ok(snapshot) = rx
        .wait_for(|snapshot| snapshot.completed_gen >= target_gen)
        .await
    {
        return snapshot.health.clone();
    }
    if lookup(state, &server.id).is_none_or(|(current, _)| current.disconnected) {
        return Health {
            state: "disconnected",
            error: None,
        };
    }
    state
        .servers
        .idle_health(&server.id)
        .or_else(|| {
            state
                .servers
                .health
                .lock()
                .unwrap()
                .get(&server.id)
                .cloned()
        })
        .unwrap_or(Health {
            state: "offline",
            error: Some("探测已中断".into()),
        })
}

fn describe(server: &Server, health: Option<&Health>) -> Value {
    let (state, error) = if server.disconnected {
        ("disconnected", None)
    } else {
        (
            health.map_or("unknown", |health| health.state),
            health.and_then(|health| health.error.clone()),
        )
    };
    json!({
        "id": server.id,
        "name": server.name,
        "url": server.url,
        "host": server.host,
        "version": server.version,
        "backendId": server.backend_id,
        "kernelPool": server.kernel_pool.unwrap_or(false),
        "kernelPoolReverse": server.kernel_pool_reverse.unwrap_or(false),
        "relayAdmin": server.relay_admin.unwrap_or(false),
        "os": server.os,
        "arch": server.arch,
        "icon": server.icon,
        "remoteName": server.remote_name,
        "remoteIcon": server.remote_icon,
        "createdAt": server.created_at,
        "state": state,
        "error": error,
    })
}

pub(crate) async fn refresh_server_info(state: &AppState, server: &Server, secret: &str) {
    refresh_info_within(state, server, secret, Duration::from_secs(10)).await;
}

/// 按需為尚未記錄 `backendId` 或 `kernelPoolReverse` 的已添加遠端伺服器重讀 `/info`（含處於中轉閒置休眠的伺服器），
/// 使雙端升級後首次打開「共享文件夾」或「遠程執行授權」即可識別反向同步通道，無需重新配對或先點進遠端會話。
pub(crate) async fn refresh_pool_capabilities(state: &AppState) {
    let Ok(servers) = stored(state) else {
        return;
    };
    let at = now();
    let mut targets = Vec::new();
    {
        let mut probed = state.servers.info_probed.lock().unwrap();
        for server in servers {
            if server.disconnected
                || state.servers.is_unauthorized(&server.id)
                || (server.backend_id.is_some() && server.kernel_pool_reverse == Some(true))
            {
                continue;
            }
            if probed
                .get(&server.id)
                .is_some_and(|last| at.saturating_sub(*last) < INFO_REFRESH_MS)
            {
                continue;
            }
            probed.insert(server.id.clone(), at);
            targets.push(server.id);
        }
    }
    if targets.is_empty() {
        return;
    }
    let tasks =
        targets.into_iter().filter_map(|id| {
            let (server, secret) = lookup(state, &id)?;
            Some(async move {
                refresh_info_within(state, &server, &secret, Duration::from_secs(3)).await
            })
        });
    let changed = futures_util::future::join_all(tasks)
        .await
        .into_iter()
        .any(|updated| updated);
    if changed {
        crate::pool::reverse_notify(state);
    }
}

/// 連上那台時問一次它的 /info（主機名稱、版本、系統、它自己的名稱與圖示），變了才存：添加之後那台更新、改名，
/// 設定的清單與會話欄照最新的寫。
async fn refresh_info(state: &AppState, server: &Server, secret: &str) {
    refresh_info_within(state, server, secret, Duration::from_secs(10)).await;
}

async fn refresh_info_within(
    state: &AppState,
    server: &Server,
    secret: &str,
    wait: Duration,
) -> bool {
    let Ok(response) = state
        .servers
        .client
        .get(format!("{}api/v1/info", server.url))
        .bearer_auth(secret)
        .timeout(wait)
        .send()
        .await
    else {
        return false;
    };
    if !response.status().is_success() {
        return false;
    }
    let Ok(info) = read_json(response).await else {
        return false;
    };
    // 照最新存的那一筆改（這段時間裡可能改了名稱、圖示或斷開了）。
    let Some(mut next) = stored(state)
        .ok()
        .and_then(|list| list.into_iter().find(|item| item.id == server.id))
    else {
        return false;
    };
    let before = next.clone();
    next.learn(&info);
    if next == before {
        return false;
    }
    if let Ok(data) = serde_json::to_string(&next) {
        if state.store.update_server(&next.id, &data).is_ok() {
            state.servers.forget();
            state.servers.bump();
            return true;
        }
    }
    false
}

fn describe_pairing(pending: &Pending) -> Value {
    json!({"check":pending.check,"by":pending.by,"expiresAt":pending.expires_at,"error":pending.error})
}

/// 不向遠端發起網路請求的伺服器清單快照（供 WebSocket 事件通道即時推送）：
/// 結構與 `GET /servers` 完全一致，含資料庫伺服器、已知健康狀態、待處理數與進行中配對。
pub fn snapshot(state: &AppState) -> Result<Vec<Value>, ApiError> {
    let servers = stored(state)?;
    let health_map = state.servers.health.lock().unwrap().clone();
    let waiting = state.servers.waiting.lock().unwrap().clone();
    let pending = state.servers.pending.lock().unwrap();
    let mut list: Vec<Value> = servers
        .iter()
        .map(|server| {
            let health = state
                .servers
                .idle_health(&server.id)
                .or_else(|| health_map.get(&server.id).cloned());
            let mut entry = describe(server, health.as_ref());
            entry["waiting"] = json!(waiting.get(&server.id).copied().unwrap_or(0));
            if let Some(pending) = pending.get(&server.id) {
                entry["pairing"] = describe_pairing(pending);
            }
            entry
        })
        .collect();
    for (id, pending) in pending.iter() {
        if pending.replaces.is_none() {
            list.push(json!({
                "id": id,
                "name": host_of(&pending.url),
                "url": pending.url,
                "state": "pairing",
                "pairing": describe_pairing(pending),
            }));
        }
    }
    Ok(list)
}

/// 設定的「服务器」與頁面的會話欄：並行執行能力補齊與各台狀態探測（近期剛問過的照記下的，併發探測共用同一筆請求），加上正在配對的。
async fn list(state: &Arc<AppState>) -> Result<Vec<Value>, ApiError> {
    state.servers.wake_authorized_pool(state);
    let initial = stored(state)?;
    let (_, probed_health) = tokio::join!(
        refresh_pool_capabilities(state),
        futures_util::future::join_all(initial.iter().map(|server| probe(state, server)))
    );
    let health_by_id: HashMap<&str, &Health> = initial
        .iter()
        .zip(&probed_health)
        .map(|(server, health)| (server.id.as_str(), health))
        .collect();
    let servers = stored(state)?;
    let waiting = state.servers.waiting.lock().unwrap().clone();
    let pending = state.servers.pending.lock().unwrap();
    let mut list: Vec<Value> = servers
        .iter()
        .map(|server| {
            let fallback = state.servers.idle_health(&server.id);
            let health = health_by_id
                .get(server.id.as_str())
                .copied()
                .or(fallback.as_ref());
            let mut entry = describe(server, health);
            entry["waiting"] = json!(waiting.get(&server.id).copied().unwrap_or(0));
            if let Some(pending) = pending.get(&server.id) {
                entry["pairing"] = describe_pairing(pending);
            }
            entry
        })
        .collect();
    for (id, pending) in pending.iter() {
        if pending.replaces.is_none() {
            list.push(json!({
                "id": id,
                "name": host_of(&pending.url),
                "url": pending.url,
                "state": "pairing",
                "pairing": describe_pairing(pending),
            }));
        }
    }
    Ok(list)
}

/// 一台的狀態（配對時頁面每 1.5 秒問一次）：不問那台，照記下的。
fn status(state: &AppState, id: &str) -> Result<Option<Value>, ApiError> {
    let server = stored(state)?.into_iter().find(|server| server.id == id);
    let health = state
        .servers
        .idle_health(id)
        .or_else(|| state.servers.health.lock().unwrap().get(id).cloned());
    let pending = state.servers.pending.lock().unwrap();
    let pairing = pending.get(id);
    Ok(match (server, pairing) {
        (Some(server), pairing) => {
            let mut entry = describe(&server, health.as_ref());
            if let Some(pending) = pairing {
                entry["pairing"] = describe_pairing(pending);
            }
            Some(entry)
        }
        (None, Some(pending)) => Some(json!({
            "id": id,
            "name": host_of(&pending.url),
            "url": pending.url,
            "state": "pairing",
            "pairing": describe_pairing(pending),
        })),
        (None, None) => None,
    })
}

#[derive(Deserialize)]
pub struct Connect {
    #[serde(default)]
    url: String,
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    token: Option<String>,
}

pub async fn index(State(state): State<Arc<AppState>>) -> Result<Json<Value>, ApiError> {
    Ok(Json(json!(list(&state).await?)))
}

pub async fn add(
    State(state): State<Arc<AppState>>,
    Json(body): Json<Connect>,
) -> Result<Json<Value>, ApiError> {
    if let Some(token) = body
        .token
        .as_deref()
        .map(str::trim)
        .filter(|token| !token.is_empty())
    {
        return connect_with_token(&state, &body.url, token, None)
            .await
            .map(Json);
    }
    start(&state, &body.url, body.code.as_deref(), None)
        .await
        .map(Json)
}

/// 登入失效（本機這台裝置在那台被撤銷、過期）：用新的訪問憑據或配對碼重新連接，網址照原本的。
pub async fn reconnect(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<Connect>,
) -> Result<Json<Value>, ApiError> {
    let server = stored(&state)?
        .into_iter()
        .find(|server| server.id == id)
        .ok_or_else(not_found)?;
    let url = if body.url.trim().is_empty() {
        server.url
    } else {
        body.url
    };
    if let Some(token) = body
        .token
        .as_deref()
        .map(str::trim)
        .filter(|token| !token.is_empty())
    {
        return connect_with_token(&state, &url, token, Some(id))
            .await
            .map(Json);
    }
    start(&state, &url, body.code.as_deref(), Some(id))
        .await
        .map(Json)
}

pub async fn show(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<Value>, ApiError> {
    status(&state, &id)?.map(Json).ok_or_else(not_found)
}

/// 改名稱或圖示（`{"name": "…"}`、`{"icon": "…" | null}`，null 是改回預設）。
pub async fn rename(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> Result<Json<Value>, ApiError> {
    let mut server = stored(&state)?
        .into_iter()
        .find(|server| server.id == id)
        .ok_or_else(not_found)?;
    if body.get("name").is_none() && body.get("icon").is_none() {
        return Err(ApiError::bad("请输入名称或选择图示"));
    }
    if let Some(name) = body.get("name") {
        let name = clip(name.as_str().unwrap_or(""));
        if name.is_empty() {
            return Err(ApiError::bad("请输入名称"));
        }
        if name.chars().any(char::is_control) {
            return Err(ApiError::bad("名称不能包含换行"));
        }
        server.name = name;
    }
    if let Some(icon) = body.get("icon") {
        server.icon = match icon.as_str() {
            Some(icon) => Some(crate::identity::clean_icon(icon).map_err(ApiError::bad)?),
            None if icon.is_null() => None,
            None => return Err(ApiError::bad("图示无效")),
        };
    }
    let data = serde_json::to_string(&server).map_err(ApiError::bad)?;
    state
        .store
        .update_server(&id, &data)
        .map_err(ApiError::bad)?;
    state.servers.forget();
    state.servers.bump();
    let health = state
        .servers
        .idle_health(&id)
        .or_else(|| state.servers.health.lock().unwrap().get(&id).cloned());
    Ok(Json(describe(&server, health.as_ref())))
}

/// 主動斷開或重新連上一台（`{"connected": false}`／`true`）：斷開時不再轉發、不聽它的通知串流，它在等你的
/// 數字也不算進來；憑據照樣存著，連上時不必重新配對。那台的會話照常在那台跑。
pub async fn connection(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> Result<Json<Value>, ApiError> {
    let Some(connected) = body["connected"].as_bool() else {
        return Err(ApiError::bad("缺少 connected"));
    };
    let mut server = stored(&state)?
        .into_iter()
        .find(|server| server.id == id)
        .ok_or_else(not_found)?;
    if server.disconnected == !connected && (!connected || !state.servers.is_idle(&id)) {
        return Ok(Json(describe(
            &server,
            state.servers.health.lock().unwrap().get(&id),
        )));
    }
    server.disconnected = !connected;
    let data = serde_json::to_string(&server).map_err(ApiError::bad)?;
    state
        .store
        .update_server(&id, &data)
        .map_err(ApiError::bad)?;
    if connected {
        state.servers.resume(&id, Instant::now());
    } else {
        state.servers.usage.lock().unwrap().remove(&id);
    }
    state.servers.forget();
    if !connected {
        state.pool_flows.server(&id);
    }
    // 重新問一次狀態、重新聽（或停掉）通知串流。
    state.servers.health.lock().unwrap().remove(&id);
    state.servers.waiting.lock().unwrap().remove(&id);
    state.servers.invalidate_probe(&id);
    state.servers.info_probed.lock().unwrap().remove(&id);
    state.servers.changed.notify_one();
    state.servers.connection_changes.send_replace(());
    state.servers.bump();
    crate::pool::reverse_notify(&state);
    if connected {
        crate::log_info!("已重新连接服务器「{}」", server.name);
        let health = probe(&state, &server).await;
        return Ok(Json(describe(&server, Some(&health))));
    }
    crate::log_info!("已断开与服务器「{}」的连接", server.name);
    Ok(Json(describe(&server, None)))
}

/// 取消正在進行的配對（新加的就不見了；重新連接的回到原本的樣子）。
pub async fn cancel(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiError> {
    match state.servers.pending.lock().unwrap().remove(&id) {
        Some(_) => {
            state.servers.bump();
            Ok(StatusCode::NO_CONTENT)
        }
        None => Err(not_found()),
    }
}

/// 移除一台：先在那台撤銷本機這台裝置，再刪掉本機存的。
pub async fn remove(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiError> {
    let cancelled = state.servers.pending.lock().unwrap().remove(&id).is_some();
    let Some((server, secret)) = lookup(&state, &id) else {
        return if cancelled {
            state.servers.bump();
            Ok(StatusCode::NO_CONTENT)
        } else {
            Err(not_found())
        };
    };
    state.store.remove_server(&id).map_err(ApiError::bad)?;
    if let Some(ref bid) = server.backend_id {
        let _ = state
            .store
            .0
            .lock()
            .unwrap()
            .execute("DELETE FROM pool_grants WHERE backend_id = ?1", [bid]);
        state.pool_flows.peer(bid);
    }
    state.servers.forget();
    state.pool_flows.server(&id);
    crate::pool::reverse_server_removed(&state, &id, server.backend_id.as_deref()).await;
    if let Some(device) = &server.device {
        revoke(&state, &server.url, device, &secret).await;
    }
    state.servers.health.lock().unwrap().remove(&id);
    state.servers.waiting.lock().unwrap().remove(&id);
    state.servers.probed.lock().unwrap().remove(&id);
    state.servers.probing.lock().unwrap().remove(&id);
    state.servers.info_probed.lock().unwrap().remove(&id);
    state.servers.usage.lock().unwrap().remove(&id);
    state.servers.changed.notify_one();
    state.servers.connection_changes.send_replace(());
    state.servers.bump();
    crate::pool::reverse_notify(&state);
    crate::log_info!("已移除服务器「{}」", server.name);
    Ok(StatusCode::NO_CONTENT)
}

/// 那台卡在你身上的會話數：跟頁面的 needsYou（web/src/seen.ts）同一套——在跑、沒隱藏，有等你在網頁上決定的
/// 審批或提問、CLI 自己說在等你，或有不是「閒置一陣子」的提醒。
fn count_waiting(sessions: &Value) -> usize {
    let Some(list) = sessions.as_array() else {
        return 0;
    };
    list.iter()
        .filter(|session| {
            if session["status"] != "running"
                || !session["hiddenAt"].is_null()
                || !session["parent"].is_null()
            {
                return false;
            }
            if !session["approval"].is_null() || session["cli"]["state"] == "waiting" {
                return true;
            }
            let attention = &session["activity"]["attention"];
            if attention.is_null() {
                return false;
            }
            let text = format!(
                "{} {}",
                attention["title"].as_str().unwrap_or(""),
                attention["message"].as_str().unwrap_or("")
            );
            !text.to_lowercase().contains("waiting for your input")
        })
        .count()
}

/// 那台推來的提醒（它判斷過了：看它的頁面都不在眼前）：標題前面寫是哪一台，照本機的規則送出——本機有頁面
/// 在眼前時不送（會話欄裡那台的一組寫著有幾個在等你），跟本機的會話一樣。網址照那台的（`/#/s/<會話>`）：
/// 會話 ID 各台不會撞，本機的頁面照它打開會話欄裡那台的會話。
/// 那台自己從別台轉來的不再轉：兩台互連時會轉來轉去。提醒帶的數字是那台加上它連的其他伺服器的，不拿來
/// 算（會算到兩次），各台有幾個在等你只照它自己的會話清單（見 probe）。
fn relay_notice(state: &AppState, server: &Server, notice: &Value) {
    if notice["relayed"] == true || server.disconnected || state.servers.is_idle(&server.id) {
        return;
    }
    let at = now();
    if state.push.quiet(at) {
        return;
    }
    let message = crate::push::Message::relayed(
        crate::push::ServerRef {
            id: server.id.clone(),
            name: server.name.clone(),
            backend: server.backend_id.clone(),
        },
        notice,
        crate::push::badge(state),
        at,
    );
    // 推給訂閱的裝置、交給本機 App，等你的、做完的與額度提醒也送到通知渠道（跟本機的一樣）。
    state.push.dispatch(message);
}

/// 聽一台的通知串流，斷了就重連（越等越久，最多一分鐘）；每一輪重讀那台（重新連接後憑據換了），移除了就停。
async fn listen(state: Arc<AppState>, id: String) {
    let mut delay = 1;
    loop {
        let Some((server, secret)) = lookup(&state, &id) else {
            return;
        };
        if server.disconnected || state.servers.is_idle(&id) {
            return;
        }
        refresh_info(&state, &server, &secret).await;
        let response = state
            .servers
            .client
            .get(format!("{}api/v1/push/stream", server.url))
            .bearer_auth(&secret)
            .header(header::ACCEPT, "text/event-stream")
            .send()
            .await;
        match response {
            Ok(response) if response.status() == StatusCode::UNAUTHORIZED => {
                state.servers.note(&server, "unauthorized", None);
                // 等重新連接（換了憑據）：一分鐘後再試。
                delay = 60;
            }
            Ok(response) if response.status().is_success() => {
                delay = 1;
                let mut stream = response.bytes_stream();
                let mut pending = Vec::new();
                // 一則一行 `data:`（JSON 裡沒有換行）；冒號開頭的是保持連線的註解。
                while let Some(Ok(chunk)) = stream.next().await {
                    pending.extend_from_slice(&chunk);
                    while let Some(end) = pending.iter().position(|byte| *byte == b'\n') {
                        let line: Vec<u8> = pending.drain(..=end).collect();
                        let line = String::from_utf8_lossy(&line);
                        let Some(data) = line.trim_end().strip_prefix("data:") else {
                            continue;
                        };
                        if let Ok(notice) = serde_json::from_str::<Value>(data.trim()) {
                            // 照那台最新的一筆：連線開著時改了名稱，標題也要跟著換。
                            let server =
                                lookup(&state, &id).map_or(server.clone(), |(server, _)| server);
                            relay_notice(&state, &server, &notice);
                            // 那台的會話變了：馬上重問它有幾個在等你（設定的清單、App 圖示上的數字）。
                            state.servers.schedule_notice_probe(&state, &server.id);
                        }
                    }
                }
            }
            _ => {}
        }
        tokio::time::sleep(Duration::from_secs(delay)).await;
        delay = (delay * 2).min(60);
    }
}

/// 聽每台的通知串流（/push/stream）：那台要提醒時轉成本機的（見 relay_notice）。加了、移除了一台時重對一次
/// 清單，平常每分鐘對一次（停掉的重開）。
pub fn spawn(state: Arc<AppState>) {
    tokio::spawn(async move {
        let mut shutdown = state.shutdown.subscribe();
        let mut tasks: HashMap<String, tokio::task::JoinHandle<()>> = HashMap::new();
        loop {
            let servers = stored(&state).unwrap_or_default();
            let at = Instant::now();
            let clients_open = crate::events::has_clients();
            for server in &servers {
                if !server.disconnected {
                    state.servers.track(&server.id, at);
                    if clients_open && has_pool_grants(&state.store, server.backend_id.as_deref()) {
                        if state.servers.is_idle(&server.id) {
                            state.servers.wake(&server.id);
                        } else {
                            state.servers.used(&server.id, at);
                        }
                    }
                }
            }
            let expired = state.servers.expire_idle(at);
            for id in &expired {
                state.servers.waiting.lock().unwrap().remove(id);
                state.servers.invalidate_probe(id);
                if let Some(server) = servers.iter().find(|server| server.id == *id) {
                    crate::log_info!(
                        "服务器「{}」连续5分钟未打开会话，已自动断开连接",
                        server.name
                    );
                }
            }
            if !expired.is_empty() {
                state.servers.connection_changes.send_replace(());
                state.servers.bump();
            }
            // 閒置與主動斷開都停止背景通知；重新讀本機清單不會把閒置連線喚醒。
            let ids: Vec<String> = servers
                .into_iter()
                .filter(|server| !server.disconnected && !state.servers.is_idle(&server.id))
                .map(|server| server.id)
                .collect();
            tasks.retain(|id, task| {
                let keep = ids.contains(id) && !task.is_finished();
                if !keep {
                    task.abort();
                }
                keep
            });
            for id in ids {
                tasks
                    .entry(id.clone())
                    .or_insert_with(|| tokio::spawn(listen(Arc::clone(&state), id)));
            }
            let deadline = state
                .servers
                .idle_deadline()
                .unwrap_or_else(|| Instant::now() + Duration::from_secs(60))
                .min(Instant::now() + Duration::from_secs(60));
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = state.servers.changed.notified() => {}
                _ = tokio::time::sleep_until(deadline) => {}
            }
        }
        for task in tasks.values() {
            task.abort();
        }
    });
}

/// 轉自其他伺服器的回應：那台自己記著它的錯誤，連不上、登入失效寫在設定的「服务器」裡，本機的日誌
/// 不再每個請求都記一次（見 http.rs 的 log_failures）。
#[derive(Clone)]
pub struct Relayed;

fn relayed(mut response: Response) -> Response {
    response.extensions_mut().insert(Relayed);
    response
}

fn offline(server: &Server) -> Response {
    relayed(
        (
            StatusCode::BAD_GATEWAY,
            Json(json!({"error":format!("无法连接服务器「{}」",server.name),"code":"server_offline"})),
        )
            .into_response(),
    )
}

fn disconnected_text(server: &Server) -> String {
    format!("已断开与服务器「{}」的连接", server.name)
}

fn disconnected(state: &AppState, server: &Server) -> Response {
    relayed(
        (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"error":connection_text(state, server),"code":"server_disconnected"})),
        )
            .into_response(),
    )
}

fn connection_text(state: &AppState, server: &Server) -> String {
    if state.servers.is_idle(&server.id) {
        IDLE_TEXT.into()
    } else {
        disconnected_text(server)
    }
}

fn unauthorized_text(server: &Server) -> String {
    format!(
        "服务器「{}」的登录已失效，请在设置的「服务器」中重新连接",
        server.name
    )
}

fn unauthorized(server: &Server) -> Response {
    relayed(
        (
            StatusCode::BAD_GATEWAY,
            Json(json!({"error":unauthorized_text(server),"code":"server_unauthorized"})),
        )
            .into_response(),
    )
}

/// 按需查詢本機 Tailscale 線上機器清單（僅允許直連本機內核呼叫，不對外探測連接埠）。
pub async fn tailscale_peers(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
) -> Result<Json<Value>, Response> {
    if crate::memory_guard::api::relayed(&headers) {
        return Err(crate::update::lifecycle::denied());
    }
    let mut added_hosts = std::collections::HashSet::new();
    if let Ok(servers) = stored(&state) {
        for item in servers {
            if let Ok(parsed) = reqwest::Url::parse(&item.url) {
                if let Some(host) = parsed.host_str() {
                    let clean = host
                        .trim_start_matches('[')
                        .trim_end_matches(']')
                        .to_ascii_lowercase();
                    if !clean.is_empty() {
                        added_hosts.insert(clean);
                    }
                }
            }
        }
    }
    let result = crate::discovery::tailnet::list_online_peers(added_hosts).await;
    Ok(Json(serde_json::to_value(result).unwrap_or_else(
        |_| json!({"state":"unverified","reason":"无法读取本机 Tailscale 状态","peers":[]}),
    )))
}

async fn resolve_target_relay_admin(
    state: &AppState,
    raw_id: &str,
    headers: &axum::http::HeaderMap,
) -> bool {
    let Ok(id) = String::from_utf8(crate::discovery::admin::decode_path_once(raw_id.as_bytes()))
    else {
        return false;
    };
    let Some((server, secret)) = lookup(state, &id) else {
        return false;
    };
    if server.disconnected {
        return false;
    }
    if server.relay_admin == Some(true) {
        return true;
    }
    if auth::check(state, headers).is_err() {
        return false;
    }
    refresh_info_within(state, &server, &secret, Duration::from_secs(3)).await;
    lookup(state, &id).is_some_and(|(updated, _)| updated.relay_admin == Some(true))
}

/// 先於一般上傳上限，讓受限的管理請求即使本文超限也固定回 403。
pub(crate) async fn filter_management_relay(
    State(state): State<Arc<AppState>>,
    OriginalUri(original): OriginalUri,
    request: Request,
    next: axum::middleware::Next,
) -> Response {
    let Some((raw_id, rest)) = raw_relay_parts(original.path()) else {
        return next.run(request).await;
    };
    let decoded = crate::discovery::admin::decode_path_once(rest.as_bytes());
    let decoded_path = String::from_utf8_lossy(&decoded);
    if !allows_service_operation(request.method(), &decoded_path, false) {
        if !allows_service_operation(request.method(), &decoded_path, true)
            || !resolve_target_relay_admin(&state, raw_id, request.headers()).await
        {
            return relayed(crate::update::lifecycle::denied());
        }
    }
    match crate::discovery::admin::filter_relay(rest, request).await {
        Ok(request) => next.run(request).await,
        Err(()) => relayed(crate::discovery::admin::denied()),
    }
}

/// `/api/v1/servers/{id}/api/{*path}`：轉到那台的 `/api/v1/{path}`。這條不經 `guard`，自己驗證：WebSocket
/// 照第一則訊息（跟那台一樣，見 `relay`）；預覽連結本身就是一次性的憑據（`<img>`、`<iframe>` 帶不了
/// token，那台也不驗證）；其他的照本機的憑據。
pub async fn forward(
    State(state): State<Arc<AppState>>,
    OriginalUri(original): OriginalUri,
    request: Request,
) -> Response {
    let Some(rest) = remote_path(original.path()) else {
        return ApiError::bad("路径无效").into_response();
    };
    // Axum 的 Path<String> 會連同萬用段落一起要求 UTF-8。只解碼伺服器 ID；
    // 後續的路由比較使用一次解碼的投影，但送出的路徑維持原始位元組。
    let Some((raw_id, _)) = raw_relay_parts(original.path()) else {
        return ApiError::bad("路径无效").into_response();
    };
    let Ok(id) = String::from_utf8(crate::discovery::admin::decode_path_once(raw_id.as_bytes()))
    else {
        return ApiError::bad("路径无效").into_response();
    };
    let decoded = crate::discovery::admin::decode_path_once(rest.as_bytes());
    let decoded_path = String::from_utf8_lossy(&decoded);
    if decoded_path
        .split(['/', '\\'])
        .any(|part| matches!(part, "." | ".."))
    {
        return ApiError::bad("路径无效").into_response();
    }
    let query = original.query().map(str::to_string);
    if request
        .headers()
        .get(header::UPGRADE)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.eq_ignore_ascii_case("websocket"))
    {
        return upgrade(state, id, rest, query, request).await;
    }
    let preview = rest.starts_with("preview/");
    let local = if !preview {
        match auth::check(&state, request.headers()) {
            Ok(credential) => Some(credential),
            Err(response) => return response,
        }
    } else {
        None
    };
    let Some((server, secret)) = lookup(&state, &id) else {
        return not_found().into_response();
    };
    if server.disconnected {
        return disconnected(&state, &server);
    }
    if state.servers.is_idle(&server.id) {
        state.servers.wake(&server.id);
    }
    let mut allow_relay_admin = server.relay_admin == Some(true);
    if !allow_relay_admin
        && ((request.method() == Method::PATCH && !memory_guard_patch_blocked(&decoded_path, true))
            || (!allows_service_operation(request.method(), &decoded_path, false)
                && allows_service_operation(request.method(), &decoded_path, true)))
    {
        refresh_info_within(&state, &server, &secret, Duration::from_secs(3)).await;
        allow_relay_admin =
            lookup(&state, &id).is_some_and(|(updated, _)| updated.relay_admin == Some(true));
    }
    if request.method() == Method::PATCH
        && memory_guard_patch_blocked(&decoded_path, allow_relay_admin)
    {
        return relayed(crate::memory_guard::api::denied());
    }
    if is_secret_env_path(&decoded_path) {
        return relayed(crate::secret_env::relay_denied());
    }
    if !allows_service_operation(request.method(), &decoded_path, allow_relay_admin) {
        return relayed(
            (
                StatusCode::FORBIDDEN,
                Json(json!({"error":"服务管理仅在直接连接时可用。","code":"direct_connection_required"})),
            )
                .into_response(),
        );
    }
    let is_info_get =
        !preview && request.method() == Method::GET && decoded_path.trim_matches('/') == "info";
    let target = match &query {
        Some(query) => format!("{}api/v1/{rest}?{query}", server.url),
        None => format!("{}api/v1/{rest}", server.url),
    };
    let Ok(target) = reqwest::Url::parse(&target) else {
        return ApiError::bad("路径无效").into_response();
    };
    let (parts, body) = request.into_parts();
    let client = if parts.method == Method::GET || parts.method == Method::HEAD {
        &state.servers.client
    } else {
        &state.servers.forward_client
    };
    let rewrite_identity = carries_page_identity(&parts.method, &decoded_path);
    let mut outgoing = client.request(parts.method, target);
    for name in &REQUEST_HEADERS {
        if rewrite_identity && *name == header::CONTENT_LENGTH {
            continue;
        }
        if let Some(value) = parts.headers.get(name) {
            outgoing = outgoing.header(name, value);
        }
    }
    if !preview {
        outgoing = outgoing
            .bearer_auth(&secret)
            .header(crate::memory_guard::api::RELAY_HEADER, "1");
        // 頁面的 Origin 不帶過去（那台的來源檢查只收它自己的），標注要知道是哪個頁面打開的（標注腳本只跟它
        // 說話）：本機驗證過的 Origin（上面的 auth::check）改寫在 RELAYED_ORIGIN 裡。頁面自己送來的同名標頭
        // 不轉（不在 REQUEST_HEADERS 裡）；那台只在要憑據的路由看它，見 devproxy.rs 的 opener_of。
        if let Some(origin) = crate::devproxy::origin_of(&parts.headers) {
            outgoing = outgoing.header(crate::devproxy::RELAYED_ORIGIN, origin);
        }
        // 那台記到的憑據都是本機後端的：另帶原裝置識別，那台核對 HTTP 輸入時分得出經這裡的是哪一台。
        if let Some(local) = &local {
            outgoing = outgoing.header(RELAY_DEVICE, relay_device_key(&local.id));
        }
    }
    if parts.headers.contains_key(header::CONTENT_LENGTH)
        || parts.headers.contains_key(header::TRANSFER_ENCODING)
    {
        if rewrite_identity {
            // 與目標後端一般 JSON 路由的 DefaultBodyLimit::max(64 * 1024) 一致，避免無謂緩衝。
            const IDENTITY_BODY_LIMIT: usize = 64 * 1024;
            let Ok(bytes) = axum::body::to_bytes(body, IDENTITY_BODY_LIMIT).await else {
                return ApiError(StatusCode::PAYLOAD_TOO_LARGE, "请求内容过大".into())
                    .into_response();
            };
            let rewritten = if let (Some(local), Ok(mut payload)) =
                (&local, serde_json::from_slice::<Value>(&bytes))
            {
                if scope_relay_identity(&mut payload, &local.id) {
                    serde_json::to_vec(&payload).unwrap_or_else(|_| bytes.to_vec())
                } else {
                    bytes.to_vec()
                }
            } else {
                bytes.to_vec()
            };
            outgoing = outgoing
                .header(header::CONTENT_LENGTH, rewritten.len())
                .body(rewritten);
        } else {
            outgoing = outgoing.body(reqwest::Body::wrap_stream(body.into_data_stream()));
        }
    }
    let response = match outgoing.send().await {
        Ok(response) => response,
        Err(error) => {
            state.servers.note(&server, "offline", Some(reason(&error)));
            return offline(&server);
        }
    };
    if response.status() == StatusCode::UNAUTHORIZED && !preview {
        state.servers.note(&server, "unauthorized", None);
        return unauthorized(&server);
    }
    state.servers.note(&server, "online", None);
    if is_info_get && response.status().is_success() {
        let state_bg = Arc::clone(&state);
        let server_bg = server.clone();
        let secret_bg = secret.clone();
        tokio::spawn(async move {
            let _ = refresh_info_within(&state_bg, &server_bg, &secret_bg, Duration::from_secs(3))
                .await;
        });
    }
    let mut reply = Response::builder().status(response.status());
    for name in &RESPONSE_HEADERS {
        if let Some(value) = response.headers().get(name) {
            reply = reply.header(name, value);
        }
    }
    // 在本機的網頁來源下直接打開時（新分頁、下載），沒有沙盒的頁面讀得到本機存著的憑據。
    if !response
        .headers()
        .contains_key(header::CONTENT_SECURITY_POLICY)
    {
        reply = reply.header(header::CONTENT_SECURITY_POLICY, "sandbox");
    }
    if !response
        .headers()
        .contains_key(header::X_CONTENT_TYPE_OPTIONS)
    {
        reply = reply.header(header::X_CONTENT_TYPE_OPTIONS, "nosniff");
    }
    match reply.body(Body::from_stream(response.bytes_stream())) {
        Ok(reply) => relayed(reply),
        Err(_) => offline(&server),
    }
}

/// 頁面的事件、終端連線（WebSocket）轉到那台。
async fn upgrade(
    state: Arc<AppState>,
    id: String,
    rest: String,
    query: Option<String>,
    request: Request,
) -> Response {
    if !auth::origin_allowed(&state, request.headers()) {
        return ApiError(StatusCode::FORBIDDEN, "网页来源未获允许".into()).into_response();
    }
    // 只轉頁面用到的兩條（事件、終端）。
    let terminal = rest
        .strip_prefix("sessions/")
        .and_then(|rest| rest.strip_suffix("/stream"))
        .is_some_and(|session| !session.is_empty() && !session.contains('/'));
    if rest != "events" && !terminal {
        return not_found().into_response();
    }
    let Some((server, secret)) = lookup(&state, &id) else {
        return not_found().into_response();
    };
    let Ok(url) = socket_url(&server.url, &rest, query.as_deref()) else {
        return ApiError::bad("路径无效").into_response();
    };
    // 頁面的 User-Agent 照樣帶過去：那台會話的「设备」照它寫是什麼裝置（以前沒帶，寫成「未知设备」）。
    let agent = request
        .headers()
        .get(axum::http::header::USER_AGENT)
        .cloned();
    let (mut parts, _) = request.into_parts();
    let socket = match WebSocketUpgrade::from_request_parts(&mut parts, &state).await {
        Ok(socket) => socket,
        Err(rejection) => return rejection.into_response(),
    };
    let Ok(permit) = Arc::clone(&state.connections).try_acquire_owned() else {
        return ApiError(StatusCode::TOO_MANY_REQUESTS, "连接数已达上限".into()).into_response();
    };
    let events = rest == "events";
    socket
        .max_message_size(1 << 20)
        .max_frame_size(1 << 20)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            relay(state, server, secret, url, agent, events, socket).await;
        })
}

fn error_message(code: &str, message: &str) -> Message {
    Message::Text(
        json!({"type":"error","code":code,"message":message})
            .to_string()
            .into(),
    )
}

/// 只認頁面明確回報的開啟狀態；通知、清單更新與連線心跳不會讓未開啟的會話一直保活。
struct RelayPage {
    state: Arc<AppState>,
    id: String,
    events: bool,
    active: bool,
}

fn page_activity(value: &Value, events: bool) -> Option<bool> {
    match value["type"].as_str() {
        Some("visible") if events => Some(
            value["visible"].as_bool() == Some(true)
                && value["session"]
                    .as_str()
                    .is_some_and(|session| !session.is_empty()),
        ),
        Some("presence") if !events => Some(value["active"].as_bool() == Some(true)),
        _ => None,
    }
}

impl RelayPage {
    fn report(&mut self, value: &Value, at: Instant) {
        let active = page_activity(value, self.events);
        if let Some(active) = active {
            if active || self.active {
                self.state.servers.used(&self.id, at);
            }
            self.active = active;
        } else if self.active && value["type"] == "ping" {
            self.state.servers.used(&self.id, at);
        }
    }
}

impl Drop for RelayPage {
    fn drop(&mut self) {
        if self.active {
            self.state.servers.used(&self.id, Instant::now());
        }
    }
}

fn is_team_messages_path(decoded_path: &str) -> bool {
    let mut segments = decoded_path.trim_matches('/').split('/');
    matches!(
        (segments.next(), segments.next(), segments.next(), segments.next()),
        (Some("teams"), Some(id), Some("messages"), None) if !id.is_empty()
    )
}

/// 內容裡可能帶著頁面識別碼（`page`、`ownerKey`）、那台照它核對輸入權的請求：團隊訊息、終端畫面審批作答、
/// 退路卡片按鍵、待發送佇列（排入、修改、刪除、現在插入、重送）、啟動時的信任畫面（hook 審批與 hook 提問依產品決定
/// 不核對輸入權，但同一路由共用改寫不影響）。轉過去之前照本機憑據換成中轉範圍的識別碼，跟會話串流登入時換的一樣
/// （不然經中轉的持有者帶識別碼時對不上自己，反而被擋）。
fn carries_page_identity(method: &Method, decoded_path: &str) -> bool {
    if *method == Method::POST && is_team_messages_path(decoded_path) {
        return true;
    }
    if *method != Method::POST && *method != Method::PUT && *method != Method::DELETE {
        return false;
    }
    let segments: Vec<&str> = decoded_path.trim_matches('/').split('/').collect();
    let named = |at: usize| segments.get(at).is_some_and(|part| !part.is_empty());
    match (method, segments.as_slice()) {
        (&Method::PUT, ["sessions", _, "context-window"]) => named(1),
        (&Method::POST, ["sessions", _, "approvals", _]) => named(1) && named(3),
        (
            &Method::POST,
            ["sessions", _, "screen", "input"]
            | ["sessions", _, "queue"]
            | ["sessions", _, "trust"]
            | ["sessions", _, "trust-hooks"],
        ) => named(1),
        (&Method::PUT | &Method::DELETE, ["sessions", _, "queue", _]) => named(1) && named(3),
        (&Method::POST, ["sessions", _, "queue", _, "send" | "retry"]) => named(1) && named(3),
        (&Method::POST, ["teams", _, "waits", _, "resolve"]) => named(1) && named(3),
        _ => false,
    }
}

/// 經中轉的請求與會話串流帶給那台的原裝置識別：本機憑據的單向雜湊（不洩漏本機的憑據 ID），同一台裝置每次一樣。
/// 那台照它分開經同一台中轉的不同裝置（見 sessions.rs 的 `Relayed`、`Runtime::verify_http_input`）。
pub(crate) fn relay_device_key(local_id: &str) -> String {
    let digest = Sha256::digest(format!("tap-code relay device:{local_id}"));
    format!("{digest:x}")[..32].to_string()
}

/// HTTP 請求帶原裝置識別的標頭（見 `relay_device_key`）。頁面自己送的同名標頭不轉（不在 REQUEST_HEADERS 裡）。
pub const RELAY_DEVICE: &str = "x-tap-code-relay-device";

/// 遠端只會驗證中轉的配對憑據；把頁面的 `page` 與 `ownerKey` 按本機憑據做單向範圍隔離，讓兩個裝置帶同樣識別碼也不會互認，
/// 且 WebSocket 串流與 HTTP 團隊訊息轉送得出一致的識別碼。
fn scope_relay_identity(payload: &mut Value, local_id: &str) -> bool {
    let Some(obj) = payload.as_object_mut() else {
        return false;
    };
    let mut changed = false;
    for field in ["page", "ownerKey"] {
        if let Some(key) = obj
            .get(field)
            .and_then(Value::as_str)
            .and_then(crate::stream::page_key)
        {
            let scoped = Sha256::digest(format!("{local_id}:{field}:{key}"));
            obj.insert(field.to_string(), json!(format!("{scoped:x}")));
            changed = true;
        }
    }
    changed
}

/// 兩頭的訊息照原樣互轉（那台壓縮過的二進位也是，頁面自己解）。頁面的第一則（登入本機）換成那台發的
/// 憑據；那台說憑據失效時改成 `server_unauthorized`，頁面不會因此登出本機。任一頭斷了就關掉另一頭。
async fn relay(
    state: Arc<AppState>,
    server: Server,
    secret: String,
    url: String,
    agent: Option<axum::http::HeaderValue>,
    events: bool,
    socket: WebSocket,
) {
    let (mut page, mut from_page) = socket.split();
    let first = timeout(Duration::from_secs(5), from_page.next()).await;
    let mut auth = match first {
        Ok(Some(Ok(Message::Text(text)))) => {
            serde_json::from_str::<Value>(text.as_str()).unwrap_or(Value::Null)
        }
        _ => return,
    };
    let local = if auth["type"] == "auth" {
        auth["token"]
            .as_str()
            .and_then(|token| state.store.authenticate(token))
    } else {
        None
    };
    let Some(local) = local else {
        let _ = page
            .send(error_message("unauthorized", "访问凭据无效或已被撤销"))
            .await;
        let _ = page.close().await;
        return;
    };
    if !server.disconnected && state.servers.is_idle(&server.id) {
        state.servers.wake(&server.id);
    }
    let mut changes = state.servers.connection_changes.subscribe();
    let unavailable = || lookup(&state, &server.id).is_none_or(|(server, _)| server.disconnected);
    // 主動斷開：沿用既有錯誤代碼，兩種用戶端都不會無限重試或登出本機。
    if unavailable() {
        let _ = page
            .send(error_message(
                "server_disconnected",
                &connection_text(&state, &server),
            ))
            .await;
        let _ = page.close().await;
        return;
    }
    let request = match url.as_str().into_client_request() {
        Ok(mut request) => {
            request.headers_mut().insert(
                crate::memory_guard::api::RELAY_HEADER,
                axum::http::HeaderValue::from_static("1"),
            );
            if let Some(agent) = agent {
                request
                    .headers_mut()
                    .insert(axum::http::header::USER_AGENT, agent);
            }
            request
        }
        Err(_) => return,
    };
    let connected = timeout(
        Duration::from_secs(10),
        tokio_tungstenite::connect_async(request),
    )
    .await;
    let failure = match connected {
        Ok(Ok((remote, _))) => Ok(remote),
        Ok(Err(error)) => Err(error.to_string()),
        Err(_) => Err("连接超时".to_string()),
    };
    let remote = match failure {
        Ok(remote) => remote,
        Err(why) => {
            state.servers.note(&server, "offline", Some(why));
            let message = format!("无法连接服务器「{}」", server.name);
            let _ = page.send(error_message("server_offline", &message)).await;
            let _ = page.close().await;
            return;
        }
    };
    let (mut remote, mut from_remote) = remote.split();
    auth["token"] = json!(secret);
    // 遠端只會驗證中轉的配對憑據。保留本機憑據界線，兩個裝置帶同樣的識別碼也不會互認。
    // 另寫上原本是哪一台裝置與它在本機的名稱：那台的「设备」照它分開經這裡轉過去的各台，寫出經哪台中轉。
    if !events {
        scope_relay_identity(&mut auth, &local.id);
        if let Some(obj) = auth.as_object_mut() {
            obj.insert(
                "relay".into(),
                json!({
                    "device": relay_device_key(&local.id),
                    "name": state.store.credential_name(&local),
                }),
            );
        }
    }
    if remote
        .send(Remote::Text(auth.to_string().into()))
        .await
        .is_err()
    {
        return;
    }
    state.servers.note(&server, "online", None);
    let mut presence = RelayPage {
        state: Arc::clone(&state),
        id: server.id.clone(),
        events,
        active: false,
    };
    let mut tick = tokio::time::interval(Duration::from_secs(20));
    tick.tick().await;
    loop {
        tokio::select! {
            message = from_page.next() => {
                let message = match message {
                    Some(Ok(Message::Text(text))) => {
                        if let Ok(value) = serde_json::from_str::<Value>(text.as_str()) {
                            presence.report(&value, Instant::now());
                        }
                        Remote::Text(text.as_str().into())
                    },
                    Some(Ok(Message::Binary(data))) => Remote::Binary(data),
                    Some(Ok(Message::Ping(_) | Message::Pong(_))) => continue,
                    _ => break,
                };
                if remote.send(message).await.is_err() {
                    break;
                }
            }
            message = from_remote.next() => {
                let message = match message {
                    Some(Ok(Remote::Text(text))) if says_unauthorized(text.as_str()) => {
                        state.servers.note(&server, "unauthorized", None);
                        let _ = page
                            .send(error_message("server_unauthorized", &unauthorized_text(&server)))
                            .await;
                        break;
                    }
                    Some(Ok(Remote::Text(text))) => Message::Text(text.as_str().into()),
                    Some(Ok(Remote::Binary(data))) => Message::Binary(data),
                    Some(Ok(Remote::Ping(_) | Remote::Pong(_) | Remote::Frame(_))) => continue,
                    _ => break,
                };
                if page.send(message).await.is_err() {
                    break;
                }
            }
            _ = tick.tick() => {
                // 頁面登出、本機的憑據被撤銷了：不再轉。順便探一下頁面還在不在（手機切網路時連線不會自己斷）。
                if !state.store.credential_exists(&local.id) {
                    let _ = page
                        .send(error_message("unauthorized", "访问凭据已被撤销"))
                        .await;
                    break;
                }
                // 這段時間裡主動斷開了（可能是另一台裝置按的）：一起斷掉。
                if unavailable() {
                    let _ = page
                        .send(error_message("server_disconnected", &connection_text(&state, &server)))
                        .await;
                    break;
                }
                if page.send(Message::Ping(Default::default())).await.is_err() {
                    break;
                }
            }
            _ = changes.changed() => {
                if unavailable() {
                    let _ = page.send(error_message("server_disconnected", &connection_text(&state, &server))).await;
                    break;
                }
            }
        }
    }
    let _ = page.close().await;
    let _ = remote.close().await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_relay_becomes_idle_after_five_minutes_even_when_its_list_is_polled() {
        let servers = Servers::default();
        let start = Instant::now();
        servers.track("remote", start);
        servers.track("remote", start + Duration::from_secs(299));
        assert!(servers
            .expire_idle(start + Duration::from_secs(299))
            .is_empty());
        assert_eq!(servers.expire_idle(start + IDLE_AFTER), ["remote"]);
        assert!(servers.is_idle("remote"));
        assert!(servers.idle_deadline().is_none());
        let health = servers.idle_health("remote").unwrap();
        assert_eq!(health.state, "disconnected");
        assert_eq!(health.error.as_deref(), Some(IDLE_TEXT));
    }

    #[test]
    fn an_open_page_on_another_device_keeps_the_relay_connected() {
        let servers = Servers::default();
        let start = Instant::now();
        servers.track("remote", start);
        // 第一個頁面離開後，另一個頁面的在眼前回報仍會更新最後使用時刻。
        servers.used("remote", start + Duration::from_secs(200));
        servers.used("remote", start + Duration::from_secs(490));
        assert!(servers
            .expire_idle(start + Duration::from_secs(500))
            .is_empty());
        assert_eq!(
            servers.idle_deadline(),
            Some(start + Duration::from_secs(790))
        );
        assert_eq!(
            servers.expire_idle(start + Duration::from_secs(790)),
            ["remote"]
        );
    }

    #[test]
    fn only_explicit_reconnection_resumes_an_idle_relay() {
        let servers = Servers::default();
        let start = Instant::now();
        servers.track("remote", start);
        servers.expire_idle(start + IDLE_AFTER);
        // 舊心跳、背景重讀與已在途中的回應都不能自行重連。
        servers.used("remote", start + IDLE_AFTER + Duration::from_secs(1));
        servers.track("remote", start + IDLE_AFTER + Duration::from_secs(2));
        assert!(servers.is_idle("remote"));
        servers.resume("remote", start + IDLE_AFTER + Duration::from_secs(3));
        assert!(!servers.is_idle("remote"));
        assert!(servers
            .expire_idle(start + IDLE_AFTER + Duration::from_secs(302))
            .is_empty());
        assert_eq!(
            servers.expire_idle(start + IDLE_AFTER + Duration::from_secs(303)),
            ["remote"]
        );
    }

    #[test]
    fn on_demand_wake_resumes_an_idle_relay_and_bumps_revision() {
        let servers = Servers::default();
        let start = Instant::now();
        servers.track("remote", start);
        servers.expire_idle(start + IDLE_AFTER);
        assert!(servers.is_idle("remote"));
        let before = servers.revision();
        servers.wake("remote");
        assert!(!servers.is_idle("remote"));
        assert!(servers.idle_health("remote").is_none());
        assert!(servers.revision() > before);
    }

    #[test]
    fn only_open_foreground_sessions_count_as_relay_use() {
        assert_eq!(
            page_activity(
                &json!({"type":"visible","visible":true,"session":"session"}),
                true
            ),
            Some(true)
        );
        for report in [
            json!({"type":"visible","visible":true,"session":null}),
            json!({"type":"visible","visible":true,"session":""}),
            json!({"type":"visible","visible":false,"session":"session"}),
        ] {
            assert_eq!(page_activity(&report, true), Some(false));
        }
        for report in [
            json!({"type":"ping"}),
            json!({"type":"follow","id":"session"}),
            json!({"type":"sessions"}),
        ] {
            assert_eq!(page_activity(&report, true), None);
        }
        assert_eq!(
            page_activity(&json!({"type":"presence","active":true}), false),
            Some(true)
        );
        assert_eq!(
            page_activity(&json!({"type":"presence","active":false}), false),
            Some(false)
        );
        assert_eq!(
            page_activity(&json!({"type":"presence","active":true}), true),
            None
        );
    }

    #[test]
    fn an_address_keeps_only_where_the_server_is() {
        assert_eq!(
            parse_address(" https://tap.example.com ").unwrap(),
            ("https://tap.example.com/".to_string(), None)
        );
        assert_eq!(
            parse_address("http://100.64.0.2:3001/tap?x=1").unwrap().0,
            "http://100.64.0.2:3001/tap/"
        );
        // 會話頁的網址：# 後面不是配對碼。
        assert_eq!(
            parse_address("https://tap.example.com/#/s/abc").unwrap(),
            ("https://tap.example.com/".to_string(), None)
        );
    }

    #[test]
    fn a_pairing_link_carries_its_code() {
        assert_eq!(
            parse_address("https://tap.example.com/#/pair/0123abcd").unwrap(),
            (
                "https://tap.example.com/".to_string(),
                Some("0123abcd".to_string())
            )
        );
    }

    #[test]
    fn an_address_must_be_a_full_web_address() {
        for input in [
            "",
            "tap.example.com",
            "ftp://tap.example.com",
            "https://user:pass@tap.example.com",
        ] {
            assert!(parse_address(input).is_err(), "{input}");
        }
    }

    #[test]
    fn a_forwarded_path_stays_under_the_api() {
        assert_eq!(
            remote_path("/api/v1/servers/abc/api/sessions/x/transcript").as_deref(),
            Some("sessions/x/transcript")
        );
        assert_eq!(remote_path("/api/v1/servers/abc/api/").as_deref(), None);
        for escape in [
            "/api/v1/servers/abc/api/../healthz",
            "/api/v1/servers/abc/api/sessions/%2e%2e/%2E%2E/healthz",
            "/api/v1/servers/abc/api/./info",
        ] {
            assert_eq!(remote_path(escape), None, "{escape}");
        }
    }

    #[test]
    fn sockets_follow_the_server_scheme() {
        assert_eq!(
            socket_url("https://tap.example.com/", "events", None).unwrap(),
            "wss://tap.example.com/api/v1/events"
        );
        assert_eq!(
            socket_url("http://127.0.0.1:3001/", "sessions/a/stream", Some("x=1")).unwrap(),
            "ws://127.0.0.1:3001/api/v1/sessions/a/stream?x=1"
        );
    }

    #[test]
    fn only_the_servers_own_rejection_counts_as_unauthorized() {
        assert!(says_unauthorized(
            r#"{"type":"error","code":"unauthorized","message":"访问凭据无效或已被撤销"}"#
        ));
        // 別種訊息裡出現這個字不算。
        assert!(!says_unauthorized(
            r#"{"type":"page","code":"unauthorized"}"#
        ));
        assert!(!says_unauthorized(
            r#"{"type":"error","code":"unauthorized""#
        ));
        assert!(!says_unauthorized(r#"{"type":"sessions","sessions":[]}"#));
    }

    #[test]
    fn waiting_counts_what_the_page_counts() {
        let running = |extra: Value| {
            let mut session = json!({"status":"running","hiddenAt":null,"parent":null});
            for (key, value) in extra.as_object().unwrap() {
                session[key] = value.clone();
            }
            session
        };
        let sessions = json!([
            running(json!({"approval":{"id":"a"}})),
            running(json!({"cli":{"state":"waiting"}})),
            running(json!({"activity":{"attention":{"title":"Claude Code","message":"需要你批准"}}})),
            // 閒置一陣子的「等你輸入」不算；結束了、隱藏的、附屬終端都不算。
            running(json!({"activity":{"attention":{"message":"Claude is waiting for your input"}}})),
            {"status":"exited","approval":{"id":"b"}},
            running(json!({"hiddenAt":1,"approval":{"id":"c"}})),
            running(json!({"parent":"s1","cli":{"state":"waiting"}})),
            running(json!({})),
        ]);
        assert_eq!(count_waiting(&sessions), 3);
        assert_eq!(count_waiting(&json!({"error":"x"})), 0);
    }

    #[test]
    fn only_the_first_label_of_a_host_name() {
        assert_eq!(short_host("macbook.tail1a2b3c.ts.net"), "macbook");
        assert_eq!(short_host("VM-08ad1a43"), "VM-08ad1a43");
        assert_eq!(short_host(".local"), ".local");
    }

    #[test]
    fn the_device_name_fits_the_servers_limits() {
        let name = device_name();
        assert!(name.chars().count() <= 60, "{name}");
        assert!(name.len() <= 100, "{name}");
    }

    #[test]
    fn relay_scopes_team_message_identity_identically_to_stream_auth() {
        assert!(is_team_messages_path("teams/t_1/messages"));
        assert!(is_team_messages_path("/teams/t_1/messages/"));
        assert!(!is_team_messages_path("teams//messages"));
        assert!(!is_team_messages_path("teams/t_1/tasks"));
        assert!(!is_team_messages_path("teams/t_1/messages/extra"));

        let mut ws_auth = json!({ "type": "auth", "page": "tab_1", "ownerKey": "dev_1" });
        let mut http_body = json!({ "text": "你好", "page": "tab_1", "ownerKey": "dev_1" });
        let mut other_local = json!({ "text": "你好", "page": "tab_1", "ownerKey": "dev_1" });
        assert!(scope_relay_identity(&mut ws_auth, "local-cred-a"));
        assert!(scope_relay_identity(&mut http_body, "local-cred-a"));
        assert!(scope_relay_identity(&mut other_local, "local-cred-b"));

        assert_eq!(ws_auth["page"], http_body["page"]);
        assert_eq!(ws_auth["ownerKey"], http_body["ownerKey"]);
        assert_ne!(http_body["page"], json!("tab_1"));
        assert_ne!(http_body["page"], other_local["page"]);
        assert_ne!(http_body["ownerKey"], other_local["ownerKey"]);
    }

    #[test]
    fn relay_rewrites_the_identity_of_every_request_that_checks_input_control() {
        // 那台照內容裡的 page／ownerKey 核對輸入權的請求，都要換成中轉範圍的識別碼（跟會話串流一致）。
        for (method, path) in [
            (Method::POST, "teams/t_1/messages"),
            (Method::POST, "sessions/s1/approvals/a1"),
            (Method::POST, "sessions/s1/screen/input"),
            (Method::POST, "sessions/s1/queue"),
            (Method::PUT, "sessions/s1/context-window"),
            (Method::PUT, "sessions/s1/queue/q1"),
            (Method::DELETE, "sessions/s1/queue/q1"),
            (Method::POST, "sessions/s1/queue/q1/send"),
            (Method::POST, "/sessions/s1/queue/q1/retry/"),
            (Method::POST, "sessions/s1/trust"),
            (Method::POST, "sessions/s1/trust-hooks"),
            (Method::POST, "teams/t_1/waits/D1/resolve"),
        ] {
            assert!(carries_page_identity(&method, path), "{method} {path}");
        }
        for (method, path) in [
            (Method::GET, "sessions/s1/queue"),
            (Method::DELETE, "sessions/s1/queue"),
            (Method::POST, "sessions//queue"),
            (Method::POST, "sessions/s1/queue/q1/extra"),
            (Method::POST, "sessions/s1/terminate"),
            (Method::POST, "sessions/s1/files"),
            (Method::PUT, "teams/t_1/messages"),
            (Method::GET, "teams/t_1/waits/D1/resolve"),
            (Method::POST, "teams//waits/D1/resolve"),
        ] {
            assert!(!carries_page_identity(&method, path), "{method} {path}");
        }
        // 原裝置識別：同一把本機憑據每次一樣、不同憑據不同；是會話串流收的識別碼格式，看不出本機的憑據 ID。
        let key = relay_device_key("local-cred-a");
        assert_eq!(key, relay_device_key("local-cred-a"));
        assert_ne!(key, relay_device_key("local-cred-b"));
        assert_eq!(crate::stream::page_key(&key).as_deref(), Some(key.as_str()));
        assert!(!key.contains("local-cred-a"));
    }

    #[tokio::test]
    async fn refresh_pool_capabilities_updates_pre_upgrade_or_idle_servers() {
        use axum::{routing::get, Router};
        use std::sync::atomic::AtomicUsize;

        let hits = Arc::new(AtomicUsize::new(0));
        let hits_route = Arc::clone(&hits);
        let remote = Router::new().route(
            "/api/v1/info",
            get(move || {
                let hits_route = Arc::clone(&hits_route);
                async move {
                    hits_route.fetch_add(1, Ordering::SeqCst);
                    Json(json!({
                        "backendId": "remote-bid-1",
                        "name": "linux-worker",
                        "version": "0.6.0",
                        "capabilities": {
                            "kernelPool": true,
                            "kernelPoolReverse": true,
                        }
                    }))
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let serve_task = tokio::spawn(async move {
            let _ = axum::serve(listener, remote).await;
        });

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let legacy = Server {
            id: "srv-legacy".into(),
            name: "linux-worker".into(),
            url: format!("http://{addr}/"),
            host: None,
            version: Some("0.4.0".into()),
            backend_id: None,
            device: Some("dev-1".into()),
            created_at: 1000,
            disconnected: false,
            icon: None,
            os: Some("linux".into()),
            arch: Some("x86_64".into()),
            remote_name: None,
            remote_icon: None,
            kernel_pool: None,
            kernel_pool_reverse: None,
            relay_admin: None,
        };
        state
            .store
            .put_server(
                &legacy.id,
                &serde_json::to_string(&legacy).unwrap(),
                "secret-tok",
            )
            .unwrap();
        // 模擬中轉處於 5 分鐘閒置休眠狀態：按需刷新仍須補齊反向通道能力。
        state.servers.usage.lock().unwrap().insert(
            legacy.id.clone(),
            RelayUse {
                last_used: Instant::now() - Duration::from_secs(600),
                idle: true,
            },
        );

        refresh_pool_capabilities(&state).await;
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        let updated = stored(&state).unwrap();
        assert_eq!(updated.len(), 1);
        assert_eq!(updated[0].backend_id.as_deref(), Some("remote-bid-1"));
        assert_eq!(updated[0].kernel_pool, Some(true));
        assert_eq!(updated[0].kernel_pool_reverse, Some(true));

        // 已具備 backendId 與 kernelPoolReverse 時不再重問 /info。
        refresh_pool_capabilities(&state).await;
        assert_eq!(hits.load(Ordering::SeqCst), 1);

        serve_task.abort();
    }

    #[test]
    fn relay_headers_and_auth_rewrite_preserve_compression_and_acquire_flags() {
        assert!(REQUEST_HEADERS.contains(&header::ACCEPT_ENCODING));
        assert!(RESPONSE_HEADERS.contains(&header::CONTENT_ENCODING));
        assert!(RESPONSE_HEADERS.contains(&header::VARY));
        assert!(!RESPONSE_HEADERS.contains(&header::SET_COOKIE));

        let mut ws_auth = json!({
            "type": "auth",
            "token": "local-tok",
            "acquire": true,
            "deflate": true,
            "page": "tab_1",
            "ownerKey": "dev_1"
        });
        assert!(scope_relay_identity(&mut ws_auth, "local-cred-a"));
        assert_eq!(ws_auth["acquire"], json!(true));
        assert_eq!(ws_auth["deflate"], json!(true));
    }

    #[tokio::test]
    async fn probe_requests_and_decodes_gzip_sessions_and_deduplicates_concurrent_probes() {
        use axum::{http::HeaderMap, routing::get, Router};
        use flate2::{write::GzEncoder, Compression};
        use std::io::Write as _;
        use std::sync::atomic::AtomicUsize;

        let hits = Arc::new(AtomicUsize::new(0));
        let hits_route = Arc::clone(&hits);
        let remote = Router::new().route(
            "/api/v1/sessions",
            get(move |headers: HeaderMap| {
                let hits_route = Arc::clone(&hits_route);
                async move {
                    hits_route.fetch_add(1, Ordering::SeqCst);
                    tokio::time::sleep(Duration::from_millis(80)).await;
                    let accepts_gzip = headers
                        .get(header::ACCEPT_ENCODING)
                        .and_then(|v| v.to_str().ok())
                        .is_some_and(|v| v.contains("gzip"));
                    assert!(accepts_gzip, "probe 應帶 Accept-Encoding: gzip");
                    let payload = serde_json::to_vec(&json!([
                        {"status": "running", "hiddenAt": null, "parent": null, "cli": {"state": "waiting"}},
                        {"status": "running", "hiddenAt": null, "parent": null, "cli": {"state": "idle"}}
                    ]))
                    .unwrap();
                    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
                    encoder.write_all(&payload).unwrap();
                    let compressed = encoder.finish().unwrap();
                    (
                        [
                            (header::CONTENT_TYPE, "application/json"),
                            (header::CONTENT_ENCODING, "gzip"),
                        ],
                        compressed,
                    )
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let serve_task = tokio::spawn(async move {
            let _ = axum::serve(listener, remote).await;
        });

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let srv = Server {
            id: "srv-gzip".into(),
            name: "gzip-node".into(),
            url: format!("http://{addr}/"),
            host: None,
            version: Some("0.6.0".into()),
            backend_id: Some("bid-gzip".into()),
            device: Some("dev".into()),
            created_at: 1000,
            disconnected: false,
            icon: None,
            os: Some("linux".into()),
            arch: Some("x86_64".into()),
            remote_name: None,
            remote_icon: None,
            kernel_pool: Some(true),
            kernel_pool_reverse: Some(true),
            relay_admin: None,
        };
        state
            .store
            .put_server(&srv.id, &serde_json::to_string(&srv).unwrap(), "tok")
            .unwrap();

        let results = futures_util::future::join_all((0..6).map(|_| list(&state))).await;
        for res in results {
            let items = res.unwrap();
            let entry = items.iter().find(|i| i["id"] == "srv-gzip").unwrap();
            assert_eq!(entry["state"], "online");
            assert_eq!(entry["waiting"], 1);
        }
        assert_eq!(
            hits.load(Ordering::SeqCst),
            1,
            "併發 list() 探測同一伺服器時應合併為單次遠端請求"
        );

        serve_task.abort();
    }

    #[tokio::test]
    async fn probe_follower_gets_fresh_result_when_initial_caller_cancels() {
        use axum::{routing::get, Router};
        use std::sync::atomic::AtomicUsize;

        let hits = Arc::new(AtomicUsize::new(0));
        let hits_route = Arc::clone(&hits);
        let started = Arc::new(tokio::sync::Notify::new());
        let started_route = Arc::clone(&started);
        let remote = Router::new().route(
            "/api/v1/sessions",
            get(move || {
                let hits_route = Arc::clone(&hits_route);
                let started_route = Arc::clone(&started_route);
                async move {
                    hits_route.fetch_add(1, Ordering::SeqCst);
                    started_route.notify_waiters();
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    Json(json!([
                        {"status": "running", "hiddenAt": null, "parent": null, "cli": {"state": "waiting"}},
                        {"status": "running", "hiddenAt": null, "parent": null, "cli": {"state": "waiting"}}
                    ]))
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let serve_task = tokio::spawn(async move {
            let _ = axum::serve(listener, remote).await;
        });

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let srv = Server {
            id: "srv-cancel".into(),
            name: "cancel-node".into(),
            url: format!("http://{addr}/"),
            host: None,
            version: Some("0.6.0".into()),
            backend_id: Some("bid-cancel".into()),
            device: Some("dev".into()),
            created_at: 1000,
            disconnected: false,
            icon: None,
            os: Some("linux".into()),
            arch: Some("x86_64".into()),
            remote_name: None,
            remote_icon: None,
            kernel_pool: Some(true),
            kernel_pool_reverse: Some(true),
            relay_admin: None,
        };
        state
            .store
            .put_server(&srv.id, &serde_json::to_string(&srv).unwrap(), "tok")
            .unwrap();
        // 先放入過期的舊狀態（offline / waiting=0），驗證帶頭請求中斷時跟隨者不會拿到舊值或 unknown。
        state.servers.health.lock().unwrap().insert(
            srv.id.clone(),
            Health {
                state: "offline",
                error: Some("旧错误".into()),
            },
        );
        state
            .servers
            .waiting
            .lock()
            .unwrap()
            .insert(srv.id.clone(), 0);
        state
            .servers
            .probed
            .lock()
            .unwrap()
            .insert(srv.id.clone(), 0);

        let notified = started.notified();
        let state_leader = Arc::clone(&state);
        let leader = tokio::spawn(async move { list(&state_leader).await });
        notified.await;

        let state_follower = Arc::clone(&state);
        let follower = tokio::spawn(async move { list(&state_follower).await });
        tokio::time::sleep(Duration::from_millis(20)).await;

        // 模擬第一個請求的用戶端中途斷線。
        leader.abort();
        let _ = leader.await;

        let items = follower.await.unwrap().unwrap();
        let entry = items.iter().find(|i| i["id"] == "srv-cancel").unwrap();
        assert_eq!(
            entry["state"], "online",
            "帶頭探測中斷後，跟隨請求仍須取得實際探測結果而非舊狀態或 unknown"
        );
        assert_eq!(entry["waiting"], 2);

        serve_task.abort();
    }

    #[tokio::test]
    async fn listen_reprobes_after_inflight_probe_when_notice_arrives_and_coalesces_bursts() {
        use axum::{body::Body, response::Response, routing::get, Router};
        use std::sync::atomic::AtomicUsize;

        let session_hits = Arc::new(AtomicUsize::new(0));
        let remote_waiting = Arc::new(AtomicUsize::new(0));
        let probe1_started = Arc::new(tokio::sync::Notify::new());
        let allow_probe1_finish = Arc::new(tokio::sync::Notify::new());
        let sse_connected = Arc::new(tokio::sync::Notify::new());
        let (sse_tx, sse_rx) = tokio::sync::mpsc::unbounded_channel::<String>();
        let sse_rx = Arc::new(tokio::sync::Mutex::new(Some(sse_rx)));

        let hits_r = Arc::clone(&session_hits);
        let waiting_r = Arc::clone(&remote_waiting);
        let p1_started_r = Arc::clone(&probe1_started);
        let p1_finish_r = Arc::clone(&allow_probe1_finish);
        let sse_conn_r = Arc::clone(&sse_connected);
        let sse_rx_r = Arc::clone(&sse_rx);

        let remote = Router::new()
            .route(
                "/api/v1/info",
                get(|| async {
                    Json(json!({
                        "version": "0.6.0",
                        "backendId": "bid-notice",
                        "kernelPool": true,
                        "kernelPoolReverse": true
                    }))
                }),
            )
            .route(
                "/api/v1/sessions",
                get(move || {
                    let hits_r = Arc::clone(&hits_r);
                    let waiting_r = Arc::clone(&waiting_r);
                    let p1_started_r = Arc::clone(&p1_started_r);
                    let p1_finish_r = Arc::clone(&p1_finish_r);
                    async move {
                        let call_no = hits_r.fetch_add(1, Ordering::SeqCst) + 1;
                        // 遠端在收到請求當下先讀取目前的會話狀態；第一筆請求傳回在途期間的舊值 0。
                        let snapshot_waiting = waiting_r.load(Ordering::SeqCst);
                        if call_no == 1 {
                            let finish_waiter = p1_finish_r.notified();
                            p1_started_r.notify_waiters();
                            finish_waiter.await;
                        }
                        let entries: Vec<Value> = (0..snapshot_waiting)
                            .map(|_| {
                                json!({
                                    "status": "running",
                                    "hiddenAt": null,
                                    "parent": null,
                                    "cli": {"state": "waiting"}
                                })
                            })
                            .collect();
                        Json(Value::Array(entries))
                    }
                }),
            )
            .route(
                "/api/v1/push/stream",
                get(move || {
                    let sse_conn_r = Arc::clone(&sse_conn_r);
                    let sse_rx_r = Arc::clone(&sse_rx_r);
                    async move {
                        let rx = sse_rx_r.lock().await.take().expect("single SSE listener");
                        sse_conn_r.notify_waiters();
                        let body = Body::from_stream(futures_util::stream::unfold(
                            rx,
                            |mut rx| async move {
                                rx.recv()
                                    .await
                                    .map(|chunk| (Ok::<_, std::convert::Infallible>(chunk), rx))
                            },
                        ));
                        Response::builder()
                            .header(header::CONTENT_TYPE, "text/event-stream")
                            .body(body)
                            .unwrap()
                    }
                }),
            );

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let serve_task = tokio::spawn(async move {
            let _ = axum::serve(listener, remote).await;
        });

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        let srv = Server {
            id: "srv-notice".into(),
            name: "notice-node".into(),
            url: format!("http://{addr}/"),
            host: None,
            version: Some("0.6.0".into()),
            backend_id: Some("bid-notice".into()),
            device: Some("dev".into()),
            created_at: 1000,
            disconnected: false,
            icon: None,
            os: Some("linux".into()),
            arch: Some("x86_64".into()),
            remote_name: None,
            remote_icon: None,
            kernel_pool: Some(true),
            kernel_pool_reverse: Some(true),
            relay_admin: None,
        };
        state
            .store
            .put_server(&srv.id, &serde_json::to_string(&srv).unwrap(), "tok")
            .unwrap();

        let sse_ready = sse_connected.notified();
        let listen_state = Arc::clone(&state);
        let listen_id = srv.id.clone();
        let listen_task = tokio::spawn(async move {
            listen(listen_state, listen_id).await;
        });
        sse_ready.await;

        // 啟動第一筆探測並停在途（此時遠端 waiting=0）。
        let p1_ready = probe1_started.notified();
        let list_state = Arc::clone(&state);
        let inflight_list = tokio::spawn(async move { list(&list_state).await });
        p1_ready.await;

        // 探測在途期間，遠端變為 3 個待處理會話並推送通知。
        remote_waiting.store(3, Ordering::SeqCst);
        sse_tx
            .send("data: {\"kind\":\"waiting\",\"sessionId\":\"s1\",\"title\":\"t\"}\n\n".into())
            .unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;

        // 放行在途的舊探測。
        allow_probe1_finish.notify_waiters();
        let _ = inflight_list.await.unwrap().unwrap();

        // 等待補探測收斂：待處理數必須更新為 3，不可停在在途探測的舊值 0。
        let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
        while state.servers.waiting_total() != 3 && tokio::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        assert_eq!(
            state.servers.waiting_total(),
            3,
            "探測在途期間收到通知後，完成後須補探測一次以更新 waiting 數"
        );

        // 連續 20 筆通知爆發：應合併為少量請求，不可每筆通知各發一次 HTTP 請求。
        let hits_before_burst = session_hits.load(Ordering::SeqCst);
        for n in 1..=20 {
            remote_waiting.store(3 + n, Ordering::SeqCst);
            sse_tx
                .send(format!(
                    "data: {{\"kind\":\"waiting\",\"sessionId\":\"s{n}\",\"title\":\"t\"}}\n\n"
                ))
                .unwrap();
        }
        let burst_deadline = tokio::time::Instant::now() + Duration::from_millis(600);
        while state.servers.waiting_total() != 23 && tokio::time::Instant::now() < burst_deadline {
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
        let burst_requests = session_hits.load(Ordering::SeqCst) - hits_before_burst;
        assert_eq!(state.servers.waiting_total(), 23);
        assert!(
            burst_requests <= 4,
            "連續 20 筆通知應合併為少量探測請求，實際發出 {burst_requests} 次"
        );

        listen_task.abort();
        serve_task.abort();
    }

    #[tokio::test]
    async fn probe_enforces_hard_timeout_when_headers_or_body_stall_and_never_returns_unknown_on_cancel(
    ) {
        use tokio::io::AsyncWriteExt as _;

        // 1. 尚無任何歷史健康狀態（health 為空）時，帶頭請求斷線，跟隨者仍須取得真實探測結果而非 unknown。
        let started = Arc::new(tokio::sync::Notify::new());
        let started_r = Arc::clone(&started);
        let remote = axum::Router::new().route(
            "/api/v1/sessions",
            axum::routing::get(move || {
                let started_r = Arc::clone(&started_r);
                async move {
                    started_r.notify_waiters();
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    Json(json!([
                        {"status": "running", "hiddenAt": null, "parent": null, "cli": {"state": "waiting"}}
                    ]))
                }
            }),
        );
        let ok_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ok_addr = ok_listener.local_addr().unwrap();
        let ok_serve = tokio::spawn(async move {
            let _ = axum::serve(ok_listener, remote).await;
        });

        let dir = tempfile::tempdir().unwrap();
        let state = AppState::for_test(dir.path());
        state.servers.probe_timeout_ms.store(150, Ordering::Relaxed);

        let mk_server = |id: &str, url: String| Server {
            id: id.into(),
            name: id.into(),
            url,
            host: None,
            version: Some("0.6.0".into()),
            backend_id: Some(format!("bid-{id}")),
            device: Some("dev".into()),
            created_at: 1000,
            disconnected: false,
            icon: None,
            os: Some("linux".into()),
            arch: Some("x86_64".into()),
            remote_name: None,
            remote_icon: None,
            kernel_pool: Some(true),
            kernel_pool_reverse: Some(true),
            relay_admin: None,
        };

        let cold_srv = mk_server("srv-cold-cancel", format!("http://{ok_addr}/"));
        state
            .store
            .put_server(
                &cold_srv.id,
                &serde_json::to_string(&cold_srv).unwrap(),
                "tok",
            )
            .unwrap();
        let notified = started.notified();
        let s1 = Arc::clone(&state);
        let c1 = cold_srv.clone();
        let leader = tokio::spawn(async move { probe(&s1, &c1).await });
        notified.await;
        let s2 = Arc::clone(&state);
        let c2 = cold_srv.clone();
        let follower = tokio::spawn(async move { probe(&s2, &c2).await });
        tokio::time::sleep(Duration::from_millis(15)).await;
        leader.abort();
        let _ = leader.await;
        let follower_health = follower.await.unwrap();
        assert_eq!(follower_health.state, "online");
        assert_eq!(
            state.servers.waiting.lock().unwrap().get(&cold_srv.id),
            Some(&1)
        );
        ok_serve.abort();

        // 2. 接受連線後完全不回應標頭：必須在時限內以 offline 超時返回，不會一直等待。
        let silent_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let silent_addr = silent_listener.local_addr().unwrap();
        let silent_task = tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((socket, _)) = silent_listener.accept().await {
                held.push(socket);
            }
        });
        let silent_srv = mk_server("srv-silent", format!("http://{silent_addr}/"));
        state
            .store
            .put_server(
                &silent_srv.id,
                &serde_json::to_string(&silent_srv).unwrap(),
                "tok",
            )
            .unwrap();
        state.servers.forget();
        let h_silent = tokio::time::timeout(Duration::from_secs(2), probe(&state, &silent_srv))
            .await
            .expect("標頭卡住的探測必須受時間上限保護");
        assert_eq!(h_silent.state, "offline");
        assert_eq!(h_silent.error.as_deref(), Some("连接超时"));
        silent_task.abort();

        // 3. 立即回傳 200 OK 標頭但回應內容持續滴水未結束：同樣受總時間上限保護，不得卡死或誤判 online。
        let drip_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let drip_addr = drip_listener.local_addr().unwrap();
        let drip_task = tokio::spawn(async move {
            while let Ok((mut socket, _)) = drip_listener.accept().await {
                tokio::spawn(async move {
                    let _ = socket
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n",
                        )
                        .await;
                    loop {
                        tokio::time::sleep(Duration::from_millis(30)).await;
                        if socket.write_all(b"1\r\n \r\n").await.is_err() {
                            break;
                        }
                    }
                });
            }
        });
        let drip_srv = mk_server("srv-drip", format!("http://{drip_addr}/"));
        state
            .store
            .put_server(
                &drip_srv.id,
                &serde_json::to_string(&drip_srv).unwrap(),
                "tok",
            )
            .unwrap();
        state.servers.forget();
        let h_drip = tokio::time::timeout(Duration::from_secs(2), probe(&state, &drip_srv))
            .await
            .expect("回應內容持續未完成的探測必須受時間上限保護");
        assert_eq!(h_drip.state, "offline");
        assert_eq!(h_drip.error.as_deref(), Some("连接超时"));
        drip_task.abort();
    }
}
