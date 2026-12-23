//! 附近連線的專用 TLS 1.3 監聽器、埠預留、DNS-SD 公告接線、世代取消訊號與生命週期切換。
//!
//! 職責邊界：
//! - 設定儲存、SQLite `connection_guidance.v1` CAS 與設定鎖由 `discovery::admin`、`discovery::settings`、
//!   `storage::Store` 統一擁有；本模組實作 `admin::Runtime` 與 `admin::Prepared`。
//! - 連線接受後的名額限制、握手／標頭／閒置逾時與 `ConnectInfo<Ingress>`／`Link` 注入由
//!   `http::nearby::Limits`、`Link::accept`、`serve_socket` 統一擁有；本模組於 accept 後建立 `Link`
//!   並傳入未 poll 的 TLS 1.3 握手 future 與 `CancelableIo`。
//! - 依 `system::ephemeral_port_range()` 避開系統臨時埠進行有界初次選埠；記住的埠被占用絕不偷換，
//!   僅明示 `reselectPort: true` 才另選並持久化於重啟沿用；強制 `bind → CAS → listen → register` 順序，
//!   部分失敗立即撤銷並進入安全關閉。
//! - 停用、換址、換卡、喚醒或明示換鑰時立即透過世代取消訊號與 `CancelableIo` 中斷既有 HTTP 與事件／終端
//!   兩條已升級 WS，撤銷舊 DNS-SD 公告，並使舊世代未完成的配對無法再 `claim`／`collect`。
//! - 同鑰續簽（獨立 `renew_if_due` 或啟動／排程觸發）與只改 `instanceName` 時原位保留既有連線與監聽世代，
//!   確保 token、狀態與 `GenerationRegistry` 三者一致。

use crate::{
    discovery::{
        admin::{
            self, Admin, Effective, Interface, Prepared, Runtime as AdminRuntime, SettingsGuard,
        },
        bonjour::{
            default_instance_name, suffixed_instance_name, ActiveAnnouncement, Advertiser,
            AnnounceError, Announcement, AnnouncementHealth, NetworkWatcher, WatchEvent,
            DEFAULT_RECHECK_INTERVAL, LOCAL_NETWORK_PERMISSION_MSG,
        },
        ingress::{Entry, Ingress},
        settings::{NearbyPatch, Settings},
        tls::{
            random_service_host, validate_service_host, CertSan, LoadedKeyMaterial, ParsedCertInfo,
            StagedCertRenewal, StagedGeneration, TlsKeyStore,
        },
    },
    http::nearby::{Limits, Link},
    storage::Store,
};
use axum::{
    http::{uri::Authority, StatusCode},
    Router,
};
use rand::Rng;
use socket2::{Domain, Protocol, SockRef, Socket, Type};
#[cfg(unix)]
use std::os::fd::AsRawFd;
use std::{
    collections::{BTreeSet, HashMap},
    future::Future,
    io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, SocketAddrV6},
    path::PathBuf,
    pin::Pin,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex, OnceLock, RwLock, Weak,
    },
    task::{Context as TaskContext, Poll},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::TcpListener,
    runtime::Handle,
    sync::{mpsc, watch, Notify},
    task::JoinHandle,
};
use tokio_rustls::TlsAcceptor;

/// 非特權連接埠下界。
const MIN_UNPRIVILEGED_PORT: u16 = 1024;
/// 初次選埠／重選埠的有界隨機嘗試次數。
const MAX_PORT_PICK_ATTEMPTS: usize = 128;
/// 舊世代失效標記在記憶體中保留的最短時間（15 分鐘，涵蓋配對 5 分鐘有效與寬限期）。
const RETIRED_GENERATION_TTL_MS: u64 = 15 * 60 * 1000;
/// `accept` 發生系統錯誤（如 EMFILE）時的退避間隔，避免空轉佔滿 CPU。
const ACCEPT_ERROR_BACKOFF: Duration = Duration::from_millis(50);
/// 重新綁定本實例剛放掉的埠時，應對非同步收尾與子程序 `fork`–`exec` 視窗的最大重試時間。
const OWN_PORT_REBIND_RETRY_MAX: Duration = Duration::from_secs(1);
/// 重新綁定本實例剛放掉的埠時的單次重試間隔。
const OWN_PORT_REBIND_RETRY_STEP: Duration = Duration::from_millis(50);
/// 記錄本實例最近釋放埠號的保留上限（用於清理過期項目）。
const RECENT_PORT_RELEASE_TTL: Duration = Duration::from_secs(5);
/// 持續失敗時的預設指數退避基準（5 秒起，每次失敗加倍至上限 5 分鐘）。
const DEFAULT_BACKOFF_BASE: Duration = Duration::from_secs(5);
/// 指數退避上限（5 分鐘）。
const MAX_BACKOFF: Duration = Duration::from_secs(300);
/// DNS-SD 名稱衝突自動加後綴的最大重試次數（例如 `(2)` 到 `(6)`）。
const MAX_NAME_CONFLICT_RETRIES: u32 = 5;

/// 全域單調遞增的監聽世代計數器，避免不同控制器共用同一個 `GenerationRegistry` 時編號重複。
static NEXT_LISTENER_GEN: AtomicU64 = AtomicU64::new(1);

fn alloc_listener_gen() -> u64 {
    NEXT_LISTENER_GEN.fetch_add(1, Ordering::AcqRel)
}

// 與 `admin::Error` 一致的結構化錯誤常數（不含內部路徑／uid 細節）。
pub const ERR_INVALID: admin::Error =
    admin::Error(StatusCode::BAD_REQUEST, "invalid_request", "请求格式有误");
pub const ERR_INTERFACE: admin::Error = admin::Error(
    StatusCode::BAD_REQUEST,
    "invalid_interface",
    "请选择可用的局域网接口",
);
pub const ERR_PORT_IN_USE: admin::Error = admin::Error(
    StatusCode::CONFLICT,
    "port_in_use",
    "端口已被占用，未更改原有服务",
);
pub const ERR_PAIR_GENERATION_CHANGED: admin::Error = admin::Error(
    StatusCode::CONFLICT,
    "pair_generation_changed",
    "附近连接已更改，请重新配对",
);
pub const ERR_TLS_UNAVAILABLE: admin::Error = admin::Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "tls_unavailable",
    "无法安全开启附近连接",
);
pub const ERR_BROADCAST_UNAVAILABLE: admin::Error = admin::Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "broadcast_unavailable",
    "当前网络无法发布附近服务",
);
pub const ERR_LOCAL_NETWORK_DENIED: admin::Error = admin::Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "local_network_denied",
    LOCAL_NETWORK_PERMISSION_MSG,
);
pub const ERR_NAME_CONFLICT: admin::Error = admin::Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "name_conflict",
    "名称与局域网中的其他服务冲突",
);
/// 背景公告還沒完成（PATCH 有界等待之後仍未完成、喚醒恢復中）：獨立的原因碼，頁面據此自動重讀，不跟公告失敗的
/// `broadcast_unavailable` 混在一起。
const ANNOUNCING_IN_PROGRESS: (&str, &str) = ("announcing", "正在发布附近服务");
/// PATCH 放掉設定鎖之後最多等多久這一次的公告完成，再回最終狀態。
const PATCH_SETTLE_WAIT: Duration = Duration::from_secs(3);
/// 「重新检查」最多等多久重核與公告完成。
const RECHECK_WAIT: Duration = Duration::from_secs(3);
/// 關閉時最多等多久背景公告收尾：worker 出錯時不讓服務停止或部署重啟一直卡著。
const SHUTDOWN_SETTLE_WAIT: Duration = Duration::from_secs(5);
pub const ERR_STORAGE_UNAVAILABLE: admin::Error = admin::Error(
    StatusCode::SERVICE_UNAVAILABLE,
    "storage_unavailable",
    "无法保存附近连接设置",
);

fn announce_error_to_admin(err: &AnnounceError) -> admin::Error {
    if err.permission_denied {
        ERR_LOCAL_NETWORK_DENIED
    } else if err.name_conflict {
        ERR_NAME_CONFLICT
    } else {
        ERR_BROADCAST_UNAVAILABLE
    }
}

/// 可保留 IPv6 `scope_id` 的具體單播綁定位址（如 `fe80::` 鏈路本地位址所需）；
/// 產生憑證 SAN 時只取 `ip`。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct BindAddr {
    pub ip: IpAddr,
    pub scope_id: u32,
}

impl BindAddr {
    pub fn v4(ip: Ipv4Addr) -> Self {
        Self {
            ip: IpAddr::V4(ip),
            scope_id: 0,
        }
    }

    pub fn v6(ip: Ipv6Addr, scope_id: u32) -> Self {
        Self {
            ip: IpAddr::V6(ip),
            scope_id,
        }
    }

    pub fn from_ip(ip: IpAddr) -> Self {
        Self { ip, scope_id: 0 }
    }

    pub fn to_socket_addr(self, port: u16) -> SocketAddr {
        match self.ip {
            IpAddr::V4(v4) => SocketAddr::new(IpAddr::V4(v4), port),
            IpAddr::V6(v6) => SocketAddr::V6(SocketAddrV6::new(v6, port, 0, self.scope_id)),
        }
    }
}

/// 解析後的目標介面綁定資訊（含 OS 介面名稱、索引、具體單播位址與是否強制單介面 socket 綁定）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResolvedInterface {
    pub name: String,
    pub index: u32,
    pub addrs: Vec<BindAddr>,
    /// 正式實體網卡為 `true`（Linux `SO_BINDTODEVICE`、macOS `IP_BOUND_IF`／`IPV6_BOUND_IF`，失敗即拒啟用）；
    /// 隔離回環測試夾具為 `false`。
    pub enforce_device_bind: bool,
}

/// 介面清單與介面到具體綁定位址的解析來源（正式為 `SystemInterfaceResolver`，測試注入回環位址）。
pub trait InterfaceResolver: Send + Sync {
    fn interfaces(&self) -> Vec<Interface>;
    fn resolve_target(&self, interface_id: &str) -> Option<ResolvedInterface>;
    fn warnings(&self, _core: &[SocketAddr]) -> Vec<String> {
        Vec::new()
    }
}

// ---------------------------------------------------------------------------
// 世代取消訊號與配對世代註冊表（與步驟 D 的 Link / events / stream / pairing 對齊）
// ---------------------------------------------------------------------------

#[derive(Debug)]
struct GenerationInner {
    key_generation: String,
    listener_generation: u64,
    rx: watch::Receiver<bool>,
}

/// 供 `Link::accept`、`CancelableIo`、事件 WS 與終端 WS 共用的世代取消權杖。
/// 只有在停用、換址、換埠或換鑰時才會觸發取消（或丟棄對應的 `GenerationCancel`）。
#[derive(Clone, Debug)]
pub struct GenerationToken {
    inner: Arc<GenerationInner>,
}

impl GenerationToken {
    pub fn key_generation(&self) -> &str {
        &self.inner.key_generation
    }

    pub fn listener_generation(&self) -> u64 {
        self.inner.listener_generation
    }

    pub fn is_cancelled(&self) -> bool {
        *self.inner.rx.borrow()
    }

    /// 取得 `watch::Receiver<bool>` 供 D 的 `http::nearby::Link::accept` 使用。
    pub fn subscribe(&self) -> watch::Receiver<bool> {
        self.inner.rx.clone()
    }

    /// 等待該世代被取消；若已取消或傳送端被丟棄則立即完成（fail-closed）。
    pub async fn cancelled(&self) {
        let mut rx = self.inner.rx.clone();
        if *rx.borrow() {
            return;
        }
        let _ = rx.wait_for(|cancelled| *cancelled).await;
    }

    fn into_cancel_future(&self) -> Pin<Box<dyn Future<Output = ()> + Send>> {
        let mut rx = self.inner.rx.clone();
        Box::pin(async move {
            if *rx.borrow() {
                return;
            }
            let _ = rx.wait_for(|cancelled| *cancelled).await;
        })
    }
}

/// 擁有單一監聽世代取消權限的控制器。不取消既有連線時必須持續持有此結構而不可丟棄。
pub struct GenerationCancel {
    tx: watch::Sender<bool>,
    token: GenerationToken,
}

impl GenerationCancel {
    pub fn new(key_generation: String, listener_generation: u64) -> Self {
        let (tx, rx) = watch::channel(false);
        let token = GenerationToken {
            inner: Arc::new(GenerationInner {
                key_generation,
                listener_generation,
                rx,
            }),
        };
        Self { tx, token }
    }

    pub fn token(&self) -> GenerationToken {
        self.token.clone()
    }

    /// 立即通知該世代所有 HTTP 與已升級的 WebSocket 斷開（使用 `send_replace(true)` 確保即使暫無接收者亦設為已取消）。
    pub fn cancel(&self) {
        let _ = self.tx.send_replace(true);
    }
}

/// 追蹤目前有效世代與已失效舊世代（供配對 `claim`／`collect` 核對：舊世代不得再領取憑據）。
#[derive(Default)]
pub struct GenerationRegistry {
    state: Mutex<RegistryState>,
}

#[derive(Default)]
struct RegistryState {
    active: Option<(String, u64)>,
    /// 已失效舊世代 -> 保留截止時間（Unix 毫秒）。
    retired: HashMap<(String, u64), u64>,
}

impl GenerationRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    /// 切換至新的活躍世代，原活躍世代標記為失效並保留至到期時間。
    pub fn activate(&self, key_generation: String, listener_generation: u64, now_ms: u64) {
        let mut state = self.state.lock().unwrap();
        Self::prune_locked(&mut state, now_ms);
        if let Some(prev) = state.active.replace((key_generation, listener_generation)) {
            state
                .retired
                .insert(prev, now_ms.saturating_add(RETIRED_GENERATION_TTL_MS));
        }
    }

    /// 停用或發布失敗時將目前活躍世代標記為失效。
    pub fn deactivate(&self, now_ms: u64) {
        let mut state = self.state.lock().unwrap();
        Self::prune_locked(&mut state, now_ms);
        if let Some(prev) = state.active.take() {
            state
                .retired
                .insert(prev, now_ms.saturating_add(RETIRED_GENERATION_TTL_MS));
        }
    }

    pub fn current(&self) -> Option<(String, u64)> {
        self.state.lock().unwrap().active.clone()
    }

    /// 核對配對記錄所綁定的 `(key_generation, listener_generation)` 是否仍屬目前活躍世代；
    /// 停用、換址或換鑰後皆回傳 `Err(ERR_PAIR_GENERATION_CHANGED)`。
    pub fn verify_pairing_generation(
        &self,
        key_generation: &str,
        listener_generation: u64,
        now_ms: u64,
    ) -> Result<(), admin::Error> {
        let mut state = self.state.lock().unwrap();
        Self::prune_locked(&mut state, now_ms);
        match state.active.as_ref() {
            Some((active_key, active_listener))
                if active_key == key_generation && *active_listener == listener_generation =>
            {
                Ok(())
            }
            _ => Err(ERR_PAIR_GENERATION_CHANGED),
        }
    }

    pub fn is_retired(&self, key_generation: &str, listener_generation: u64, now_ms: u64) -> bool {
        let mut state = self.state.lock().unwrap();
        Self::prune_locked(&mut state, now_ms);
        state
            .retired
            .get(&(key_generation.to_string(), listener_generation))
            .is_some_and(|&until| until > now_ms)
    }

    fn prune_locked(state: &mut RegistryState, now_ms: u64) {
        state.retired.retain(|_, until| *until > now_ms);
    }
}

// ---------------------------------------------------------------------------
// 系統臨時埠避讓與「只 bind 尚未 listen」的 socket 預留
// ---------------------------------------------------------------------------

/// 判定埠號是否位於非特權且避開系統臨時埠區間的安全範圍內。
pub fn is_safe_static_port(port: u16, ephemeral: (u16, u16)) -> bool {
    let low = ephemeral.0.min(ephemeral.1);
    let high = ephemeral.0.max(ephemeral.1);
    port >= MIN_UNPRIVILEGED_PORT && (port < low || port > high)
}

fn safe_port_segments(ephemeral: (u16, u16)) -> Vec<(u16, u16)> {
    let low = ephemeral.0.min(ephemeral.1);
    let high = ephemeral.0.max(ephemeral.1);
    let mut segs = Vec::new();
    if low > MIN_UNPRIVILEGED_PORT {
        segs.push((MIN_UNPRIVILEGED_PORT, low - 1));
    }
    if high < u16::MAX {
        segs.push((high + 1, u16::MAX));
    }
    segs
}

/// 計算安全埠段與可選限定範圍的交集（仍嚴格避開系統臨時埠與低於 1024 的特權埠）。
fn safe_port_segments_in_range(
    ephemeral: (u16, u16),
    allowed_range: Option<(u16, u16)>,
) -> Vec<(u16, u16)> {
    let base = safe_port_segments(ephemeral);
    let Some((raw_lo, raw_hi)) = allowed_range else {
        return base;
    };
    let req_lo = raw_lo.min(raw_hi).max(MIN_UNPRIVILEGED_PORT);
    let req_hi = raw_lo.max(raw_hi);
    base.into_iter()
        .filter_map(|(lo, hi)| {
            let s = lo.max(req_lo);
            let e = hi.min(req_hi);
            (s <= e).then_some((s, e))
        })
        .collect()
}

/// 已經進入 `listen` 狀態、可移交給新伺服器的單一監聽 socket（保留原始 `BindAddr` 與 IPv6 scope）。
#[derive(Clone)]
struct BoundListener {
    bind_addr: BindAddr,
    local_addr: SocketAddr,
    listener: Arc<TcpListener>,
}

/// 已完成 `bind` 但尚未 `listen` 的一組 socket；若後續步驟失敗直接 drop 即全數釋放。
pub struct PreparedSockets {
    port: u16,
    sockets: Vec<(BindAddr, SocketAddr, Socket)>,
}

impl PreparedSockets {
    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn addrs(&self) -> Vec<SocketAddr> {
        self.sockets.iter().map(|(_, addr, _)| *addr).collect()
    }

    /// 僅在 SQLite CAS 提交成功後呼叫：將所有已綁定 socket 正式進入 `listen` 狀態。
    fn into_bound_listeners(self, handle: &Handle) -> io::Result<Vec<BoundListener>> {
        let _enter = handle.enter();
        let mut out = Vec::with_capacity(self.sockets.len());
        for (bind_addr, local_addr, sock) in self.sockets {
            sock.listen(128)?;
            let std_listener: std::net::TcpListener = sock.into();
            std_listener.set_nonblocking(true)?;
            let tokio_listener = TcpListener::from_std(std_listener)?;
            out.push(BoundListener {
                bind_addr,
                local_addr,
                listener: Arc::new(tokio_listener),
            });
        }
        Ok(out)
    }
}

/// 精確綁定指定埠至全部目標單播位址（只 `bind` 尚未 `listen`，IPv6 設 `only_v6(true)` 並保留 scope）；
/// 任一位址被占用立即釋放已建 socket 並回傳 `ERR_PORT_IN_USE`。
pub fn bind_exact_port(addrs: &[BindAddr], port: u16) -> Result<PreparedSockets, admin::Error> {
    bind_exact_port_on_interface(addrs, port, None)
}

/// 精確綁定指定埠並依需求鎖定單一網路介面（Linux `SO_BINDTODEVICE`，macOS `IP_BOUND_IF`／`IPV6_BOUND_IF`）。
/// macOS 設 `SO_REUSEADDR` 以避開自身留下的 `TIME_WAIT` 誤報，並在綁定前經 `system::same_uid_wildcard_listening`
/// 確認沒有同 UID 程序以萬用位址監聽同埠（防覆蓋）。
pub fn bind_exact_port_on_interface(
    addrs: &[BindAddr],
    port: u16,
    device_bind: Option<(&str, u32)>,
) -> Result<PreparedSockets, admin::Error> {
    if port < MIN_UNPRIVILEGED_PORT {
        return Err(ERR_INVALID);
    }
    let unique: BTreeSet<BindAddr> = addrs.iter().copied().collect();
    if unique.is_empty() {
        return Err(ERR_INTERFACE);
    }
    let mut bound = Vec::with_capacity(unique.len());
    for addr in unique {
        if addr.ip.is_unspecified() {
            return Err(ERR_INVALID);
        }
        // macOS 恢復 SO_REUSEADDR 避免自身 TIME_WAIT 30 秒誤報，綁前先經 libproc
        // 核對無同 UID 程序以萬用位址監聽同埠（跨 UID 由 BSD 核心自行拒絕）。
        #[cfg(target_os = "macos")]
        {
            match crate::system::same_uid_wildcard_listening(port, addr.ip.is_ipv6()) {
                Ok(true) => {
                    drop(bound);
                    return Err(ERR_PORT_IN_USE);
                }
                Ok(false) => {}
                Err(err) => {
                    drop(bound);
                    crate::log_warn!("检查 macOS 同用户万用地址监听状态失败：{err}");
                    return Err(ERR_TLS_UNAVAILABLE);
                }
            }
        }
        let sa = addr.to_socket_addr(port);
        let domain = match addr.ip {
            IpAddr::V4(_) => Domain::IPV4,
            IpAddr::V6(_) => Domain::IPV6,
        };
        let sock = Socket::new(domain, Type::STREAM, Some(Protocol::TCP)).map_err(|e| {
            crate::log_warn!("创建附近连接监听套接字失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        if addr.ip.is_ipv6() {
            sock.set_only_v6(true).map_err(|e| {
                crate::log_warn!("设置 IPV6_V6ONLY 失败：{e}");
                ERR_TLS_UNAVAILABLE
            })?;
        }
        #[cfg(unix)]
        {
            let _ = sock.set_reuse_address(true);
        }
        if let Some((if_name, if_index)) = device_bind {
            #[cfg(unix)]
            {
                if let Err(err) = crate::system::bind_socket_to_interface(
                    sock.as_raw_fd(),
                    addr.ip.is_ipv6(),
                    if_name,
                    if_index,
                ) {
                    drop(bound);
                    crate::log_warn!(
                        "将附近连接套接字绑定到接口 {if_name}（索引 {if_index}）失败：{err}"
                    );
                    return Err(ERR_TLS_UNAVAILABLE);
                }
            }
            #[cfg(not(unix))]
            {
                let _ = (if_name, if_index);
                drop(bound);
                return Err(ERR_TLS_UNAVAILABLE);
            }
        }
        sock.set_nonblocking(true).map_err(|e| {
            crate::log_warn!("设置非阻塞监听套接字失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        match sock.bind(&sa.into()) {
            Ok(()) => bound.push((addr, sa, sock)),
            Err(err) if err.kind() == io::ErrorKind::AddrInUse => {
                drop(bound);
                return Err(ERR_PORT_IN_USE);
            }
            Err(err) => {
                drop(bound);
                crate::log_warn!("绑定附近连接地址 {sa} 失败：{err}");
                return Err(ERR_TLS_UNAVAILABLE);
            }
        }
    }
    Ok(PreparedSockets {
        port,
        sockets: bound,
    })
}

/// 在非特權且避開系統臨時埠區間內有界選取一個可用埠，並完成全部位址的 `bind`（尚未 `listen`）。
/// 若系統臨時埠範圍讀不到（`None`），不猜測範圍，直接回報 `ERR_TLS_UNAVAILABLE`。
pub fn bind_fresh_port(
    addrs: &[BindAddr],
    ephemeral: Option<(u16, u16)>,
    exclude: &[u16],
) -> Result<PreparedSockets, admin::Error> {
    bind_fresh_port_on_interface(addrs, ephemeral, exclude, None, None)
}

/// 在避開系統臨時埠且落於 `allowed_range`（若指定）的區間內有界選取一個可用埠並完成 `bind`。
pub fn bind_fresh_port_in_range(
    addrs: &[BindAddr],
    ephemeral: Option<(u16, u16)>,
    exclude: &[u16],
    allowed_range: Option<(u16, u16)>,
) -> Result<PreparedSockets, admin::Error> {
    bind_fresh_port_on_interface(addrs, ephemeral, exclude, allowed_range, None)
}

fn bind_fresh_port_on_interface(
    addrs: &[BindAddr],
    ephemeral: Option<(u16, u16)>,
    exclude: &[u16],
    allowed_range: Option<(u16, u16)>,
    device_bind: Option<(&str, u32)>,
) -> Result<PreparedSockets, admin::Error> {
    let Some(eph) = ephemeral else {
        crate::log_warn!("无法读取系统临时端口范围，拒绝猜测端口");
        return Err(ERR_TLS_UNAVAILABLE);
    };
    let segments = safe_port_segments_in_range(eph, allowed_range);
    let total: usize = segments
        .iter()
        .map(|&(lo, hi)| usize::from(hi - lo) + 1)
        .sum();
    if total == 0 {
        crate::log_warn!("系统临时端口之外无可用安全端口");
        return Err(ERR_TLS_UNAVAILABLE);
    }

    let excluded: BTreeSet<u16> = exclude.iter().copied().collect();
    let mut tried = BTreeSet::new();
    let mut rng = rand::thread_rng();
    let max_attempts = MAX_PORT_PICK_ATTEMPTS.min(total);

    for _ in 0..max_attempts {
        let candidate = pick_port_at(&segments, rng.gen_range(0..total));
        if excluded.contains(&candidate) || !tried.insert(candidate) {
            continue;
        }
        match bind_exact_port_on_interface(addrs, candidate, device_bind) {
            Ok(prepared) => return Ok(prepared),
            Err(err) if err.1 == ERR_PORT_IN_USE.1 => continue,
            Err(other) => return Err(other),
        }
    }

    let start_offset = rng.gen_range(0..total);
    let mut probes = 0usize;
    for step in 0..total {
        if probes >= MAX_PORT_PICK_ATTEMPTS {
            break;
        }
        let candidate = pick_port_at(&segments, (start_offset + step) % total);
        if excluded.contains(&candidate) || !tried.insert(candidate) {
            continue;
        }
        probes += 1;
        match bind_exact_port_on_interface(addrs, candidate, device_bind) {
            Ok(prepared) => return Ok(prepared),
            Err(err) if err.1 == ERR_PORT_IN_USE.1 => continue,
            Err(other) => return Err(other),
        }
    }
    Err(ERR_PORT_IN_USE)
}

fn pick_port_at(segments: &[(u16, u16)], mut idx: usize) -> u16 {
    for &(lo, hi) in segments {
        let len = usize::from(hi - lo) + 1;
        if idx < len {
            return lo + idx as u16;
        }
        idx -= len;
    }
    MIN_UNPRIVILEGED_PORT
}

// ---------------------------------------------------------------------------
// 底層 CancelableIo 與對接 D（http::nearby::Link + serve_socket）的 TLS 1.3 監聽器
// ---------------------------------------------------------------------------

/// 包裝已握手的 TLS 串流：一旦所屬世代取消訊號觸發，讀寫立即被喚醒並回傳 `ConnectionAborted`。
/// 即使上層已升級的 WebSocket 處理器完全未監聽取消權杖，仍會被底層立即強制斷開。
pub(crate) struct CancelableIo<S> {
    inner: S,
    cancel: Pin<Box<dyn Future<Output = ()> + Send>>,
    cancelled: bool,
}

impl<S> CancelableIo<S> {
    pub(crate) fn new(inner: S, token: &GenerationToken) -> Self {
        Self {
            inner,
            cancel: token.into_cancel_future(),
            cancelled: token.is_cancelled(),
        }
    }

    fn poll_cancelled(&mut self, cx: &mut TaskContext<'_>) -> bool {
        if self.cancelled {
            return true;
        }
        if self.cancel.as_mut().poll(cx).is_ready() {
            self.cancelled = true;
            return true;
        }
        false
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for CancelableIo<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.poll_cancelled(cx) {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::ConnectionAborted,
                "nearby tls generation cancelled",
            )));
        }
        Pin::new(&mut this.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for CancelableIo<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if this.poll_cancelled(cx) {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::ConnectionAborted,
                "nearby tls generation cancelled",
            )));
        }
        Pin::new(&mut this.inner).poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.poll_cancelled(cx) {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::ConnectionAborted,
                "nearby tls generation cancelled",
            )));
        }
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

/// 依當代葉憑證的 `ParsedCertInfo.san_dns` 與 `san_ips` 搭配實際監聽埠建構允許的 `Authority` 清單；
/// IPv6 位址一律加上方括號（`[ip]:port`），絕不取自 HTTP 標頭。
pub fn build_cert_authorities(
    info: &ParsedCertInfo,
    port: u16,
) -> Result<Arc<[Authority]>, admin::Error> {
    let mut seen = BTreeSet::new();
    let mut list = Vec::with_capacity(info.san_dns.len() + info.san_ips.len());

    let mut push_raw = |raw: String| -> Result<(), admin::Error> {
        let key = raw.to_ascii_lowercase();
        if !seen.insert(key) {
            return Ok(());
        }
        let authority: Authority = raw.parse().map_err(|e| {
            crate::log_warn!("构造附近连接证书 authority 失败（{raw}）：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        if authority.port_u16() != Some(port) || authority.as_str().contains('@') {
            crate::log_warn!("附近连接证书 authority 格式不符：{raw}");
            return Err(ERR_TLS_UNAVAILABLE);
        }
        list.push(authority);
        Ok(())
    };

    for dns in &info.san_dns {
        push_raw(format!("{dns}:{port}"))?;
    }
    for ip in &info.san_ips {
        let raw = match ip {
            IpAddr::V4(v4) => format!("{v4}:{port}"),
            IpAddr::V6(v6) => format!("[{v6}]:{port}"),
        };
        push_raw(raw)?;
    }

    if list.is_empty() {
        crate::log_warn!("附近连接证书缺少可用的 SAN authority");
        return Err(ERR_TLS_UNAVAILABLE);
    }
    Ok(Arc::from(list))
}

struct LiveAcceptorSlot {
    acceptor: TlsAcceptor,
    token: GenerationToken,
    authorities: Arc<[Authority]>,
}

/// 啟動 `ActiveLanServer` 所需的設定集合。
struct ActiveServerConfig {
    interface_id: String,
    interface_name: String,
    interface_index: u32,
    instance_name: String,
    port: u16,
    service_host: String,
    san: CertSan,
    material: LoadedKeyMaterial,
    listener_generation: u64,
    router: Router,
    limits: Arc<Limits>,
}

/// 運行中的 LAN TLS 1.3 監聽執行個體；所有連線經由 D 的 `Link::accept` 與 `serve_socket` 服務，
/// 並持有對應的 DNS-SD 公告控制權。
struct ActiveLanServer {
    interface_id: String,
    interface_name: String,
    interface_index: u32,
    instance_name: String,
    port: u16,
    service_host: String,
    bind_addrs: Vec<BindAddr>,
    san: CertSan,
    material: LoadedKeyMaterial,
    slot: Arc<RwLock<LiveAcceptorSlot>>,
    /// 目前活躍世代的取消器；同鑰續簽或改名不斷線時必須保留此物件不丟棄。
    generation_cancel: GenerationCancel,
    /// 監聽 accept 迴圈的停止訊號。
    accept_stop: watch::Sender<bool>,
    bound: Vec<BoundListener>,
    accept_handles: Vec<JoinHandle<()>>,
    /// 對應此監聽世代的活躍 DNS-SD 公告（停用／換址／換名／關機時撤銷送 goodbye）。
    announcement: Option<Box<dyn ActiveAnnouncement>>,
    /// 實際對外公告的實例名稱（遭遇名稱衝突時自動附加 `(2)` 等後綴；`instance_name` 保留設定原值）。
    announced_instance_name: String,
    /// 名稱衝突自動附加後綴的累計次數（0 表示使用原始設定名稱）。
    conflict_suffix_attempt: u32,
    /// 公告是否正在背景 `spawn_blocking` 中註冊。
    announcement_pending: bool,
    /// 此監聽器最新排程的公告序號，供背景任務完成取鎖後核對是否過期。
    announce_seq: u64,
}

impl ActiveLanServer {
    fn start(
        handle: &Handle,
        bound: Vec<BoundListener>,
        cfg: ActiveServerConfig,
    ) -> Result<Self, admin::Error> {
        let authorities = build_cert_authorities(&cfg.material.cert_info, cfg.port)?;
        let server_cfg = cfg.material.build_server_config().map_err(|e| {
            crate::log_warn!("构建 TLS 1.3 ServerConfig 失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        let generation_cancel =
            GenerationCancel::new(cfg.material.generation.clone(), cfg.listener_generation);
        let slot = Arc::new(RwLock::new(LiveAcceptorSlot {
            acceptor: TlsAcceptor::from(server_cfg),
            token: generation_cancel.token(),
            authorities,
        }));
        let (accept_stop, accept_stop_rx) = watch::channel(false);
        let mut accept_handles = Vec::with_capacity(bound.len());
        let bind_addrs = bound.iter().map(|b| b.bind_addr).collect();

        for item in &bound {
            let listener = Arc::clone(&item.listener);
            let local_addr = item.local_addr;
            let slot = Arc::clone(&slot);
            let mut stop_rx = accept_stop_rx.clone();
            let router = cfg.router.clone();
            let limits = Arc::clone(&cfg.limits);

            let task = handle.spawn(async move {
                loop {
                    let accepted = tokio::select! {
                        biased;
                        _ = stop_rx.wait_for(|stopped| *stopped) => break,
                        res = listener.accept() => res,
                    };
                    let (tcp, peer) = match accepted {
                        Ok(pair) => pair,
                        Err(_) => {
                            if *stop_rx.borrow() {
                                break;
                            }
                            // 遇到 EMFILE 等瞬時錯誤時短暫退避，避免空轉佔滿 CPU。
                            tokio::select! {
                                biased;
                                _ = stop_rx.wait_for(|stopped| *stopped) => break,
                                _ = tokio::time::sleep(ACCEPT_ERROR_BACKOFF) => continue,
                            }
                        }
                    };
                    let _ = tcp.set_nodelay(true);
                    let (acceptor, token, authorities) = {
                        let guard = slot.read().unwrap();
                        (
                            guard.acceptor.clone(),
                            guard.token.clone(),
                            Arc::clone(&guard.authorities),
                        )
                    };
                    if token.is_cancelled() {
                        drop(tcp);
                        continue;
                    }
                    let ingress = Ingress {
                        entry: Entry::NearbyTls,
                        peer,
                        local: local_addr,
                    };
                    // 交由 D 的 Link::accept 核發名額與注入當代憑證 SAN authority 及取消訊號；失敗直接丟棄連線。
                    let Ok(link) =
                        Link::accept(Arc::clone(&limits), ingress, authorities, token.subscribe())
                    else {
                        drop(tcp);
                        continue;
                    };
                    let router = router.clone();
                    tokio::spawn(async move {
                        let _ = crate::http::nearby::serve_socket(router, link, async move {
                            let tls = acceptor.accept(tcp).await?;
                            Ok::<_, io::Error>(CancelableIo::new(tls, &token))
                        })
                        .await;
                    });
                }
                // 明確於任務正常結束前釋放 Arc<TcpListener>，確保 drain 等待 h.await 返回時 fd 已關閉。
                drop(listener);
            });
            accept_handles.push(task);
        }

        let announced_instance_name = cfg.instance_name.clone();
        Ok(Self {
            interface_id: cfg.interface_id,
            interface_name: cfg.interface_name,
            interface_index: cfg.interface_index,
            instance_name: cfg.instance_name,
            port: cfg.port,
            service_host: cfg.service_host,
            bind_addrs,
            san: cfg.san,
            material: cfg.material,
            slot,
            generation_cancel,
            accept_stop,
            bound,
            accept_handles,
            announcement: None,
            announced_instance_name,
            conflict_suffix_attempt: 0,
            announcement_pending: false,
            announce_seq: 0,
        })
    }

    fn authority_string(&self) -> String {
        format!("{}:{}", self.service_host, self.port)
    }

    fn listener_generation(&self) -> u64 {
        self.generation_cancel.token().listener_generation()
    }

    fn build_announcement(&self) -> Announcement {
        Announcement::standard(
            self.interface_name.clone(),
            self.interface_index,
            self.announced_instance_name.clone(),
            self.service_host.clone(),
            self.bind_addrs.iter().map(|b| b.ip).collect(),
            self.port,
        )
    }

    fn announcement_health(&self) -> AnnouncementHealth {
        self.announcement
            .as_ref()
            .map_or(AnnouncementHealth::Unhealthy, |ann| ann.health())
    }

    fn announcement_healthy(&self) -> bool {
        self.announcement.is_some()
            && !self.announcement_pending
            && self.announcement_health() == AnnouncementHealth::Healthy
    }

    /// 同鑰續簽（SPKI 不變、位址與埠不變）：只換 `TlsAcceptor` 與對應 `authorities`，**保留原本的
    /// `GenerationCancel` 與 `listener_generation`**，既有 HTTP 與事件／終端 WS 全部不斷線，註冊表亦維持一致。
    fn swap_acceptor_keep_connections(
        &mut self,
        new_material: LoadedKeyMaterial,
        new_san: CertSan,
    ) -> Result<(), admin::Error> {
        let authorities = build_cert_authorities(&new_material.cert_info, self.port)?;
        let server_cfg = new_material.build_server_config().map_err(|e| {
            crate::log_warn!("构建续签 TLS ServerConfig 失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        {
            let mut guard = self.slot.write().unwrap();
            guard.acceptor = TlsAcceptor::from(server_cfg);
            guard.authorities = authorities;
        }
        self.material = new_material;
        self.san = new_san;
        Ok(())
    }

    /// 同址同埠換鑰：先 `send_replace(true)` 取消舊世代所有連線，再發布新 `TlsAcceptor`、`authorities` 與新世代權杖。
    fn swap_key_and_cancel(
        &mut self,
        new_material: LoadedKeyMaterial,
        new_san: CertSan,
        new_listener_generation: u64,
    ) -> Result<(), admin::Error> {
        let authorities = build_cert_authorities(&new_material.cert_info, self.port)?;
        let server_cfg = new_material.build_server_config().map_err(|e| {
            crate::log_warn!("构建换钥 TLS ServerConfig 失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        let new_cancel =
            GenerationCancel::new(new_material.generation.clone(), new_listener_generation);
        // 嚴格依契約先取消舊世代，再發布新世代。
        self.generation_cancel.cancel();
        {
            let mut guard = self.slot.write().unwrap();
            guard.acceptor = TlsAcceptor::from(server_cfg);
            guard.token = new_cancel.token();
            guard.authorities = authorities;
        }
        self.generation_cancel = new_cancel;
        self.material = new_material;
        self.san = new_san;
        Ok(())
    }

    /// 停止 accept 迴圈並取消全部舊連線；等 accept 任務正常退出並釋放未移交 socket 交由非同步任務收尾，
    /// 同時取出既有 DNS-SD 公告回傳給呼叫端交由序列化背景執行緒送出 goodbye（絕不在設定鎖內同步阻塞）。
    /// 不呼叫 `abort()`：由 `accept_stop` 讓任務正常結束並明確 drop `Arc<TcpListener>`；
    /// 對非移交的監聽器先同步呼叫 `shutdown(Shutdown::Both)`，確保 Linux 上即使其他執行緒正在
    /// `fork`–`exec` 空窗內暫持該描述子參考，核心仍立即解除監聽與埠占用而不造成後續重綁 `AddrInUse`。
    fn stop_and_split_listeners(
        self,
        handle: &Handle,
        keep_addrs: &BTreeSet<BindAddr>,
    ) -> (
        Vec<BoundListener>,
        Option<Box<dyn ActiveAnnouncement>>,
        JoinHandle<()>,
    ) {
        let _ = self.accept_stop.send_replace(true);
        self.generation_cancel.cancel();
        let announcement = self.announcement;
        let handles = self.accept_handles;
        let mut kept = Vec::new();
        let mut dropped = Vec::new();
        for item in self.bound {
            if keep_addrs.contains(&item.bind_addr) {
                kept.push(item);
            } else {
                // 非 Linux 平台對 listening socket 呼叫 shutdown 可能回 ENOTCONN，安全忽略即可。
                let _ = SockRef::from(&*item.listener).shutdown(Shutdown::Both);
                dropped.push(item);
            }
        }
        // 收尾任務絕不觸碰任何設定鎖，只等舊 accept 任務正常退出並釋放未移交的 TcpListener。
        let drain = handle.spawn(async move {
            for h in handles {
                let _ = h.await;
            }
            drop(dropped);
        });
        (kept, announcement, drain)
    }

    /// 停止 accept、取消全部現存連線，回傳待背景撤銷的舊公告與 socket 收尾任務（不阻塞呼叫執行緒）。
    fn stop_async_drain(
        self,
        handle: &Handle,
    ) -> (Option<Box<dyn ActiveAnnouncement>>, JoinHandle<()>) {
        let (_, announcement, drain) = self.stop_and_split_listeners(handle, &BTreeSet::new());
        (announcement, drain)
    }
}

/// 觸發 `reconcile_with_admin` 的來源類型。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReconcileTrigger {
    /// Core 啟動恢復。
    Startup,
    /// 系統自休眠喚醒（須先廢止舊世代與舊公告，再重新枚舉與恢復）。
    Wake,
    /// 網卡上下線或 IP 位址異動事件。
    NetworkChange,
    /// 週期性健康度／公告重核。
    Periodic,
}

// ---------------------------------------------------------------------------
// LanTlsRuntime：實作 B 的 `admin::Runtime` 與 `admin::Prepared`，對接 D 的 `Limits` 與 E 的 `Advertiser`
// ---------------------------------------------------------------------------

/// 持續失敗時的指數退避與自動重試控制（5 秒起倍增至上限 5 分鐘；本地網路權限被拒與介面消失停止自動重試）。
#[derive(Default)]
struct RetryBackoff {
    consecutive_failures: u32,
    next_retry_at: Option<Instant>,
    paused_for_permission: bool,
    paused_for_interface: bool,
    paused_for_name_conflict: bool,
    last_logged_reason: Option<&'static str>,
}

impl RetryBackoff {
    fn reset_all(&mut self) {
        self.consecutive_failures = 0;
        self.next_retry_at = None;
        self.paused_for_permission = false;
        self.paused_for_interface = false;
        self.paused_for_name_conflict = false;
        self.last_logged_reason = None;
    }

    /// 所選接口的解析結果真的變了（網卡恢復、換址）：解除介面暫停並重置一般退避，立刻重試；本地網路權限與
    /// 名稱衝突的暫停照舊（前者要使用者在系統設定允許，後者換址時只重建監聽、公告維持暫停）。
    fn clear_for_target_change(&mut self) {
        self.consecutive_failures = 0;
        self.next_retry_at = None;
        self.paused_for_interface = false;
        self.last_logged_reason = None;
    }

    fn record_success(&mut self) {
        self.consecutive_failures = 0;
        self.next_retry_at = None;
        self.paused_for_permission = false;
        self.paused_for_interface = false;
        self.paused_for_name_conflict = false;
        self.last_logged_reason = None;
    }

    /// 記錄一次失敗並回傳是否應寫入警告日誌（相同原因碼只記一次，避免洗版）。
    fn record_failure(&mut self, code: &'static str, now: Instant, base: Duration) -> bool {
        let should_log = self.last_logged_reason != Some(code);
        self.last_logged_reason = Some(code);
        if code == ERR_LOCAL_NETWORK_DENIED.1 {
            self.paused_for_permission = true;
            self.next_retry_at = None;
            return should_log;
        }
        if code == ERR_INTERFACE.1 {
            self.paused_for_interface = true;
            self.next_retry_at = None;
            return should_log;
        }
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        let shift = self.consecutive_failures.saturating_sub(1).min(10);
        let mult = 1u32.checked_shl(shift).unwrap_or(u32::MAX);
        let delay = base.saturating_mul(mult).min(MAX_BACKOFF);
        self.next_retry_at = Some(now + delay);
        should_log
    }

    fn pause_name_conflict(&mut self) -> bool {
        let should_log = self.last_logged_reason != Some(ERR_NAME_CONFLICT.1);
        self.last_logged_reason = Some(ERR_NAME_CONFLICT.1);
        self.paused_for_name_conflict = true;
        self.next_retry_at = None;
        should_log
    }

    fn should_skip_periodic(&self, now: Instant) -> bool {
        if self.paused_for_permission || self.paused_for_interface || self.paused_for_name_conflict
        {
            return true;
        }
        self.next_retry_at.is_some_and(|at| now < at)
    }
}

/// 供背景公告 worker 於註冊完成後重新取得 B 的設定鎖並核對 revision。
enum AdminHook {
    App(Weak<crate::AppState>),
    Direct {
        admin: Weak<Admin>,
        store: Option<Weak<Store>>,
    },
}

/// 序列化背景 DNS-SD 公告作業：先撤銷舊公告（送 goodbye），再註冊新公告，全程於 `spawn_blocking` 執行、絕不持設定鎖。
struct AnnounceJob {
    seq: u64,
    revision: Option<u64>,
    listener_generation: u64,
    withdraw_first: Option<Box<dyn ActiveAnnouncement>>,
    register: Option<Announcement>,
    teardown_listener_on_error: bool,
    /// 停用附近連接：撤銷之後關閉共用 daemon（釋放 5353 埠與執行緒）；之後又排了公告時不關。
    shutdown_daemon: bool,
    now: SystemTime,
}

struct LanState {
    active: Option<ActiveLanServer>,
    /// 最近一次不生效的 `(reasonCode, reason)`。
    last_reason: Option<(&'static str, &'static str)>,
    /// 停用或換址後移交至背景釋放的舊 accept 任務清單（絕不持設定鎖等待）。
    pending_drains: Vec<JoinHandle<()>>,
    /// 本實例最近剛釋放的監聽埠與釋放時間，供鎖外非同步重綁在 1 秒內有界重試。
    recently_released_ports: HashMap<u16, Instant>,
    /// 持續失敗退避與權限暫停狀態。
    retry: RetryBackoff,
    /// 最新排程的公告序號，用於在背景 worker 中丟棄過期作業。
    latest_announce_seq: u64,
    /// 上一次重核看到的所選接口解析結果（名稱、index、正規化後的綁定位址）；外層 `None` 是還沒看過，內層
    /// `None` 是那時找不到接口。網卡變化時跟它比，真的不同才解除「介面不可用」的暫停。
    last_target: Option<Option<TargetSnapshot>>,
}

/// 所選接口的解析結果：名稱、index、正規化後的綁定位址。
type TargetSnapshot = (String, u32, Vec<BindAddr>);

/// 實作 `admin::Runtime` 的附近連線 TLS 與 DNS-SD 執行器：
/// - 與 B 共用 `Admin::with_runtime`、`Admin::lock_settings` 與 `Store::cas_guidance_settings`；
/// - 與 D 共用同一份 `Arc<http::nearby::Limits>`，並以 `OnceLock<Router>` 晚綁定 `http::nearby::router`
///   解開 `LanTlsRuntime → Router → AppState → Admin → LanTlsRuntime` 建構循環；
/// - 與 E 的 `Advertiser`、`InterfaceResolver`、`NetworkWatcher` 串接完整生命週期；
/// - DNS-SD 公告註冊與撤銷一律在設定鎖外的序列化背景任務（`spawn_blocking`）執行，完成後重取設定鎖
///   核對 revision 與世代再 `SettingsGuard::mark_published`。
pub struct LanTlsRuntime {
    keys: TlsKeyStore,
    registry: Arc<GenerationRegistry>,
    limits: Arc<Limits>,
    router: OnceLock<Router>,
    admin_hook: OnceLock<AdminHook>,
    resolver: Arc<dyn InterfaceResolver>,
    advertiser: Arc<dyn Advertiser>,
    handle: Handle,
    state: Mutex<LanState>,
    announce_tx: Mutex<Option<mpsc::UnboundedSender<AnnounceJob>>>,
    announce_in_flight: Arc<AtomicUsize>,
    announce_idle: Arc<Notify>,
    /// 使用者按「重新检查」：生命週期迴圈收到後清掉暫停與退避、立刻重核一次。
    recheck_requested: Notify,
    /// 「重新检查」處理完的次數：接口只等這個計數，不被同時進行的週期重核或網卡變化提前滿足。
    recheck_done: AtomicU64,
    /// 共用 mdns daemon 可能還開著（註冊過公告、之後沒關）：停用時才需要排一次關閉。
    daemon_live: AtomicBool,
    reconcile_count: AtomicU64,
    backoff_base: Duration,
    ephemeral_provider: Arc<dyn Fn() -> Option<(u16, u16)> + Send + Sync>,
    port_range: Option<(u16, u16)>,
    clock: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    #[cfg(test)]
    fail_publish_once: AtomicBool,
}

impl LanTlsRuntime {
    /// 建立執行器（`router` 採晚綁定，於組裝完成 `AppState` 後呼叫 `set_router`；未綁定前拒絕啟用）。
    pub fn new(
        data_dir: impl Into<PathBuf>,
        registry: Arc<GenerationRegistry>,
        limits: Arc<Limits>,
        resolver: Arc<dyn InterfaceResolver>,
        advertiser: Arc<dyn Advertiser>,
        handle: Handle,
    ) -> Self {
        Self {
            keys: TlsKeyStore::new(data_dir),
            registry,
            limits,
            router: OnceLock::new(),
            admin_hook: OnceLock::new(),
            resolver,
            advertiser,
            handle,
            state: Mutex::new(LanState {
                active: None,
                last_reason: None,
                pending_drains: Vec::new(),
                recently_released_ports: HashMap::new(),
                retry: RetryBackoff::default(),
                latest_announce_seq: 0,
                last_target: None,
            }),
            announce_tx: Mutex::new(None),
            announce_in_flight: Arc::new(AtomicUsize::new(0)),
            announce_idle: Arc::new(Notify::new()),
            recheck_requested: Notify::new(),
            recheck_done: AtomicU64::new(0),
            daemon_live: AtomicBool::new(false),
            reconcile_count: AtomicU64::new(0),
            backoff_base: DEFAULT_BACKOFF_BASE,
            ephemeral_provider: Arc::new(crate::system::ephemeral_port_range),
            port_range: None,
            clock: Arc::new(SystemTime::now),
            #[cfg(test)]
            fail_publish_once: std::sync::atomic::AtomicBool::new(false),
        }
    }

    /// 綁定 `AppState` 弱參考，供背景公告完成後重取 B 的設定鎖核對 revision 與呼叫 `mark_published`。
    pub fn bind_state(&self, state: &Arc<crate::AppState>) {
        let _ = self.admin_hook.set(AdminHook::App(Arc::downgrade(state)));
    }

    /// 綁定獨立的 `Admin` 與可選 `Store` 弱參考（供未經過 `AppState` 的呼叫端與測試使用）。
    pub fn bind_admin(&self, admin: &Arc<Admin>, store: Option<&Arc<Store>>) {
        let _ = self.admin_hook.set(AdminHook::Direct {
            admin: Arc::downgrade(admin),
            store: store.map(Arc::downgrade),
        });
    }

    /// 設定失敗退避基準時間（正式預設 5 秒、上限 5 分鐘；主要供測試縮短等待時間）。
    pub fn with_backoff_base(mut self, base: Duration) -> Self {
        self.backoff_base = base;
        self
    }

    /// 查詢已完成生命週期重核的累計次數（供測試精準等待重核完成而非依賴固定 sleep）。
    pub fn reconcile_count(&self) -> u64 {
        self.reconcile_count.load(Ordering::Acquire)
    }

    /// 查詢目前運行中服務對外公告的實例名稱（含名稱衝突後自動附加的後綴）。
    pub fn announced_instance_name(&self) -> Option<String> {
        self.state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .map(|srv| srv.announced_instance_name.clone())
    }

    /// 晚綁定附近入口專用 `Router`（通常於 `AppState` 建立完成後立即呼叫一次）。
    pub fn set_router(&self, router: Router) -> Result<(), Router> {
        self.router.set(router)
    }

    /// 建構期直接綁定 `Router`（供不經過 `AppState` 循環的單元測試簡便使用）。
    pub fn with_router(self, router: Router) -> Self {
        let _ = self.router.set(router);
        self
    }

    fn require_router(&self) -> Result<Router, admin::Error> {
        self.router.get().cloned().ok_or_else(|| {
            crate::log_warn!("附近连接路由尚未完成绑定，拒绝启动监听");
            ERR_TLS_UNAVAILABLE
        })
    }

    pub fn with_ephemeral_provider(
        mut self,
        provider: impl Fn() -> Option<(u16, u16)> + Send + Sync + 'static,
    ) -> Self {
        self.ephemeral_provider = Arc::new(provider);
        self
    }

    /// 注入可選的選埠範圍（仍嚴格避開系統臨時埠與低於 1024 的特權埠）；主要供測試隔離並行埠空間。
    pub fn with_port_range(mut self, low: u16, high: u16) -> Self {
        self.port_range = Some((low.min(high), low.max(high)));
        self
    }

    pub fn with_clock(mut self, clock: impl Fn() -> SystemTime + Send + Sync + 'static) -> Self {
        self.clock = Arc::new(clock);
        self
    }

    #[cfg(test)]
    pub(crate) fn fail_next_publish(&self) {
        self.fail_publish_once.store(true, Ordering::SeqCst);
    }

    pub fn key_store(&self) -> &TlsKeyStore {
        &self.keys
    }

    pub fn registry(&self) -> &Arc<GenerationRegistry> {
        &self.registry
    }

    pub fn limits(&self) -> &Arc<Limits> {
        &self.limits
    }

    /// 查詢目前運行中的實際綁定 `SocketAddr` 清單（測試與診斷用）。
    pub fn bound_addrs(&self) -> Vec<SocketAddr> {
        self.state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .map(|srv| srv.bound.iter().map(|b| b.local_addr).collect())
            .unwrap_or_default()
    }

    /// 查詢目前運行中的監聽世代編號。
    pub fn active_listener_generation(&self) -> Option<u64> {
        self.state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .map(ActiveLanServer::listener_generation)
    }

    /// 確保序列化背景公告 worker 已啟動並排入作業（零阻塞，不等待網路或廣播執行緒）。
    fn enqueue_announce_job(self: &Arc<Self>, job: AnnounceJob) {
        let mut tx_guard = self.announce_tx.lock().unwrap();
        let tx = match tx_guard.as_ref() {
            Some(existing) if !existing.is_closed() => existing.clone(),
            _ => {
                let (new_tx, rx) = mpsc::unbounded_channel();
                let weak = Arc::downgrade(self);
                self.handle.spawn(run_announce_worker(weak, rx));
                *tx_guard = Some(new_tx.clone());
                new_tx
            }
        };
        drop(tx_guard);
        self.announce_in_flight.fetch_add(1, Ordering::AcqRel);
        if tx.send(job).is_err() && self.announce_in_flight.fetch_sub(1, Ordering::AcqRel) == 1 {
            self.announce_idle.notify_waiters();
        }
    }

    /// 所選接口目前的解析結果（名稱、index、正規化後的綁定位址）；找不到時是 `None`。
    fn target_snapshot(&self, interface_id: &str) -> Option<TargetSnapshot> {
        self.resolver
            .resolve_target(interface_id)
            .map(|resolved| {
                let addrs = normalized_bind_addrs(&resolved.addrs);
                (resolved.name, resolved.index, addrs)
            })
            .filter(|(_, _, addrs)| !addrs.is_empty())
    }

    /// 「重新检查」：名稱衝突的後綴計數歸零、公告名稱改回設定值，撤銷目前的公告；接著的重核用原名重新公告（若計數未歸零，達上限後按重新檢查仍會立即暫停）。
    fn reset_name_conflict_for_recheck(&self) {
        let old = {
            let mut st = self.state.lock().unwrap();
            match st.active.as_mut() {
                Some(srv)
                    if srv.conflict_suffix_attempt > 0
                        || srv.announcement_health() == AnnouncementHealth::NameConflict =>
                {
                    srv.conflict_suffix_attempt = 0;
                    srv.announced_instance_name = srv.instance_name.clone();
                    srv.announcement_pending = false;
                    srv.announcement.take()
                }
                _ => None,
            }
        };
        self.withdraw_announcement_async(old);
    }

    /// 於 `&self` 上將單純的舊公告撤銷排入序列化背景通道（或降級為獨立 `spawn_blocking` 收尾）。
    fn withdraw_announcement_async(&self, announcement: Option<Box<dyn ActiveAnnouncement>>) {
        let Some(ann) = announcement else {
            return;
        };
        let seq = {
            let mut st = self.state.lock().unwrap();
            st.latest_announce_seq = st.latest_announce_seq.saturating_add(1);
            st.latest_announce_seq
        };
        let tx = self
            .announce_tx
            .lock()
            .unwrap()
            .as_ref()
            .filter(|t| !t.is_closed())
            .cloned();
        if let Some(tx) = tx {
            self.announce_in_flight.fetch_add(1, Ordering::AcqRel);
            let job = AnnounceJob {
                seq,
                revision: None,
                listener_generation: 0,
                withdraw_first: Some(ann),
                register: None,
                teardown_listener_on_error: false,
                shutdown_daemon: false,
                now: (self.clock)(),
            };
            if tx.send(job).is_err() && self.announce_in_flight.fetch_sub(1, Ordering::AcqRel) == 1
            {
                self.announce_idle.notify_waiters();
            }
            return;
        }
        let handle = self.handle.clone();
        let drain = self.handle.spawn(async move {
            let _ = handle.spawn_blocking(move || ann.withdraw()).await;
        });
        self.push_drain(drain);
    }

    /// 等待所有已排程的背景 DNS-SD 公告註冊／撤銷完成（須在未持設定鎖時呼叫）。
    pub async fn wait_announcements_settled(&self) {
        loop {
            let notified = self.announce_idle.notified();
            if self.announce_in_flight.load(Ordering::Acquire) == 0 {
                return;
            }
            notified.await;
        }
    }

    /// 同步關閉目前入場、觸發世代取消訊號並將舊 accept 與公告撤銷移交背景收尾（絕不阻塞呼叫執行緒）。
    pub fn shutdown(&self) {
        let now_ms = now_unix_ms((self.clock)());
        let old = {
            let mut st = self.state.lock().unwrap();
            st.latest_announce_seq = st.latest_announce_seq.saturating_add(1);
            st.last_reason = None;
            st.active.take()
        };
        if let Some(old) = old {
            self.record_released_port(old.port);
            let (ann, drain) = old.stop_async_drain(&self.handle);
            self.withdraw_announcement_async(ann);
            self.push_drain(drain);
        }
        self.registry.deactivate(now_ms);
    }

    /// 供非同步生命週期（如停用後、重啟恢復前、PATCH 鎖外前置）等待先前舊 socket 非同步收尾完成；
    /// 須在未持設定鎖時呼叫，且收尾任務本身不取任何設定鎖。
    pub async fn wait_pending_drains(&self) {
        let drains: Vec<JoinHandle<()>> = {
            let mut st = self.state.lock().unwrap();
            std::mem::take(&mut st.pending_drains)
        };
        for handle in drains {
            let _ = handle.await;
        }
    }

    /// 停用附近連接後排一個序列化作業：前面的撤銷（goodbye）做完之後關閉共用 mdns daemon，釋放 5353 埠、多播成員與
    /// `mDNS_daemon` 執行緒。再啟用時註冊會重建 daemon。共用 daemon 沒開過時不排。
    fn schedule_daemon_shutdown(self: &Arc<Self>) {
        if !self.daemon_live.swap(false, Ordering::AcqRel) {
            return;
        }
        let seq = self.state.lock().unwrap().latest_announce_seq;
        self.enqueue_announce_job(AnnounceJob {
            seq,
            revision: None,
            listener_generation: 0,
            withdraw_first: None,
            register: None,
            teardown_listener_on_error: false,
            shutdown_daemon: true,
            now: (self.clock)(),
        });
    }

    /// 停用並於非同步上下文等待舊監聽 socket、背景 DNS-SD 公告撤銷完整釋放，最後關閉共用長駐 daemon。
    /// 等公告收尾最多 [`SHUTDOWN_SETTLE_WAIT`]：worker 出錯（例如鎖中毒）時計數不會歸零，照樣往下關閉，不讓服務
    /// 停止或部署重啟一直卡著。
    pub async fn shutdown_and_wait(&self) {
        self.shutdown();
        self.wait_pending_drains().await;
        if tokio::time::timeout(SHUTDOWN_SETTLE_WAIT, self.wait_announcements_settled())
            .await
            .is_err()
        {
            crate::log_warn!("附近连接公告在关闭时未能及时完成，继续关闭");
        }
        let advertiser = Arc::clone(&self.advertiser);
        let _ = self
            .handle
            .spawn_blocking(move || advertiser.shutdown())
            .await;
    }

    fn record_released_port(&self, port: u16) {
        let now = Instant::now();
        let mut st = self.state.lock().unwrap();
        st.recently_released_ports
            .retain(|_, at| now.saturating_duration_since(*at) < RECENT_PORT_RELEASE_TTL);
        st.recently_released_ports.insert(port, now);
    }

    /// 若目標埠是本實例在 1 秒內剛釋放的埠，回傳有界重試截止時間；否則回傳 `None`（外部占用不重試）。
    fn recently_released_deadline(&self, port: u16) -> Option<Instant> {
        let now = Instant::now();
        let mut st = self.state.lock().unwrap();
        st.recently_released_ports
            .retain(|_, at| now.saturating_duration_since(*at) < RECENT_PORT_RELEASE_TTL);
        let released_at = *st.recently_released_ports.get(&port)?;
        let deadline = released_at + OWN_PORT_REBIND_RETRY_MAX;
        (deadline > now).then_some(deadline)
    }

    fn push_drain(&self, drain: JoinHandle<()>) {
        let mut st = self.state.lock().unwrap();
        st.pending_drains.retain(|h| !h.is_finished());
        st.pending_drains.push(drain);
    }

    /// 安全關閉並停用註冊表（CAS 提交後發布失敗或環境失效時呼叫，確保舊連線斷開、撤銷公告且舊配對失效）。
    fn fail_safe_shutdown(&self, code: &'static str, reason: &'static str, now: SystemTime) {
        let old = {
            let mut st = self.state.lock().unwrap();
            st.latest_announce_seq = st.latest_announce_seq.saturating_add(1);
            st.last_reason = Some((code, reason));
            st.active.take()
        };
        if let Some(old) = old {
            self.record_released_port(old.port);
            let (ann, drain) = old.stop_async_drain(&self.handle);
            self.withdraw_announcement_async(ann);
            self.push_drain(drain);
        }
        self.registry.deactivate(now_unix_ms(now));
    }

    /// 獨立同鑰續簽檢查（同步版，供已持有設定鎖或同步呼叫端使用）：剩餘 14 天內原位換上新序號與
    /// 新 90 天葉憑證（SPKI 不變），保留原 `GenerationCancel` 與原 `listener_generation`，不斷開既有連線。
    pub fn renew_if_due(&self, now: SystemTime) -> Result<bool, admin::Error> {
        let (generation, san) = {
            let st = self.state.lock().unwrap();
            let Some(srv) = st.active.as_ref() else {
                return Ok(false);
            };
            if !srv.material.needs_renewal(now) {
                return Ok(false);
            }
            (srv.material.generation.clone(), srv.san.clone())
        };

        let staged = self
            .keys
            .stage_renew_cert_same_key(&generation, &san, now)
            .map_err(|e| {
                crate::log_warn!("附近连接证书定时续签暂备失败：{e}");
                ERR_TLS_UNAVAILABLE
            })?;

        self.commit_staged_renewal(generation, san, staged)
    }

    /// 非同步同鑰續簽（與 PATCH 共用 `Admin::lock_settings`）：
    /// 先在鎖外透過 `spawn_blocking` 簽發並暫備新憑證，取鎖後重驗世代與 SAN 再原子提交並原位換 acceptor。
    pub async fn renew_if_due_with_admin(
        self: &Arc<Self>,
        admin: &Admin,
        now: SystemTime,
    ) -> Result<bool, admin::Error> {
        let target = {
            let st = self.state.lock().unwrap();
            st.active
                .as_ref()
                .filter(|srv| srv.material.needs_renewal(now))
                .map(|srv| (srv.material.generation.clone(), srv.san.clone()))
        };
        let Some((generation, san)) = target else {
            return Ok(false);
        };

        let keys = self.keys.clone();
        let gen_for_stage = generation.clone();
        let san_for_stage = san.clone();
        let staged = tokio::task::spawn_blocking(move || {
            keys.stage_renew_cert_same_key(&gen_for_stage, &san_for_stage, now)
        })
        .await
        .map_err(|e| {
            crate::log_warn!("附近连接证书定时续签工作线程中止：{e}");
            ERR_TLS_UNAVAILABLE
        })?
        .map_err(|e| {
            crate::log_warn!("附近连接证书定时续签暂备失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;

        let _guard = admin.lock_settings().await;
        self.commit_staged_renewal(generation, san, staged)
    }

    fn commit_staged_renewal(
        &self,
        generation: String,
        san: CertSan,
        staged: StagedCertRenewal,
    ) -> Result<bool, admin::Error> {
        let mut st = self.state.lock().unwrap();
        let Some(srv) = st.active.as_mut() else {
            return Ok(false);
        };
        if srv.material.generation != generation || srv.san != san {
            return Ok(false);
        }
        let renewed = staged.commit().map_err(|e| {
            crate::log_warn!("附近连接证书定时续签提交失败：{e}");
            ERR_TLS_UNAVAILABLE
        })?;
        srv.swap_acceptor_keep_connections(renewed, san)?;
        Ok(true)
    }

    /// 啟動背景續簽排程（共用 `Admin::lock_settings`），避免長時間運行的 Core 在第 90 天過期。
    pub fn spawn_renewal_scheduler(
        self: &Arc<Self>,
        admin: Arc<Admin>,
        interval: Duration,
        mut stop: watch::Receiver<bool>,
    ) -> JoinHandle<()> {
        let rt = Arc::clone(self);
        self.handle.spawn(async move {
            let mut ticker = tokio::time::interval(interval);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            ticker.tick().await;
            loop {
                let tick = tokio::select! {
                    biased;
                    _ = stop.wait_for(|stopped| *stopped) => false,
                    _ = ticker.tick() => true,
                };
                if !tick {
                    break;
                }
                let now = (rt.clock)();
                if let Err(err) = rt.renew_if_due_with_admin(&admin, now).await {
                    crate::log_warn!("附近连接证书定期续签失败：{}", err.2);
                }
            }
        })
    }

    /// 非同步啟動恢復（`Startup` 冪等重核快捷入口，與 PATCH 共用 `Admin::lock_settings`）。
    pub async fn restore_with_admin(
        self: &Arc<Self>,
        store: &Store,
        admin: &Admin,
        now: SystemTime,
    ) -> Result<Effective, admin::Error> {
        self.reconcile_with_admin(store, admin, ReconcileTrigger::Startup, now)
            .await
    }

    /// 統一的生命週期重核入口（啟動、喚醒、介面變更、週期重核均與 PATCH 共用 `Admin::lock_settings`）：
    /// - `ReconcileTrigger::Wake`：強制先廢止舊世代、斷開兩條已升級 WS、撤銷舊公告，
    ///   放鎖等待收尾完成後再重新枚舉介面與恢復服務，並重置所有失敗退避；
    /// - `ReconcileTrigger::Periodic`、`NetworkChange`：遵循指數退避（5 秒至 5 分鐘），遇到 `local_network_denied`
    ///   或 `invalid_interface` 或持續名稱衝突達上限時停止自動重試，直到設定改變、「重新检查」、喚醒或啟動；
    ///   服務健康時網卡變化照常重核（換址）；
    /// - 其餘觸發類型：若現有監聽與公告的介面、位址、埠、金鑰世代、實例名完全吻合且健康、不需續簽，
    ///   **冪等直接回傳現況**，絕不切斷既有連線或讓進行中的配對失效；
    /// - 若僅公告不健康或名稱衝突，只於背景重試公告（名稱衝突自動加 DNS-SD 後綴），不重建 TLS 監聽；
    /// - 若目標埠屬本實例 1 秒內剛釋放且短暫遭遇 `ERR_PORT_IN_USE`，放鎖於鎖外非同步每 50ms 重試最多 1 秒；
    /// - 外部占用或介面消失一律維持安全關閉並記錄對應的 `(reasonCode, reason)`，絕不偷換埠或換卡。
    pub async fn reconcile_with_admin(
        self: &Arc<Self>,
        store: &Store,
        admin: &Admin,
        trigger: ReconcileTrigger,
        now: SystemTime,
    ) -> Result<Effective, admin::Error> {
        match trigger {
            ReconcileTrigger::Startup | ReconcileTrigger::Wake => {
                self.state.lock().unwrap().retry.reset_all();
            }
            // 網卡變化不重置退避，也不解除名稱衝突、介面、權限三種暫停（避免容器網橋或路由器通告雜訊將退避歸零、使暫停失效）；暫停只由 PATCH、「重新检查」、喚醒與啟動解除。
            ReconcileTrigger::NetworkChange | ReconcileTrigger::Periodic => {}
        }

        if trigger == ReconcileTrigger::Wake {
            {
                let _guard = admin.lock_settings().await;
                self.shutdown();
                // 等收尾與重新公告的這幾秒照「正在发布」回報，不落到預設的 tls_unavailable。
                self.state.lock().unwrap().last_reason = Some(ANNOUNCING_IN_PROGRESS);
            }
            self.wait_pending_drains().await;
            // 有上限：worker 出錯時計數不會歸零，不能讓生命週期停在喚醒處理、收不到關閉訊號。
            if tokio::time::timeout(SHUTDOWN_SETTLE_WAIT, self.wait_announcements_settled())
                .await
                .is_err()
            {
                crate::log_warn!("唤醒时附近连接公告未能及时完成，继续恢复");
            }
        } else {
            self.wait_pending_drains().await;
        }

        let result = loop {
            let attempt = {
                let mut guard = admin.lock_settings().await;
                self.reconcile_locked_inner(store, Some(&mut guard), trigger, now)
            };
            match attempt {
                Ok(eff) => break Ok(eff),
                Err((err, Some(port))) if err.1 == ERR_PORT_IN_USE.1 => {
                    if let Some(deadline) = self.recently_released_deadline(port) {
                        let remaining = deadline.saturating_duration_since(Instant::now());
                        if !remaining.is_zero() {
                            tokio::time::sleep(remaining.min(OWN_PORT_REBIND_RETRY_STEP)).await;
                            continue;
                        }
                    }
                    break Err(err);
                }
                Err((err, _)) => break Err(err),
            }
        };
        self.reconcile_count.fetch_add(1, Ordering::Release);
        result
    }

    /// 記錄失敗退避並僅在原因碼變更時輸出一次警告日誌，避免持續失敗洗版。
    fn record_retry_failure(&self, code: &'static str, detail: &str, context: &str) {
        let should_log = self.state.lock().unwrap().retry.record_failure(
            code,
            Instant::now(),
            self.backoff_base,
        );
        if should_log {
            crate::log_warn!("{context}（{code}）：{detail}");
        }
    }

    /// 啟動完整背景生命週期任務（使用 `AppState` 共用的 `store`、`guidance` 與 `shutdown`）：
    /// 供 `server/src/main.rs` 與完整 HTTP 整合測試呼叫。
    pub fn spawn_lifecycle_for_state(
        self: &Arc<Self>,
        state: Arc<crate::AppState>,
        watcher: Arc<dyn NetworkWatcher>,
    ) -> JoinHandle<()> {
        self.spawn_lifecycle_for_state_with_interval(state, watcher, DEFAULT_RECHECK_INTERVAL)
    }

    /// 同 `spawn_lifecycle_for_state`，允許測試注入較短的重核間隔。
    pub fn spawn_lifecycle_for_state_with_interval(
        self: &Arc<Self>,
        state: Arc<crate::AppState>,
        watcher: Arc<dyn NetworkWatcher>,
        recheck_interval: Duration,
    ) -> JoinHandle<()> {
        self.bind_state(&state);
        let rt = Arc::clone(self);
        let shutdown = state.shutdown.subscribe();
        self.handle.spawn(async move {
            rt.run_lifecycle_loop(
                &state.store,
                &state.guidance,
                watcher,
                recheck_interval,
                shutdown,
            )
            .await;
        })
    }

    /// 啟動完整背景生命週期任務：啟動恢復、監聽 `NetworkWatcher` 喚醒與介面變更事件、定期續簽與
    /// 公告健康度重核；收到 `shutdown` 訊號時立即送出 goodbye、停入場並等待所有收尾完成。
    pub fn spawn_lifecycle(
        self: &Arc<Self>,
        store: Arc<Store>,
        admin: Arc<Admin>,
        watcher: Arc<dyn NetworkWatcher>,
        shutdown: watch::Receiver<bool>,
    ) -> JoinHandle<()> {
        self.spawn_lifecycle_with_interval(
            store,
            admin,
            watcher,
            DEFAULT_RECHECK_INTERVAL,
            shutdown,
        )
    }

    /// 同 `spawn_lifecycle`，允許測試注入較短的重核間隔。
    pub fn spawn_lifecycle_with_interval(
        self: &Arc<Self>,
        store: Arc<Store>,
        admin: Arc<Admin>,
        watcher: Arc<dyn NetworkWatcher>,
        recheck_interval: Duration,
        shutdown: watch::Receiver<bool>,
    ) -> JoinHandle<()> {
        self.bind_admin(&admin, Some(&store));
        let rt = Arc::clone(self);
        self.handle.spawn(async move {
            rt.run_lifecycle_loop(&store, &admin, watcher, recheck_interval, shutdown)
                .await;
        })
    }

    async fn run_lifecycle_loop(
        self: &Arc<Self>,
        store: &Store,
        admin: &Admin,
        watcher: Arc<dyn NetworkWatcher>,
        recheck_interval: Duration,
        mut shutdown: watch::Receiver<bool>,
    ) {
        let mut events = watcher.start(shutdown.clone());
        let now = (self.clock)();
        if let Err(err) = self
            .reconcile_with_admin(store, admin, ReconcileTrigger::Startup, now)
            .await
        {
            self.record_retry_failure(err.1, err.2, "启动恢复附近连接失败");
        }

        let mut ticker = tokio::time::interval(recheck_interval);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        ticker.tick().await;

        let mut events_open = true;
        loop {
            enum Action {
                Stop,
                Event(WatchEvent),
                EventsClosed,
                Recheck,
                Tick,
            }
            let action = if events_open {
                tokio::select! {
                    biased;
                    _ = shutdown.wait_for(|stopped| *stopped) => Action::Stop,
                    _ = self.recheck_requested.notified() => Action::Recheck,
                    ev = events.recv() => match ev {
                        Some(ev) => Action::Event(ev),
                        None => Action::EventsClosed,
                    },
                    _ = ticker.tick() => Action::Tick,
                }
            } else {
                tokio::select! {
                    biased;
                    _ = shutdown.wait_for(|stopped| *stopped) => Action::Stop,
                    _ = self.recheck_requested.notified() => Action::Recheck,
                    _ = ticker.tick() => Action::Tick,
                }
            };

            match action {
                Action::Stop => break,
                Action::EventsClosed => {
                    events_open = false;
                    if *shutdown.borrow() {
                        break;
                    }
                }
                Action::Event(WatchEvent::Wake) => {
                    let now = (self.clock)();
                    if let Err(err) = self
                        .reconcile_with_admin(store, admin, ReconcileTrigger::Wake, now)
                        .await
                    {
                        self.record_retry_failure(err.1, err.2, "唤醒后恢复附近连接失败");
                    }
                }
                // 使用者按「重新检查」：跟啟動一樣清掉暫停與退避，立刻重核一次。
                Action::Recheck => {
                    let now = (self.clock)();
                    {
                        let _guard = admin.lock_settings().await;
                        self.reset_name_conflict_for_recheck();
                    }
                    if let Err(err) = self
                        .reconcile_with_admin(store, admin, ReconcileTrigger::Startup, now)
                        .await
                    {
                        self.record_retry_failure(err.1, err.2, "重新检查附近连接失败");
                    }
                    self.recheck_done.fetch_add(1, Ordering::AcqRel);
                }
                Action::Event(WatchEvent::NetworkChanged) => {
                    let now = (self.clock)();
                    if let Err(err) = self
                        .reconcile_with_admin(store, admin, ReconcileTrigger::NetworkChange, now)
                        .await
                    {
                        self.record_retry_failure(err.1, err.2, "接口变化后重核附近连接失败");
                    }
                }
                Action::Tick => {
                    let now = (self.clock)();
                    if let Err(err) = self.renew_if_due_with_admin(admin, now).await {
                        crate::log_warn!("附近连接证书定期续签失败：{}", err.2);
                    }
                    if let Err(err) = self
                        .reconcile_with_admin(store, admin, ReconcileTrigger::Periodic, now)
                        .await
                    {
                        self.record_retry_failure(err.1, err.2, "周期重核附近连接失败");
                    }
                }
            }
        }

        // 優雅退出：截斷入場、取消所有現存連線、撤銷 DNS-SD 公告送出 goodbye 並關閉共用 daemon。
        self.shutdown_and_wait().await;
    }

    /// 持鎖單次重核（零阻塞 sleep、零鎖內 mDNS 阻塞）：
    /// - `Periodic` 若處於指數退避期間或權限／介面暫停中，立即跳過不重建監聽亦不重試公告；
    /// - 啟動／事件／週期重核在現行服務與目標狀態完全一致且健康時直接冪等回傳，不斷線；
    /// - 若僅公告不健康或名稱衝突，只於背景重試公告（名稱衝突自動加 DNS-SD 後綴），絕不重建 TLS 監聽；
    /// - 重建監聽時在鎖內只做 bind → listen → 更新註冊表，公告交由序列化背景 `spawn_blocking` 註冊。
    fn reconcile_locked_inner(
        self: &Arc<Self>,
        store: &Store,
        guard: Option<&mut SettingsGuard<'_>>,
        trigger: ReconcileTrigger,
        now: SystemTime,
    ) -> Result<Effective, (admin::Error, Option<u16>)> {
        let saved = store.guidance_settings().map_err(|e| {
            crate::log_warn!("读取连接引导设置失败：{e}");
            (ERR_STORAGE_UNAVAILABLE, None)
        })?;

        if !saved.enabled {
            self.shutdown();
            self.schedule_daemon_shutdown();
            self.state.lock().unwrap().retry.reset_all();
            let _ = self
                .keys
                .cleanup_unreferenced(saved.key_generation.as_deref());
            return Ok(Effective::default());
        }

        // 週期重核與網卡變化：若處於失敗退避期或已因本地網路權限被拒／介面消失／名稱衝突達上限暫停，跳過重試
        // （服務健康時照常往下，網卡變化要換址）。網卡變化時所選接口的解析結果（名稱、index、位址）真的跟上一次
        // 重核不同（路由器重開、拔插網線、Wi-Fi 關開、換址）：解除介面暫停並重置退避，立刻往下；本地網路權限的
        // 暫停照舊不重試；名稱衝突暫停時照常換址，但公告維持暫停。
        if matches!(
            trigger,
            ReconcileTrigger::Periodic | ReconcileTrigger::NetworkChange
        ) {
            let current = (trigger == ReconcileTrigger::NetworkChange).then(|| {
                saved
                    .interface_id
                    .as_deref()
                    .and_then(|id| self.target_snapshot(id))
            });
            let mut st = self.state.lock().unwrap();
            let changed = match (&current, &st.last_target) {
                (Some(now_seen), Some(before)) => now_seen != before,
                _ => false,
            };
            if changed {
                st.retry.clear_for_target_change();
            }
            let healthy_running = st
                .active
                .as_ref()
                .is_some_and(ActiveLanServer::announcement_healthy);
            let skip = if changed {
                st.retry.paused_for_permission
            } else {
                !healthy_running && st.retry.should_skip_periodic(Instant::now())
            };
            if skip {
                drop(st);
                return Ok(self.effective(&saved));
            }
        }

        let router = self.require_router().map_err(|err| (err, saved.port))?;

        let Some(interface_id) = saved.interface_id.as_deref() else {
            self.fail_safe_shutdown(ERR_INTERFACE.1, ERR_INTERFACE.2, now);
            self.record_retry_failure(ERR_INTERFACE.1, ERR_INTERFACE.2, "附近连接接口未配置");
            return Err((ERR_INTERFACE, None));
        };
        let Some(resolved) = self.resolver.resolve_target(interface_id) else {
            self.state.lock().unwrap().last_target = Some(None);
            self.fail_safe_shutdown(ERR_INTERFACE.1, ERR_INTERFACE.2, now);
            self.record_retry_failure(ERR_INTERFACE.1, ERR_INTERFACE.2, "附近连接接口不可用");
            return Err((ERR_INTERFACE, None));
        };
        let target_addrs = normalized_bind_addrs(&resolved.addrs);
        // 跟 `target_snapshot` 同一種寫法：沒有可用位址時記成找不到。
        self.state.lock().unwrap().last_target = Some(
            (!target_addrs.is_empty())
                .then(|| (resolved.name.clone(), resolved.index, target_addrs.clone())),
        );
        if target_addrs.is_empty() {
            self.fail_safe_shutdown(ERR_INTERFACE.1, ERR_INTERFACE.2, now);
            self.record_retry_failure(ERR_INTERFACE.1, ERR_INTERFACE.2, "附近连接接口无可用地址");
            return Err((ERR_INTERFACE, None));
        }

        let Some(key_gen) = saved.key_generation.as_deref() else {
            crate::log_warn!("连接引导已启用但缺少已提交的密钥世代，拒绝静默换钥");
            self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
            return Err((ERR_TLS_UNAVAILABLE, None));
        };
        let Some(port) = saved.port else {
            crate::log_warn!("连接引导已启用但缺少已记住的端口");
            self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
            return Err((ERR_TLS_UNAVAILABLE, None));
        };
        let Some(host) = saved
            .service_host
            .as_deref()
            .filter(|h| validate_service_host(h))
        else {
            crate::log_warn!("连接引导已启用但缺少有效的服务主机名");
            self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
            return Err((ERR_TLS_UNAVAILABLE, Some(port)));
        };

        let instance_name = saved
            .instance_name
            .clone()
            .unwrap_or_else(|| default_instance_name(host));

        // 非喚醒觸發時，若現行 TLS 監聽與目標設定完全一致且不需續簽：
        // - 公告健康：直接冪等保留不斷線；
        // - 公告仍在背景註冊中：直接回傳目前不生效狀態不重複派發；
        // - 僅公告不健康或名稱衝突：只重試公告（名稱衝突依 DNS-SD 慣例加後綴），絕不重建 TLS 監聽與世代！
        if trigger != ReconcileTrigger::Wake {
            let mut st = self.state.lock().unwrap();
            let config_matches = st.active.as_ref().is_some_and(|srv| {
                srv.interface_id == interface_id
                    && srv.interface_name == resolved.name
                    && srv.interface_index == resolved.index
                    && srv.bind_addrs == target_addrs
                    && srv.port == port
                    && srv.service_host == host
                    && srv.instance_name == instance_name
                    && srv.material.generation == key_gen
                    && !srv.material.needs_renewal(now)
            });
            if config_matches {
                let srv = st.active.as_ref().unwrap();
                if srv.announcement_healthy() {
                    let eff = Effective {
                        effective: true,
                        authority: Some(srv.authority_string()),
                        spki_sha256: Some(srv.material.spki_sha256_base64url()),
                        reason: None,
                        reason_code: None,
                    };
                    st.last_reason = None;
                    st.retry.record_success();
                    drop(st);
                    if let Some(guard) = guard {
                        guard.mark_published(saved.revision);
                    }
                    return Ok(eff);
                }
                if srv.announcement_pending {
                    drop(st);
                    return Ok(self.effective(&saved));
                }

                // 只重試公告，不碰 TLS 監聽、不取消既有 WS、不更換 listener_generation！
                let health = srv.announcement_health();
                if health == AnnouncementHealth::NameConflict {
                    let next_attempt = srv.conflict_suffix_attempt.saturating_add(1);
                    let base_instance_name = srv.instance_name.clone();
                    if next_attempt > MAX_NAME_CONFLICT_RETRIES {
                        st.last_reason = Some((ERR_NAME_CONFLICT.1, ERR_NAME_CONFLICT.2));
                        if st.retry.pause_name_conflict() {
                            crate::log_warn!(
                                "附近连接实例名称「{}」连续冲突超过上限，暂停自动重试",
                                base_instance_name
                            );
                        }
                        drop(st);
                        return Ok(self.effective(&saved));
                    }
                    let seq = st.latest_announce_seq.saturating_add(1);
                    st.latest_announce_seq = seq;
                    let srv_mut = st.active.as_mut().unwrap();
                    srv_mut.conflict_suffix_attempt = next_attempt;
                    srv_mut.announced_instance_name =
                        suffixed_instance_name(&srv_mut.instance_name, next_attempt);
                    let old_ann = srv_mut.announcement.take();
                    srv_mut.announcement_pending = true;
                    srv_mut.announce_seq = seq;
                    let lgen = srv_mut.listener_generation();
                    let spec = srv_mut.build_announcement();
                    // 自動加後綴重新公告期間照「正在发布」回報（頁面自動重讀）；只有達到上限暫停時才是 name_conflict。
                    st.last_reason = Some(ANNOUNCING_IN_PROGRESS);
                    drop(st);
                    self.enqueue_announce_job(AnnounceJob {
                        seq,
                        revision: Some(saved.revision),
                        listener_generation: lgen,
                        withdraw_first: old_ann,
                        register: Some(spec),
                        teardown_listener_on_error: false,
                        shutdown_daemon: false,
                        now,
                    });
                    return Ok(self.effective(&saved));
                }

                // 一般公告不健康（例如 IpDel／Error／set_healthy(false)）：只重建公告，保留監聽。
                let seq = st.latest_announce_seq.saturating_add(1);
                st.latest_announce_seq = seq;
                let srv_mut = st.active.as_mut().unwrap();
                let old_ann = srv_mut.announcement.take();
                srv_mut.announcement_pending = true;
                srv_mut.announce_seq = seq;
                let lgen = srv_mut.listener_generation();
                let spec = srv_mut.build_announcement();
                st.last_reason = Some(ANNOUNCING_IN_PROGRESS);
                drop(st);
                self.enqueue_announce_job(AnnounceJob {
                    seq,
                    revision: Some(saved.revision),
                    listener_generation: lgen,
                    withdraw_first: old_ann,
                    register: Some(spec),
                    teardown_listener_on_error: false,
                    shutdown_daemon: false,
                    now,
                });
                return Ok(self.effective(&saved));
            }
        }

        let san = CertSan::new(host, target_addrs.iter().map(|b| b.ip)).map_err(|e| {
            crate::log_warn!("构造恢复证书 SAN 失败：{e}");
            self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
            (ERR_TLS_UNAVAILABLE, Some(port))
        })?;

        // 先驗證並載入已提交世代，成功後才清理未引用目錄。
        let loaded = self.keys.load_generation(key_gen).map_err(|e| {
            crate::log_warn!("加载已记住的附近连接密钥失败（拒绝静默换钥）：{e}");
            self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
            (ERR_TLS_UNAVAILABLE, Some(port))
        })?;

        // 先暫備續簽，絕不在綁埠成功前覆寫磁碟 cert.der。
        let staged_renewal = if loaded.needs_renewal(now) || !loaded.matches_san(&san) {
            Some(
                self.keys
                    .stage_renew_cert_same_key(key_gen, &san, now)
                    .map_err(|e| {
                        crate::log_warn!("恢复阶段暂备同钥续签失败：{e}");
                        self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
                        (ERR_TLS_UNAVAILABLE, Some(port))
                    })?,
            )
        } else {
            None
        };

        // 換址或恢復前先取出原監聽：若為同介面同埠重疊位址直接移交 `Arc<TcpListener>`，
        // 舊世代連線立即取消，舊公告交給序列化背景執行緒送出 goodbye（絕不在鎖內同步等待）。
        let old_server = self.state.lock().unwrap().active.take();
        let mut kept_bound = Vec::new();
        let mut old_announcement = None;
        let mut addrs_to_bind = target_addrs.clone();
        if let Some(old) = old_server {
            self.record_released_port(old.port);
            let can_handover_socket = !resolved.enforce_device_bind
                || (old.interface_name == resolved.name && old.interface_index == resolved.index);
            let keep_set: BTreeSet<BindAddr> = if old.port == port && can_handover_socket {
                let old_set: BTreeSet<BindAddr> = old.bind_addrs.iter().copied().collect();
                target_addrs
                    .iter()
                    .copied()
                    .filter(|a| old_set.contains(a))
                    .collect()
            } else {
                BTreeSet::new()
            };
            let (kept, old_ann, drain) = old.stop_and_split_listeners(&self.handle, &keep_set);
            self.push_drain(drain);
            old_announcement = old_ann;
            kept_bound = kept;
            addrs_to_bind.retain(|a| !keep_set.contains(a));
        }

        let device_bind = resolved
            .enforce_device_bind
            .then_some((resolved.name.as_str(), resolved.index));

        let mut bound = kept_bound;
        if !addrs_to_bind.is_empty() {
            let prepared = match bind_exact_port_on_interface(&addrs_to_bind, port, device_bind) {
                Ok(socks) => socks,
                Err(err) => {
                    drop(staged_renewal);
                    drop(bound);
                    self.withdraw_announcement_async(old_announcement);
                    self.fail_safe_shutdown(err.1, err.2, now);
                    return Err((err, Some(port)));
                }
            };
            match prepared.into_bound_listeners(&self.handle) {
                Ok(list) => bound.extend(list),
                Err(err) => {
                    crate::log_warn!("恢复监听 listen 失败：{err}");
                    drop(staged_renewal);
                    drop(bound);
                    self.withdraw_announcement_async(old_announcement);
                    self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
                    return Err((ERR_TLS_UNAVAILABLE, Some(port)));
                }
            }
        }
        bound.sort_by_key(|b| b.bind_addr);

        let material = match staged_renewal {
            Some(staged) => staged.commit().map_err(|e| {
                crate::log_warn!("恢复阶段提交同钥续签失败：{e}");
                self.withdraw_announcement_async(old_announcement.take());
                self.fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, now);
                (ERR_TLS_UNAVAILABLE, Some(port))
            })?,
            None => loaded,
        };

        let listener_gen = alloc_listener_gen();
        let mut server = match ActiveLanServer::start(
            &self.handle,
            bound,
            ActiveServerConfig {
                interface_id: interface_id.to_string(),
                interface_name: resolved.name.clone(),
                interface_index: resolved.index,
                instance_name,
                port,
                service_host: host.to_string(),
                san,
                material,
                listener_generation: listener_gen,
                router,
                limits: Arc::clone(&self.limits),
            },
        ) {
            Ok(srv) => srv,
            Err(err) => {
                self.withdraw_announcement_async(old_announcement);
                self.fail_safe_shutdown(err.1, err.2, now);
                return Err((err, Some(port)));
            }
        };

        // 名稱衝突達上限暫停期間換址：監聽照常換到新位址，公告維持暫停，等「重新检查」、改名或喚醒。
        if self.state.lock().unwrap().retry.paused_for_name_conflict {
            {
                let mut st = self.state.lock().unwrap();
                st.latest_announce_seq = st.latest_announce_seq.saturating_add(1);
                server.conflict_suffix_attempt = MAX_NAME_CONFLICT_RETRIES;
                st.active = Some(server);
                st.last_reason = Some((ERR_NAME_CONFLICT.1, ERR_NAME_CONFLICT.2));
            }
            self.registry
                .activate(key_gen.to_string(), listener_gen, now_unix_ms(now));
            let _ = self.keys.cleanup_unreferenced(Some(key_gen));
            self.withdraw_announcement_async(old_announcement);
            return Ok(self.effective(&saved));
        }

        // 鎖內只完成 listen 與更新註冊表；撤銷舊公告與註冊新公告交由鎖外序列化背景執行緒處理。
        let announcement = server.build_announcement();
        let seq = {
            let mut st = self.state.lock().unwrap();
            let next_seq = st.latest_announce_seq.saturating_add(1);
            st.latest_announce_seq = next_seq;
            server.announcement_pending = true;
            server.announce_seq = next_seq;
            st.active = Some(server);
            st.last_reason = Some(ANNOUNCING_IN_PROGRESS);
            next_seq
        };
        self.registry
            .activate(key_gen.to_string(), listener_gen, now_unix_ms(now));
        let _ = self.keys.cleanup_unreferenced(Some(key_gen));
        self.enqueue_announce_job(AnnounceJob {
            seq,
            revision: Some(saved.revision),
            listener_generation: listener_gen,
            withdraw_first: old_announcement,
            register: Some(announcement),
            teardown_listener_on_error: true,
            shutdown_daemon: false,
            now,
        });
        Ok(self.effective(&saved))
    }
}

/// 序列化背景 DNS-SD 公告 worker：依序在 `spawn_blocking` 送出舊公告 goodbye 並註冊新公告，
/// 完成後重新取得 B 的設定鎖、核對 revision 與監聽世代，再掛上公告並呼叫 `SettingsGuard::mark_published`。
async fn run_announce_worker(
    weak: Weak<LanTlsRuntime>,
    mut rx: mpsc::UnboundedReceiver<AnnounceJob>,
) {
    while let Some(mut job) = rx.recv().await {
        let Some(rt) = weak.upgrade() else {
            // Runtime 已釋放：確保仍送出 goodbye 避免殘留。
            if let Some(old_ann) = job.withdraw_first.take() {
                let _ = tokio::task::spawn_blocking(move || old_ann.withdraw()).await;
            }
            break;
        };

        // 1. 先在背景執行緒撤銷舊公告（送出 goodbye），絕不持設定鎖或 state 鎖。
        if let Some(old_ann) = job.withdraw_first.take() {
            let _ = rt.handle.spawn_blocking(move || old_ann.withdraw()).await;
        }

        // 停用之後：前面的撤銷都做完了，沒有更新的公告排在後面時關閉共用 daemon。
        if job.shutdown_daemon {
            let still_disabled = {
                let st = rt.state.lock().unwrap();
                st.latest_announce_seq == job.seq && st.active.is_none()
            };
            if still_disabled {
                let advertiser = Arc::clone(&rt.advertiser);
                let _ = rt
                    .handle
                    .spawn_blocking(move || advertiser.shutdown())
                    .await;
            } else {
                rt.daemon_live.store(true, Ordering::Release);
            }
        }

        // 2. 若本次需註冊新公告，核對是否已被更新作業取代；未取代則在背景執行緒註冊。
        if let Some(spec) = job.register.take() {
            let still_current = rt.state.lock().unwrap().latest_announce_seq == job.seq;
            if still_current {
                rt.daemon_live.store(true, Ordering::Release);
                let advertiser = Arc::clone(&rt.advertiser);
                let reg_res = rt
                    .handle
                    .spawn_blocking(move || advertiser.register(&spec))
                    .await
                    .unwrap_or_else(|e| {
                        Err(AnnounceError::other(format!("公告工作线程中止：{e}")))
                    });
                finish_announce_job(&rt, &job, reg_res).await;
            }
        }

        if rt.announce_in_flight.fetch_sub(1, Ordering::AcqRel) == 1 {
            rt.announce_idle.notify_waiters();
        }
    }
}

/// 背景公告完成後重新取回 B 的設定鎖、核對 revision 與世代並套用成功／失敗結果。
async fn finish_announce_job(
    rt: &Arc<LanTlsRuntime>,
    job: &AnnounceJob,
    reg_res: Result<Box<dyn ActiveAnnouncement>, AnnounceError>,
) {
    // 視綁定模式取得 B 的設定鎖（`SettingsGuard`），確與 PATCH／重核共用同一把鎖。
    let app_arc = match rt.admin_hook.get() {
        Some(AdminHook::App(w)) => w.upgrade(),
        _ => None,
    };
    let direct_pair = match rt.admin_hook.get() {
        Some(AdminHook::Direct { admin, store }) => admin
            .upgrade()
            .map(|a| (a, store.as_ref().and_then(Weak::upgrade))),
        _ => None,
    };

    let mut stale_to_withdraw: Option<Box<dyn ActiveAnnouncement>> = None;
    let mut deferred_withdraw: Option<Box<dyn ActiveAnnouncement>> = None;

    if let Some(app) = app_arc {
        let mut guard = app.guidance.lock_settings().await;
        let rev_ok = match (job.revision, app.store.guidance_settings()) {
            (Some(rev), Ok(saved)) => Ok(saved.enabled && saved.revision == rev),
            (None, Ok(saved)) => Ok(saved.enabled),
            (_, Err(err)) => Err(err.to_string()),
        };
        apply_announce_result_locked(
            rt,
            job,
            rev_ok,
            Some(&mut guard),
            reg_res,
            &mut stale_to_withdraw,
            &mut deferred_withdraw,
        );
    } else if let Some((admin, store)) = direct_pair {
        let mut guard = admin.lock_settings().await;
        let rev_ok = match (job.revision, store.as_ref().map(|s| s.guidance_settings())) {
            (Some(rev), Some(Ok(saved))) => Ok(saved.enabled && saved.revision == rev),
            (None, Some(Ok(saved))) => Ok(saved.enabled),
            (_, Some(Err(err))) => Err(err.to_string()),
            (_, None) => Ok(true),
        };
        apply_announce_result_locked(
            rt,
            job,
            rev_ok,
            Some(&mut guard),
            reg_res,
            &mut stale_to_withdraw,
            &mut deferred_withdraw,
        );
    } else {
        apply_announce_result_locked(
            rt,
            job,
            Ok(true),
            None,
            reg_res,
            &mut stale_to_withdraw,
            &mut deferred_withdraw,
        );
    }

    // 鎖外送出已過期公告的 goodbye，避免洩漏。
    for ann in [stale_to_withdraw, deferred_withdraw].into_iter().flatten() {
        let _ = rt.handle.spawn_blocking(move || ann.withdraw()).await;
    }
}

/// `rev_ok` 是設定核對的結果；讀 SQLite 失敗時是 `Err`：核對不了就撤銷新公告，但序號與世代仍相符時要清掉
/// 「公告中」並進入退避（記 `broadcast_unavailable` 與日誌），下一輪重試；以前停在「正在发布」直到下一次 PATCH。
fn apply_announce_result_locked(
    rt: &Arc<LanTlsRuntime>,
    job: &AnnounceJob,
    rev_ok: Result<bool, String>,
    guard: Option<&mut SettingsGuard<'_>>,
    reg_res: Result<Box<dyn ActiveAnnouncement>, AnnounceError>,
    stale_to_withdraw: &mut Option<Box<dyn ActiveAnnouncement>>,
    deferred_withdraw: &mut Option<Box<dyn ActiveAnnouncement>>,
) {
    let mut st = rt.state.lock().unwrap();
    let current = st.latest_announce_seq == job.seq
        && st.active.as_ref().is_some_and(|srv| {
            srv.listener_generation() == job.listener_generation && srv.announce_seq == job.seq
        });
    let storage_error = rev_ok.as_ref().err().cloned();
    let matches = current && rev_ok.unwrap_or(false);

    if let (true, Some(detail)) = (current, storage_error) {
        if let Ok(ann) = reg_res {
            *stale_to_withdraw = Some(ann);
        }
        if let Some(srv) = st.active.as_mut() {
            srv.announcement_pending = false;
        }
        st.last_reason = Some((ERR_BROADCAST_UNAVAILABLE.1, ERR_BROADCAST_UNAVAILABLE.2));
        if st
            .retry
            .record_failure(ERR_BROADCAST_UNAVAILABLE.1, Instant::now(), rt.backoff_base)
        {
            crate::log_warn!("附近连接公告完成后读取设置失败，稍后重试：{detail}");
        }
        return;
    }

    if !matches {
        if let Ok(ann) = reg_res {
            *stale_to_withdraw = Some(ann);
        }
        return;
    }

    match reg_res {
        Ok(active_ann) => {
            if let Some(srv) = st.active.as_mut() {
                srv.announcement = Some(active_ann);
                srv.announcement_pending = false;
            }
            st.last_reason = None;
            st.retry.record_success();
            drop(st);
            if let (Some(guard), Some(rev)) = (guard, job.revision) {
                guard.mark_published(rev);
            }
        }
        Err(err) => {
            let admin_err = announce_error_to_admin(&err);
            let should_log = st
                .retry
                .record_failure(admin_err.1, Instant::now(), rt.backoff_base);
            if should_log {
                crate::log_warn!(
                    "后台注册附近连接 DNS-SD 公告失败（{}）：{}",
                    admin_err.1,
                    err.detail
                );
            }
            st.last_reason = Some((admin_err.1, admin_err.2));
            let teardown = job.teardown_listener_on_error || err.permission_denied;
            if teardown {
                let old = st.active.take();
                st.latest_announce_seq = st.latest_announce_seq.saturating_add(1);
                drop(st);
                if let Some(old_srv) = old {
                    rt.record_released_port(old_srv.port);
                    let (old_ann, drain) = old_srv.stop_async_drain(&rt.handle);
                    *deferred_withdraw = old_ann;
                    rt.push_drain(drain);
                }
                rt.registry.deactivate(now_unix_ms(job.now));
            } else if let Some(srv) = st.active.as_mut() {
                // 僅重試公告失敗（非權限拒絕）：保留 TLS 監聽與既有連線，不誤報 tls_unavailable。
                srv.announcement_pending = false;
            }
        }
    }
}

enum PreparedKey {
    /// 沿用現有金鑰與現有憑證，無需磁碟寫入。
    Existing(LoadedKeyMaterial),
    /// 暫備的同鑰續簽憑證（publish 時才 rename，Drop 自動清暫存）。
    Renewed(StagedCertRenewal),
    /// 暫備的全新金鑰世代（publish 時 mark_committed，Drop 自動回滾目錄）。
    Rotated(StagedGeneration),
}

enum PreparedBind {
    /// 停用，不綁埠。
    Disable,
    /// 同址同埠同介面且監聽運行中：保留全部現有監聽器。
    KeepExisting,
    /// 重疊換址且同介面同埠：從舊監聽器移交 `keep_addrs`，新增位址使用預先綁好的 `extra_sockets`。
    OverlapHandover {
        keep_addrs: BTreeSet<BindAddr>,
        extra_sockets: Option<PreparedSockets>,
    },
    /// 非重疊換址／換埠／初次啟用：全部使用預先綁好的 `PreparedSockets`。
    FreshSockets(PreparedSockets),
}

struct PreparedLan {
    runtime: Arc<LanTlsRuntime>,
    now: SystemTime,
    enabled: bool,
    rotate_key: bool,
    interface_id: Option<String>,
    interface_name: Option<String>,
    interface_index: u32,
    instance_name: Option<String>,
    service_host: Option<String>,
    port: Option<u16>,
    san: Option<CertSan>,
    key: Option<PreparedKey>,
    bind: PreparedBind,
}

impl Prepared for PreparedLan {
    fn before_save(&mut self) -> Result<(), admin::Error> {
        if !self.enabled {
            // 停用先截斷入場、取消現存連線並撤銷公告，再提交 SQLite；即使儲存失敗也維持安全關閉。
            self.runtime.shutdown();
        }
        Ok(())
    }

    fn publish(mut self: Box<Self>, saved: &Settings) -> Result<(), admin::Error> {
        if !saved.enabled {
            self.runtime.shutdown();
            // 停用：撤銷之後關閉共用 daemon（釋放 5353 埠與執行緒）；再啟用時重建。
            self.runtime.schedule_daemon_shutdown();
            return Ok(());
        }

        // SQLite CAS 已提交 `saved`：若此次包含已落盤並寫入 SQLite 的新世代金鑰，必須立刻保留，
        // 避免後續 listen／register 失敗導致 Drop 誤刪已提交的世代目錄而無法重啟恢復。
        let committed_key = match self.key.take() {
            Some(PreparedKey::Rotated(staged))
                if saved.key_generation.as_deref() == Some(staged.material.generation.as_str()) =>
            {
                Some((PreparedKey::Existing(staged.mark_committed()), true))
            }
            Some(other) => Some((other, false)),
            None => None,
        };

        // 測試可注入 CAS 提交後的 publish 失敗點，驗證安全關閉與不虛報回滾（同時已提交的新世代留在磁碟）。
        #[cfg(test)]
        if self.runtime.fail_publish_once.swap(false, Ordering::SeqCst) {
            self.runtime
                .fail_safe_shutdown(ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2, self.now);
            return Err(ERR_TLS_UNAVAILABLE);
        }

        // 設定變更（PATCH）重置所有失敗退避與權限暫停，使使用者重新檢查或改名時立即重試。
        self.runtime.state.lock().unwrap().retry.reset_all();

        let res = self.publish_inner(saved, committed_key);
        if let Err(err) = res {
            // CAS 已提交後的任何失敗一律安全關閉、停用舊世代並回報不生效，
            // 保留 broadcast_unavailable／local_network_denied／name_conflict／tls_unavailable 原因碼。
            let report_err = if matches!(
                err.1,
                "broadcast_unavailable"
                    | "local_network_denied"
                    | "name_conflict"
                    | "tls_unavailable"
            ) {
                err
            } else {
                ERR_TLS_UNAVAILABLE
            };
            self.runtime
                .fail_safe_shutdown(report_err.1, report_err.2, self.now);
            crate::log_warn!(
                "连接引导提交后发布失败（已安全关闭，{}）：{}",
                report_err.1,
                report_err.2
            );
            return Err(report_err);
        }
        Ok(())
    }
}

impl PreparedLan {
    fn publish_inner(
        &mut self,
        saved: &Settings,
        committed_key: Option<(PreparedKey, bool)>,
    ) -> Result<(), admin::Error> {
        let port = self.port.ok_or(ERR_TLS_UNAVAILABLE)?;
        let service_host = self.service_host.take().ok_or(ERR_TLS_UNAVAILABLE)?;
        let san = self.san.take().ok_or(ERR_TLS_UNAVAILABLE)?;
        let interface_id = self.interface_id.take().ok_or(ERR_TLS_UNAVAILABLE)?;
        let interface_name = self.interface_name.take().ok_or(ERR_TLS_UNAVAILABLE)?;
        let interface_index = self.interface_index;
        let instance_name = self
            .instance_name
            .take()
            .unwrap_or_else(|| default_instance_name(&service_host));

        // 1. 先將新增位址的 socket 轉成 listen 狀態（失敗時尚未動到原監聽或磁碟憑證）。
        let new_bound = match std::mem::replace(&mut self.bind, PreparedBind::Disable) {
            PreparedBind::Disable => return Ok(()),
            PreparedBind::KeepExisting => None,
            PreparedBind::FreshSockets(socks) => Some((
                BTreeSet::new(),
                socks
                    .into_bound_listeners(&self.runtime.handle)
                    .map_err(|e| {
                        crate::log_warn!("启动附近连接新监听 listen 失败：{e}");
                        ERR_TLS_UNAVAILABLE
                    })?,
            )),
            PreparedBind::OverlapHandover {
                keep_addrs,
                extra_sockets,
            } => {
                let extra_bound = match extra_sockets {
                    Some(socks) => {
                        socks
                            .into_bound_listeners(&self.runtime.handle)
                            .map_err(|e| {
                                crate::log_warn!("启动重叠加址新监听 listen 失败：{e}");
                                ERR_TLS_UNAVAILABLE
                            })?
                    }
                    None => Vec::new(),
                };
                Some((keep_addrs, extra_bound))
            }
        };

        // 2. 取得已提交的新世代或提交暫備的同鑰續簽憑證。
        let (material, key_rotated) = match committed_key.ok_or(ERR_TLS_UNAVAILABLE)? {
            (PreparedKey::Existing(m), rotated) => (m, rotated),
            (PreparedKey::Renewed(staged), _) => {
                let m = staged.commit().map_err(|e| {
                    crate::log_warn!("提交同钥续签证书失败：{e}");
                    ERR_TLS_UNAVAILABLE
                })?;
                (m, false)
            }
            (PreparedKey::Rotated(staged), _) => (staged.mark_committed(), true),
        };

        let now_ms = now_unix_ms(self.now);

        match new_bound {
            None => {
                // 同址同埠同介面且監聽仍在運行：鎖內只更新 acceptor／註冊表，
                // 若需重新公告則將舊公告撤銷與新公告註冊交給背景 worker，絕不阻塞設定鎖。
                let mut st = self.runtime.state.lock().unwrap();
                let Some(srv) = st.active.as_ref() else {
                    return Err(ERR_TLS_UNAVAILABLE);
                };
                let need_reannounce =
                    srv.instance_name != instance_name || !srv.announcement_healthy();
                let next_seq = if need_reannounce {
                    let s = st.latest_announce_seq.saturating_add(1);
                    st.latest_announce_seq = s;
                    Some(s)
                } else {
                    None
                };

                let srv = st.active.as_mut().unwrap();
                let old_announcement = if need_reannounce {
                    srv.announcement.take()
                } else {
                    None
                };
                let key_changed = self.rotate_key
                    || key_rotated
                    || srv.material.generation != material.generation;
                if key_changed {
                    // 明示換鑰：換新世代、立即取消舊世代連線、更新註冊表。
                    let new_lgen = alloc_listener_gen();
                    srv.swap_key_and_cancel(material.clone(), san, new_lgen)?;
                } else if srv.cert_differs(&material) || srv.san != san {
                    // 只改名稱或同鑰續簽（未換鑰、未換址、未換埠）：保留既有連線與世代。
                    srv.swap_acceptor_keep_connections(material.clone(), san)?;
                }

                if srv.instance_name != instance_name {
                    srv.instance_name = instance_name.clone();
                    srv.announced_instance_name = instance_name;
                    srv.conflict_suffix_attempt = 0;
                }
                let lgen = srv.listener_generation();
                let pending_job = next_seq.map(|seq| {
                    srv.announcement_pending = true;
                    srv.announce_seq = seq;
                    let spec = srv.build_announcement();
                    AnnounceJob {
                        seq,
                        revision: Some(saved.revision),
                        listener_generation: lgen,
                        withdraw_first: old_announcement,
                        register: Some(spec),
                        teardown_listener_on_error: false,
                        shutdown_daemon: false,
                        now: self.now,
                    }
                });
                if pending_job.is_some() {
                    st.last_reason = Some(ANNOUNCING_IN_PROGRESS);
                } else {
                    st.last_reason = None;
                }
                drop(st);

                if key_changed {
                    self.runtime
                        .registry
                        .activate(material.generation.clone(), lgen, now_ms);
                }
                if let Some(job) = pending_job {
                    self.runtime.enqueue_announce_job(job);
                }
            }
            Some((keep_addrs, mut fresh_bound)) => {
                // 換址（含重疊移交）、換卡、換埠或初次啟動：
                // 嚴格遵守 bind → CAS → listen → register；鎖內只完成 listen 與更新註冊表，
                // 撤銷舊公告與註冊新公告交給序列化背景 `spawn_blocking` 任務（絕不阻塞設定鎖）。
                let router = self.runtime.require_router()?;
                let old_server = self.runtime.state.lock().unwrap().active.take();
                let mut old_announcement = None;
                if let Some(old) = old_server {
                    self.runtime.record_released_port(old.port);
                    let (kept, old_ann, drain) =
                        old.stop_and_split_listeners(&self.runtime.handle, &keep_addrs);
                    self.runtime.push_drain(drain);
                    old_announcement = old_ann;
                    fresh_bound.extend(kept);
                }
                if fresh_bound.is_empty() {
                    self.runtime.withdraw_announcement_async(old_announcement);
                    return Err(ERR_TLS_UNAVAILABLE);
                }
                // 依 BindAddr 排序保持順序穩定。
                fresh_bound.sort_by_key(|b| b.bind_addr);

                let new_lgen = alloc_listener_gen();
                let mut new_server = match ActiveLanServer::start(
                    &self.runtime.handle,
                    fresh_bound,
                    ActiveServerConfig {
                        interface_id,
                        interface_name,
                        interface_index,
                        instance_name,
                        port,
                        service_host,
                        san,
                        material: material.clone(),
                        listener_generation: new_lgen,
                        router,
                        limits: Arc::clone(&self.runtime.limits),
                    },
                ) {
                    Ok(srv) => srv,
                    Err(err) => {
                        self.runtime.withdraw_announcement_async(old_announcement);
                        return Err(err);
                    }
                };

                let ann_spec = new_server.build_announcement();
                let seq = {
                    let mut st = self.runtime.state.lock().unwrap();
                    let next_seq = st.latest_announce_seq.saturating_add(1);
                    st.latest_announce_seq = next_seq;
                    new_server.announcement_pending = true;
                    new_server.announce_seq = next_seq;
                    st.active = Some(new_server);
                    st.last_reason = Some(ANNOUNCING_IN_PROGRESS);
                    next_seq
                };
                self.runtime
                    .registry
                    .activate(material.generation.clone(), new_lgen, now_ms);
                self.runtime.enqueue_announce_job(AnnounceJob {
                    seq,
                    revision: Some(saved.revision),
                    listener_generation: new_lgen,
                    withdraw_first: old_announcement,
                    register: Some(ann_spec),
                    teardown_listener_on_error: true,
                    shutdown_daemon: false,
                    now: self.now,
                });
            }
        }

        let _ = self
            .runtime
            .keys
            .cleanup_unreferenced(saved.key_generation.as_deref());
        Ok(())
    }
}

impl ActiveLanServer {
    fn cert_differs(&self, other: &LoadedKeyMaterial) -> bool {
        self.material.cert_der != other.cert_der
    }
}

/// 讓 `Arc<LanTlsRuntime>` 直接實作 B 的 `admin::Runtime` trait。
impl AdminRuntime for Arc<LanTlsRuntime> {
    fn interfaces(&self) -> Vec<Interface> {
        self.resolver.interfaces()
    }

    fn warnings(&self, core: &[SocketAddr]) -> Vec<String> {
        self.resolver.warnings(core)
    }

    fn effective(&self, saved: &Settings) -> Effective {
        let st = self.state.lock().unwrap();
        if !saved.enabled {
            return Effective::default();
        }
        if let Some(srv) = st.active.as_ref() {
            if saved.port == Some(srv.port)
                && saved.key_generation.as_deref() == Some(srv.material.generation.as_str())
                && saved.interface_id.as_deref() == Some(srv.interface_id.as_str())
            {
                if srv.announcement_healthy() {
                    return Effective {
                        effective: true,
                        authority: Some(srv.authority_string()),
                        spki_sha256: Some(srv.material.spki_sha256_base64url()),
                        reason: None,
                        reason_code: None,
                    };
                }
                // 公告名稱衝突、不健康或正在背景發布中：回傳對應的公告原因碼，絕不誤報 tls_unavailable！
                let (code, reason) = match srv.announcement_health() {
                    AnnouncementHealth::NameConflict => (ERR_NAME_CONFLICT.1, ERR_NAME_CONFLICT.2),
                    _ if srv.announcement_pending => {
                        st.last_reason.unwrap_or(ANNOUNCING_IN_PROGRESS)
                    }
                    _ => st
                        .last_reason
                        .unwrap_or((ERR_BROADCAST_UNAVAILABLE.1, ERR_BROADCAST_UNAVAILABLE.2)),
                };
                return Effective {
                    effective: false,
                    authority: None,
                    spki_sha256: None,
                    reason: Some(reason),
                    reason_code: Some(code),
                };
            }
        }
        let (code, reason) = st
            .last_reason
            .unwrap_or((ERR_TLS_UNAVAILABLE.1, ERR_TLS_UNAVAILABLE.2));
        Effective {
            effective: false,
            authority: None,
            spki_sha256: None,
            reason: Some(reason),
            reason_code: Some(code),
        }
    }

    /// PATCH 取設定鎖前於鎖外等待先前停用／換址的非同步收尾，避免持鎖同步 `prepare` 阻塞。
    fn before_patch_unlocked(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async move {
            self.wait_pending_drains().await;
        })
    }

    /// PATCH 放掉設定鎖之後：最多等 [`PATCH_SETTLE_WAIT`] 讓這一次的公告完成，回應就能直接是「已生效」；
    /// 仍未完成時照 `announcing` 回報，頁面自動重讀。
    fn after_patch_unlocked(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async move {
            let _ =
                tokio::time::timeout(PATCH_SETTLE_WAIT, self.wait_announcements_settled()).await;
        })
    }

    /// 「重新检查」：通知生命週期迴圈清掉暫停與退避、立刻重核一次；最多等 [`RECHECK_WAIT`] 重核與公告完成。
    /// 生命週期沒在跑（測試、還沒啟動）時只等到上限。
    fn recheck(&self) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(async move {
            let before = self.recheck_done.load(Ordering::Acquire);
            self.recheck_requested.notify_one();
            let _ = tokio::time::timeout(RECHECK_WAIT, async {
                while self.recheck_done.load(Ordering::Acquire) == before {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                self.wait_announcements_settled().await;
            })
            .await;
        })
    }

    fn prepare(
        &self,
        old: &Settings,
        next: &mut Settings,
        patch: &NearbyPatch,
    ) -> Result<Box<dyn Prepared>, admin::Error> {
        let now = (self.clock)();
        if !patch.valid() {
            return Err(ERR_INVALID);
        }

        if !next.enabled {
            return Ok(Box::new(PreparedLan {
                runtime: Arc::clone(self),
                now,
                enabled: false,
                rotate_key: false,
                interface_id: None,
                interface_name: None,
                interface_index: 0,
                instance_name: None,
                service_host: None,
                port: None,
                san: None,
                key: None,
                bind: PreparedBind::Disable,
            }));
        }

        // 確認附近入口專用 Router 已晚綁定，未綁定前 fail-closed。
        let _ = self.require_router()?;

        let interface_id = next.interface_id.as_deref().ok_or(ERR_INTERFACE)?;
        let resolved = self
            .resolver
            .resolve_target(interface_id)
            .ok_or(ERR_INTERFACE)?;
        let target_addrs = normalized_bind_addrs(&resolved.addrs);
        if target_addrs.is_empty() {
            return Err(ERR_INTERFACE);
        }

        let service_host = match old
            .service_host
            .as_deref()
            .filter(|h| validate_service_host(h))
        {
            Some(existing) => existing.to_string(),
            None => random_service_host(),
        };
        let instance_name = next
            .instance_name
            .clone()
            .unwrap_or_else(|| default_instance_name(&service_host));
        let target_san =
            CertSan::new(&service_host, target_addrs.iter().map(|b| b.ip)).map_err(|e| {
                crate::log_warn!("构造附近连接证书 SAN 失败：{e}");
                ERR_INVALID
            })?;

        // 1. 暫備金鑰或同鑰續簽憑證（均不覆寫現有磁碟檔案；後續失敗 Drop 自動清暫存）。
        let prepared_key = if patch.rotate_key || old.key_generation.is_none() {
            let staged = self
                .keys
                .stage_new_generation(&target_san, now)
                .map_err(|e| {
                    crate::log_warn!("暂备新密钥世代失败：{e}");
                    ERR_TLS_UNAVAILABLE
                })?;
            next.key_generation = Some(staged.material.generation.clone());
            PreparedKey::Rotated(staged)
        } else {
            let gen = old.key_generation.as_deref().unwrap();
            let loaded = self.keys.load_generation(gen).map_err(|e| {
                crate::log_warn!("加载已记住的密钥世代失败（拒绝静默换钥）：{e}");
                ERR_TLS_UNAVAILABLE
            })?;
            next.key_generation = Some(gen.to_string());
            if loaded.needs_renewal(now) || !loaded.matches_san(&target_san) {
                // 只暫備不覆寫 cert.der；綁埠或 CAS 失敗時 Drop 自動移除暫存檔。
                let staged = self
                    .keys
                    .stage_renew_cert_same_key(gen, &target_san, now)
                    .map_err(|e| {
                        crate::log_warn!("暂备同钥续签证书失败：{e}");
                        ERR_TLS_UNAVAILABLE
                    })?;
                PreparedKey::Renewed(staged)
            } else {
                PreparedKey::Existing(loaded)
            }
        };

        // 2. 預備目標埠與只 bind 尚未 listen 的 socket（持鎖內零 sleep、零阻塞等待）。
        enum BindPlan {
            KeepExisting(u16),
            PickFresh,
            Overlap {
                port: u16,
                keep_addrs: BTreeSet<BindAddr>,
                extra: Vec<BindAddr>,
            },
            Exact(u16),
        }

        let bind_plan = {
            let st = self.state.lock().unwrap();
            let same_running = st.active.as_ref().is_some_and(|srv| {
                !patch.reselect_port
                    && srv.interface_id == interface_id
                    && srv.interface_name == resolved.name
                    && srv.interface_index == resolved.index
                    && srv.bind_addrs == target_addrs
                    && old.port.is_none_or(|p| p == srv.port)
            });
            if same_running {
                BindPlan::KeepExisting(st.active.as_ref().unwrap().port)
            } else if patch.reselect_port || old.port.is_none() {
                BindPlan::PickFresh
            } else {
                let remembered_port = old.port.unwrap();
                let current_set: BTreeSet<BindAddr> = st
                    .active
                    .as_ref()
                    .filter(|srv| {
                        srv.port == remembered_port
                            && (!resolved.enforce_device_bind
                                || (srv.interface_name == resolved.name
                                    && srv.interface_index == resolved.index))
                    })
                    .map(|srv| srv.bind_addrs.iter().copied().collect())
                    .unwrap_or_default();
                let keep_addrs: BTreeSet<BindAddr> = target_addrs
                    .iter()
                    .copied()
                    .filter(|a| current_set.contains(a))
                    .collect();
                if !keep_addrs.is_empty() {
                    let extra: Vec<BindAddr> = target_addrs
                        .iter()
                        .copied()
                        .filter(|a| !keep_addrs.contains(a))
                        .collect();
                    BindPlan::Overlap {
                        port: remembered_port,
                        keep_addrs,
                        extra,
                    }
                } else {
                    BindPlan::Exact(remembered_port)
                }
            }
        };

        let device_bind = resolved
            .enforce_device_bind
            .then_some((resolved.name.as_str(), resolved.index));

        let (target_port, prepared_bind) = match bind_plan {
            BindPlan::KeepExisting(port) => (port, PreparedBind::KeepExisting),
            BindPlan::PickFresh => {
                let exclude: Vec<u16> = old.port.into_iter().collect();
                let eph = (self.ephemeral_provider)();
                let socks = bind_fresh_port_on_interface(
                    &target_addrs,
                    eph,
                    &exclude,
                    self.port_range,
                    device_bind,
                )?;
                (socks.port(), PreparedBind::FreshSockets(socks))
            }
            BindPlan::Overlap {
                port,
                keep_addrs,
                extra,
            } => {
                // 重疊換址直接移交重疊位址的現有 listener，只對新增位址先預綁（持鎖不 sleep）。
                let extra_sockets = if extra.is_empty() {
                    None
                } else {
                    Some(bind_exact_port_on_interface(&extra, port, device_bind)?)
                };
                (
                    port,
                    PreparedBind::OverlapHandover {
                        keep_addrs,
                        extra_sockets,
                    },
                )
            }
            BindPlan::Exact(port) => {
                let socks = bind_exact_port_on_interface(&target_addrs, port, device_bind)?;
                (port, PreparedBind::FreshSockets(socks))
            }
        };

        next.port = Some(target_port);
        next.service_host = Some(service_host.clone());

        Ok(Box::new(PreparedLan {
            runtime: Arc::clone(self),
            now,
            enabled: true,
            rotate_key: patch.rotate_key,
            interface_id: Some(interface_id.to_string()),
            interface_name: Some(resolved.name),
            interface_index: resolved.index,
            instance_name: Some(instance_name),
            service_host: Some(service_host),
            port: Some(target_port),
            san: Some(target_san),
            key: Some(prepared_key),
            bind: prepared_bind,
        }))
    }
}

fn normalized_bind_addrs(addrs: &[BindAddr]) -> Vec<BindAddr> {
    let set: BTreeSet<BindAddr> = addrs.iter().copied().collect();
    set.into_iter().collect()
}

fn now_unix_ms(now: SystemTime) -> u64 {
    now.duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        discovery::{
            admin::{Admin, Interface},
            tls::{
                parse_x509_der, CERT_FILE, CERT_LIFETIME_SECS, KEY_FILE, RENEW_BEFORE_EXPIRY_SECS,
            },
        },
        http::nearby::Link,
    };
    use axum::{
        extract::{
            ws::{Message as AxumWsMsg, WebSocketUpgrade},
            ConnectInfo, Extension, Path, State,
        },
        response::IntoResponse,
        routing::{get, post},
        Json,
    };
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
    use futures_util::StreamExt;
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use rustls::{DigitallySignedStruct, SignatureScheme};
    use std::sync::atomic::AtomicU64;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;
    use tokio::time::timeout;
    use tokio_tungstenite::{
        client_async_tls_with_config, tungstenite::Message as ClientWsMsg, Connector,
    };

    fn fixed_time(unix_secs: u64) -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(unix_secs)
    }

    fn temp_store() -> (tempfile::TempDir, Arc<Store>) {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("data")).unwrap());
        (dir, store)
    }

    struct MapResolver {
        entries: Mutex<HashMap<String, (String, Vec<BindAddr>)>>,
    }

    impl MapResolver {
        fn new(items: Vec<(&str, &str, Vec<BindAddr>)>) -> Self {
            let mut map = HashMap::new();
            for (id, label, addrs) in items {
                map.insert(id.to_string(), (label.to_string(), addrs));
            }
            Self {
                entries: Mutex::new(map),
            }
        }
    }

    impl InterfaceResolver for MapResolver {
        fn interfaces(&self) -> Vec<Interface> {
            let guard = self.entries.lock().unwrap();
            let mut list: Vec<Interface> = guard
                .iter()
                .map(|(id, (label, _))| Interface {
                    id: id.clone(),
                    label: label.clone(),
                })
                .collect();
            list.sort_by(|a, b| a.id.cmp(&b.id));
            list
        }

        fn resolve_target(&self, interface_id: &str) -> Option<ResolvedInterface> {
            self.entries
                .lock()
                .unwrap()
                .get(interface_id)
                .map(|(_, addrs)| ResolvedInterface {
                    name: interface_id.to_string(),
                    index: 1,
                    addrs: addrs.clone(),
                    enforce_device_bind: false,
                })
        }
    }

    /// 透過與 B `admin::patch_settings` 完全一致的鎖外前置、設定鎖（`Admin::lock_settings`）與 CAS 順序套用 patch。
    async fn apply_via_b_flow(
        store: &Store,
        runtime: &Arc<LanTlsRuntime>,
        admin: &Admin,
        expected_revision: u64,
        patch: NearbyPatch,
    ) -> Result<(Settings, Effective), admin::Error> {
        if !patch.valid() {
            return Err(ERR_INVALID);
        }
        runtime.before_patch_unlocked().await;
        let mut guard = admin.lock_settings().await;
        let old = store
            .guidance_settings()
            .map_err(|_| ERR_STORAGE_UNAVAILABLE)?;
        if old.revision != expected_revision {
            return Err(admin::Error(
                StatusCode::CONFLICT,
                "revision_changed",
                "设置已变化，请刷新后重试",
            ));
        }
        let mut next = patch.apply(&old);
        let force = patch.rotate_key || patch.reselect_port;
        let saved = if next == old && !force {
            old
        } else {
            if next.enabled
                && next
                    .interface_id
                    .as_ref()
                    .is_none_or(|id| !runtime.interfaces().iter().any(|item| &item.id == id))
            {
                return Err(ERR_INTERFACE);
            }
            let mut staged = runtime.prepare(&old, &mut next, &patch)?;
            staged.before_save()?;
            let saved = store
                .cas_guidance_settings(expected_revision, next, force)
                .map_err(|_| ERR_STORAGE_UNAVAILABLE)?
                .ok_or(admin::Error(
                    StatusCode::CONFLICT,
                    "revision_changed",
                    "设置已变化，请刷新后重试",
                ))?;
            if let Err(err) = staged.publish(&saved) {
                return Ok((
                    saved,
                    Effective {
                        effective: false,
                        authority: None,
                        spki_sha256: None,
                        reason: Some(err.2),
                        reason_code: Some(err.1),
                    },
                ));
            }
            guard.mark_published(saved.revision);
            saved
        };
        drop(guard);
        // 公告已移出設定鎖於背景執行：測試輔助函式在放鎖後等待背景公告完成再讀取最終 effective。
        runtime.wait_announcements_settled().await;
        let eff = runtime.effective(&saved);
        Ok((saved, eff))
    }

    #[derive(Debug)]
    struct RecordingCertVerifier {
        seen_cert: Arc<Mutex<Option<Vec<u8>>>>,
    }

    impl ServerCertVerifier for RecordingCertVerifier {
        fn verify_server_cert(
            &self,
            end_entity: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _server_name: &ServerName<'_>,
            _ocsp_response: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            *self.seen_cert.lock().unwrap() = Some(end_entity.as_ref().to_vec());
            Ok(ServerCertVerified::assertion())
        }

        fn verify_tls12_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(
                message,
                cert,
                dss,
                &rustls::crypto::ring::default_provider().signature_verification_algorithms,
            )
        }

        fn verify_tls13_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(
                message,
                cert,
                dss,
                &rustls::crypto::ring::default_provider().signature_verification_algorithms,
            )
        }

        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            rustls::crypto::ring::default_provider()
                .signature_verification_algorithms
                .supported_schemes()
        }
    }

    fn test_tls_client_config() -> (Arc<rustls::ClientConfig>, Arc<Mutex<Option<Vec<u8>>>>) {
        let seen_cert = Arc::new(Mutex::new(None));
        let verifier = Arc::new(RecordingCertVerifier {
            seen_cert: Arc::clone(&seen_cert),
        });
        let cfg = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
        (Arc::new(cfg), seen_cert)
    }

    #[derive(Clone)]
    struct TestLanApp {
        registry: Arc<GenerationRegistry>,
        pairings: Arc<Mutex<HashMap<String, (String, u64)>>>,
    }

    /// 驗證 D 的 `serve_socket` 確實注入了 `ConnectInfo<Ingress>` 與 `Link`。
    fn build_test_router(app: TestLanApp) -> Router {
        async fn info_handler(
            State(app): State<TestLanApp>,
            Extension(ConnectInfo(ingress)): Extension<ConnectInfo<Ingress>>,
            Extension(_link): Extension<Link>,
        ) -> impl IntoResponse {
            assert_eq!(ingress.entry, Entry::NearbyTls);
            let cur = app.registry.current();
            Json(serde_json::json!({
                "entry": "nearby",
                "keyGeneration": cur.as_ref().map(|(k, _)| k.clone()),
                "listenerGeneration": cur.as_ref().map(|(_, l)| *l),
            }))
        }

        async fn ws_events(
            Extension(link): Extension<Link>,
            ws: WebSocketUpgrade,
        ) -> impl IntoResponse {
            ws.on_upgrade(move |mut socket| async move {
                let _ = socket.send(AxumWsMsg::Text("events-ready".into())).await;
                loop {
                    tokio::select! {
                        _ = link.cancelled() => {
                            let _ = socket.send(AxumWsMsg::Close(None)).await;
                            break;
                        }
                        msg = socket.recv() => {
                            match msg {
                                Some(Ok(AxumWsMsg::Text(t))) if t.as_str() == "ping" => {
                                    let _ = socket.send(AxumWsMsg::Text("pong".into())).await;
                                }
                                None | Some(Err(_)) | Some(Ok(AxumWsMsg::Close(_))) => break,
                                _ => {}
                            }
                        }
                    }
                }
            })
        }

        async fn ws_stream(
            Path(_id): Path<String>,
            Extension(link): Extension<Link>,
            ws: WebSocketUpgrade,
        ) -> impl IntoResponse {
            ws.on_upgrade(move |mut socket| async move {
                let _ = socket.send(AxumWsMsg::Text("stream-ready".into())).await;
                loop {
                    tokio::select! {
                        _ = link.cancelled() => {
                            let _ = socket.send(AxumWsMsg::Close(None)).await;
                            break;
                        }
                        msg = socket.recv() => {
                            match msg {
                                Some(Ok(AxumWsMsg::Text(t))) if t.as_str() == "ping" => {
                                    let _ = socket.send(AxumWsMsg::Text("pong".into())).await;
                                }
                                None | Some(Err(_)) | Some(Ok(AxumWsMsg::Close(_))) => break,
                                _ => {}
                            }
                        }
                    }
                }
            })
        }

        /// 完全不監聽 `Link::cancelled()`，只等待 `socket.recv()`，
        /// 證明底層 `CancelableIo` 能單獨強制斷開不看權杖的已升級連線。
        async fn ws_oblivious(ws: WebSocketUpgrade) -> impl IntoResponse {
            ws.on_upgrade(move |mut socket| async move {
                let _ = socket.send(AxumWsMsg::Text("oblivious-ready".into())).await;
                while let Some(Ok(_)) = socket.recv().await {}
            })
        }

        #[derive(serde::Deserialize)]
        struct CollectReq {
            code: String,
        }

        async fn pair_collect(
            State(app): State<TestLanApp>,
            Json(req): Json<CollectReq>,
        ) -> impl IntoResponse {
            let bound = app.pairings.lock().unwrap().get(&req.code).cloned();
            let Some((key_gen, listener_gen)) = bound else {
                return (
                    StatusCode::NOT_FOUND,
                    Json(serde_json::json!({"code": "not_found"})),
                );
            };
            match app
                .registry
                .verify_pairing_generation(&key_gen, listener_gen, 1_765_000_000_000)
            {
                Ok(()) => (StatusCode::OK, Json(serde_json::json!({"token": "ok"}))),
                Err(err) => (
                    err.0,
                    Json(serde_json::json!({
                        "code": err.1,
                        "error": err.2,
                    })),
                ),
            }
        }

        Router::new()
            .route("/api/v1/info", get(info_handler))
            .route("/api/v1/events", get(ws_events))
            .route("/api/v1/sessions/{id}/stream", get(ws_stream))
            .route("/api/v1/ws/oblivious", get(ws_oblivious))
            .route("/api/v1/pair/collect", post(pair_collect))
            .with_state(app)
    }

    async fn https_request(addr: SocketAddr, host: &str, raw_http: &str) -> (String, Vec<u8>) {
        let (cfg, seen_cert) = test_tls_client_config();
        let connector = tokio_rustls::TlsConnector::from(cfg);
        let tcp = TcpStream::connect(addr).await.unwrap();
        let server_name = ServerName::try_from(host.to_string()).unwrap();
        let mut tls = connector.connect(server_name, tcp).await.unwrap();
        tls.write_all(raw_http.as_bytes()).await.unwrap();
        tls.flush().await.unwrap();
        let mut resp = Vec::new();
        let _ = timeout(Duration::from_secs(3), tls.read_to_end(&mut resp)).await;
        let cert = seen_cert.lock().unwrap().clone().expect("应收到叶证书");
        (String::from_utf8_lossy(&resp).into_owned(), cert)
    }

    async fn connect_tls_ws(
        addr: SocketAddr,
        host: &str,
        path: &str,
    ) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<TcpStream>> {
        let (cfg, _) = test_tls_client_config();
        let tcp = TcpStream::connect(addr).await.unwrap();
        let uri = format!("wss://{host}:{}{path}", addr.port());
        let (ws, _) = client_async_tls_with_config(uri, tcp, None, Some(Connector::Rustls(cfg)))
            .await
            .unwrap();
        ws
    }

    async fn expect_ws_disconnected(
        ws: &mut tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<TcpStream>>,
    ) {
        let closed = timeout(Duration::from_secs(3), async {
            loop {
                match ws.next().await {
                    None | Some(Ok(ClientWsMsg::Close(_))) | Some(Err(_)) => return true,
                    Some(Ok(_)) => continue,
                }
            }
        })
        .await;
        assert!(closed.unwrap_or(false), "WS 应在世代取消后立即断开");
    }

    async fn assert_ws_still_alive(
        ws: &mut tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<TcpStream>>,
    ) {
        use futures_util::SinkExt;
        ws.send(ClientWsMsg::Text("ping".into())).await.unwrap();
        let reply = timeout(Duration::from_secs(2), ws.next())
            .await
            .expect("WS 未响应 ping")
            .expect("WS 已意外关闭")
            .expect("WS 读取失败");
        assert_eq!(reply, ClientWsMsg::Text("pong".into()));
    }

    fn ipv6_loopback_available() -> bool {
        std::net::TcpListener::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), 0)).is_ok()
    }

    /// 每個測試獨占一段互不重疊的 64 埠區間（依程序編號偏移並落在 18000..=30000，避開系統臨時埠
    /// 32768..=60999），防止 `cargo test` 多執行緒並行時互相搶用同一段真實埠空間。
    fn next_test_port_range() -> (u16, u16) {
        static NEXT_SLICE: std::sync::atomic::AtomicU16 = std::sync::atomic::AtomicU16::new(0);
        const SLICE_WIDTH: u16 = 64;
        const BASE_START: u16 = 18_000;
        const SLICE_COUNT: u16 = 180; // 180 * 64 = 11520 -> 18000..=29519
        let pid_offset = (std::process::id() as u16) % SLICE_COUNT;
        let idx = NEXT_SLICE.fetch_add(1, Ordering::Relaxed);
        let slot = (pid_offset + idx) % SLICE_COUNT;
        let lo = BASE_START + slot * SLICE_WIDTH;
        (lo, lo + SLICE_WIDTH - 1)
    }

    /// 供「放掉再重綁同一埠」的測試串行執行，避免同模組重綁測試互相干擾。
    fn rebind_test_lock() -> &'static tokio::sync::Mutex<()> {
        static LOCK: std::sync::OnceLock<tokio::sync::Mutex<()>> = std::sync::OnceLock::new();
        LOCK.get_or_init(|| tokio::sync::Mutex::new(()))
    }

    /// 測試夾具綁定專屬區段內剛釋放的埠（建立外部占用者或驗證釋放）：
    /// 若同行其他測試（如 `tailnet` 假 CLI）恰處於 `fork`–`exec` 短視窗，有界等待至多 1 秒。
    fn bind_test_tcp_with_retry(addr: SocketAddr) -> io::Result<std::net::TcpListener> {
        let deadline = Instant::now() + OWN_PORT_REBIND_RETRY_MAX;
        loop {
            match std::net::TcpListener::bind(addr) {
                Ok(listener) => return Ok(listener),
                Err(err) if err.kind() == io::ErrorKind::AddrInUse => {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        return Err(err);
                    }
                    std::thread::sleep(remaining.min(Duration::from_millis(20)));
                }
                Err(err) => return Err(err),
            }
        }
    }

    #[test]
    fn port_selection_avoids_ephemeral_range_handles_wildcard_partial_and_ipv6_scope() {
        let eph = (32768, 60999);
        let (range_lo, range_hi) = next_test_port_range();
        assert!(!is_safe_static_port(80, eph));
        assert!(!is_safe_static_port(1023, eph));
        assert!(is_safe_static_port(1024, eph));
        assert!(is_safe_static_port(32767, eph));
        assert!(!is_safe_static_port(32768, eph));
        assert!(!is_safe_static_port(60999, eph));
        assert!(is_safe_static_port(61000, eph));

        // 系統臨時埠範圍讀不到時，不猜測範圍，直接回報 tls_unavailable。
        let err = bind_fresh_port(&[BindAddr::v4(Ipv4Addr::LOCALHOST)], None, &[])
            .err()
            .unwrap();
        assert_eq!(err.1, "tls_unavailable");

        // 若限定範圍完全落在臨時埠內，與安全埠段交集為空，回報 tls_unavailable。
        let err_empty = bind_fresh_port_in_range(
            &[BindAddr::v4(Ipv4Addr::LOCALHOST)],
            Some(eph),
            &[],
            Some((33000, 33100)),
        )
        .err()
        .unwrap();
        assert_eq!(err_empty.1, "tls_unavailable");

        // 初次選埠必須避開臨時埠且落於注入的專屬埠段內。
        let prepared = bind_fresh_port_in_range(
            &[BindAddr::v4(Ipv4Addr::LOCALHOST)],
            Some(eph),
            &[],
            Some((range_lo, range_hi)),
        )
        .unwrap();
        let picked = prepared.port();
        assert!(is_safe_static_port(picked, eph));
        assert!((range_lo..=range_hi).contains(&picked));
        drop(prepared);

        // 萬用位址 0.0.0.0:port 占用時，具體位址 127.0.0.1:port 必須報 port_in_use。
        let wild_holder =
            bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), picked));
        if let Ok(_wild) = wild_holder {
            let err = bind_exact_port(&[BindAddr::v4(Ipv4Addr::LOCALHOST)], picked)
                .err()
                .unwrap();
            assert_eq!(err.1, "port_in_use");
        }

        // BindAddr 保留 IPv6 scope_id。
        let link_local = BindAddr::v6("fe80::1".parse().unwrap(), 7);
        match link_local.to_socket_addr(23456) {
            SocketAddr::V6(v6) => {
                assert_eq!(v6.scope_id(), 7);
                assert_eq!(v6.port(), 23456);
            }
            other => panic!("预期 IPv6 SocketAddr：{other}"),
        }

        // IPv6 ::1 綁定（v6-only）與多位址部分被占用時全數釋放。
        if ipv6_loopback_available() {
            let v6_only = bind_fresh_port_in_range(
                &[BindAddr::v6(Ipv6Addr::LOCALHOST, 0)],
                Some(eph),
                &[picked],
                Some((range_lo, range_hi)),
            )
            .unwrap();
            let v6_port = v6_only.port();
            // 因為設了 IPV6_V6ONLY，同埠的 IPv4 127.0.0.1 仍可單獨綁定，不會衝突。
            let v4_same = bind_exact_port(&[BindAddr::v4(Ipv4Addr::LOCALHOST)], v6_port).unwrap();
            drop(v4_same);
            drop(v6_only);

            // 模擬雙位址 [127.0.0.1, ::1] 中 ::1 被占用：必須回 port_in_use 且立即釋放 127.0.0.1！
            let blocker_v6 =
                bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), v6_port))
                    .unwrap();
            let err = bind_exact_port(
                &[
                    BindAddr::v4(Ipv4Addr::LOCALHOST),
                    BindAddr::v6(Ipv6Addr::LOCALHOST, 0),
                ],
                v6_port,
            )
            .err()
            .unwrap();
            assert_eq!(err.1, "port_in_use");
            // 驗證 127.0.0.1 已被完整釋放（可立即被其他程式綁定）。
            let verify_free =
                bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), v6_port));
            assert!(
                verify_free.is_ok(),
                "部分失败时应立即释放已绑定的 IPv4 位址"
            );
            drop(blocker_v6);
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn remembered_port_in_use_reselect_noop_invalid_flags_and_restart_persistence() {
        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::new(Mutex::new(HashMap::new())),
        };
        let router = build_test_router(app);
        let clock_secs = Arc::new(AtomicU64::new(1_765_000_000));
        let clock_clone = Arc::clone(&clock_secs);
        let mut interfaces = vec![(
            "if-loop",
            "Loopback",
            vec![BindAddr::v4(Ipv4Addr::LOCALHOST)],
        )];
        let has_v6 = ipv6_loopback_available();
        if has_v6 {
            interfaces.push((
                "if-dual",
                "Dual",
                vec![
                    BindAddr::v4(Ipv4Addr::LOCALHOST),
                    BindAddr::v6(Ipv6Addr::LOCALHOST, 0),
                ],
            ));
        }
        let resolver = Arc::new(MapResolver::new(interfaces));

        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                resolver.clone(),
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(router.clone())
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || fixed_time(clock_clone.load(Ordering::Relaxed))),
        );
        let admin = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        // enabled:false 同時帶 rotateKey 或 reselectPort 必須回 400 invalid_request。
        let bad1 = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: false,
                interface_id: None,
                instance_name: None,
                rotate_key: true,
                reselect_port: false,
            },
        )
        .await
        .err()
        .unwrap();
        assert_eq!(bad1.0, StatusCode::BAD_REQUEST);
        assert_eq!(bad1.1, "invalid_request");

        let bad2 = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: false,
                interface_id: None,
                instance_name: None,
                rotate_key: false,
                reselect_port: true,
            },
        )
        .await
        .err()
        .unwrap();
        assert_eq!(bad2.0, StatusCode::BAD_REQUEST);
        assert_eq!(bad2.1, "invalid_request");

        // 1. 初次啟用並記住埠。
        let (s1, e1) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: Some("Tap-Code-Test".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        let port1 = s1.port.unwrap();
        assert!(is_safe_static_port(port1, (32768, 60999)));
        assert_eq!(s1.revision, 1);
        assert!(e1.effective);

        // 2. 停用並等非同步收尾釋放該埠。
        let (s2, e2) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            1,
            NearbyPatch {
                enabled: false,
                interface_id: None,
                instance_name: None,
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        rt.wait_pending_drains().await;
        assert!(!e2.effective);
        assert_eq!(s2.port, Some(port1));
        assert_eq!(s2.revision, 2);

        // 3. 外部程序占用 port1，且將時間撥進 14 天續簽窗：
        //    驗證綁埠回 port_in_use 不偷換埠，且磁碟原 cert.der 完全未被覆寫！
        let gen_dir = rt
            .key_store()
            .generation_dir(s1.key_generation.as_deref().unwrap())
            .unwrap();
        let disk_cert_before = std::fs::read(gen_dir.join(CERT_FILE)).unwrap();
        clock_secs.store(
            1_765_000_000 + CERT_LIFETIME_SECS - RENEW_BEFORE_EXPIRY_SECS + 3600,
            Ordering::Relaxed,
        );
        let blocker =
            bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port1))
                .unwrap();

        let err = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            2,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: None,
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .err()
        .unwrap();
        assert_eq!(err.1, "port_in_use");
        assert_eq!(
            std::fs::read(gen_dir.join(CERT_FILE)).unwrap(),
            disk_cert_before
        );
        assert_eq!(store.guidance_settings().unwrap().revision, 2);

        // 4. 明示 reselectPort: true 另選新埠成功提交。
        let (s3, e3) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            2,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: None,
                rotate_key: false,
                reselect_port: true,
            },
        )
        .await
        .unwrap();
        let port2 = s3.port.unwrap();
        assert_ne!(port2, port1);
        assert!(is_safe_static_port(port2, (32768, 60999)));
        assert_eq!(s3.revision, 3);
        assert!(e3.effective);
        assert_eq!(s3.key_generation, s1.key_generation);

        // 5. 模擬重啟：停掉原 runtime 並等收尾釋放，若 port2 被占用則 restore 失敗；
        //    此時監聽未運行，重送相同設定 PATCHrevision 不加一！
        rt.shutdown_and_wait().await;
        drop(blocker);

        let blocker2 =
            bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port2))
                .unwrap();
        let rt2 = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::new(GenerationRegistry::new()),
                Arc::clone(&limits),
                resolver.clone(),
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(router.clone())
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi),
        );
        let admin2 = Admin::with_runtime(Arc::new(Arc::clone(&rt2)));
        let rest_err = rt2
            .restore_with_admin(&store, &admin2, fixed_time(1_765_000_000))
            .await
            .err()
            .unwrap();
        assert_eq!(rest_err.1, "port_in_use");

        let (s_noop, e_noop) = apply_via_b_flow(
            &store,
            &rt2,
            &admin2,
            3,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: Some("Tap-Code-Test".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(s_noop.revision, 3);
        assert!(!e_noop.effective);

        // 釋放 port2 後重啟恢復沿用新埠 port2。
        drop(blocker2);
        // 其他測試的子程序可能尚在 fork 到 exec 之間，暫時持有 blocker2 的 fd。
        // 只等測試占用者釋放，以同樣的位址試綁但不 listen；正式 restore 仍只呼叫一次。
        let deadline = Instant::now() + OWN_PORT_REBIND_RETRY_MAX;
        loop {
            match bind_exact_port(&[BindAddr::v4(Ipv4Addr::LOCALHOST)], port2) {
                Ok(_) => break,
                Err(err) if err.1 == ERR_PORT_IN_USE.1 && Instant::now() < deadline => {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                Err(err) => panic!("测试占用者未释放端口 {port2}：{err:?}"),
            }
        }
        let _ = rt2
            .restore_with_admin(&store, &admin2, fixed_time(1_765_000_000))
            .await
            .unwrap();
        rt2.wait_announcements_settled().await;
        let restored = rt2.effective(&store.guidance_settings().unwrap());
        assert!(restored.effective);
        assert_eq!(rt2.bound_addrs()[0].port(), port2);
        assert_eq!(store.guidance_settings().unwrap().revision, 3);
        rt2.shutdown_and_wait().await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn crash_points_publish_failure_and_missing_key_preserve_safety() {
        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let pairings = Arc::new(Mutex::new(HashMap::new()));
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::clone(&pairings),
        };
        let router = build_test_router(app);
        let t0 = fixed_time(1_765_000_000);
        let mut interfaces = vec![(
            "if-loop",
            "Loopback",
            vec![BindAddr::v4(Ipv4Addr::LOCALHOST)],
        )];
        let has_v6 = ipv6_loopback_available();
        if has_v6 {
            interfaces.push((
                "if-dual",
                "Dual",
                vec![
                    BindAddr::v4(Ipv4Addr::LOCALHOST),
                    BindAddr::v6(Ipv6Addr::LOCALHOST, 0),
                ],
            ));
        }
        let resolver = Arc::new(MapResolver::new(interfaces));
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                resolver.clone(),
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(router.clone())
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        // 初始啟用建立世代 G1。
        let (s1, _) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: None,
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        let gen1 = s1.key_generation.clone().unwrap();
        let lgen1 = rt.active_listener_generation().unwrap();
        let sock1 = rt.bound_addrs()[0];
        let host = s1.service_host.clone().unwrap();

        // 崩潰點 A（真實未提交殘留）：已 rename 至 keys/<uncommitted>，但尚未寫入 SQLite 即中止 →
        // restore 必須保留 G1 並清掉 uncommitted 目錄。
        let san = CertSan::new(&host, [IpAddr::V4(Ipv4Addr::LOCALHOST)]).unwrap();
        let leaked = rt
            .key_store()
            .stage_new_generation(&san, t0)
            .unwrap()
            .leak_uncommitted_for_crash_test();
        assert!(rt
            .key_store()
            .generation_dir(&leaked.generation)
            .unwrap()
            .exists());

        rt.shutdown_and_wait().await;
        let _ = rt.restore_with_admin(&store, &admin, t0).await.unwrap();
        rt.wait_announcements_settled().await;
        let restored_a = rt.effective(&store.guidance_settings().unwrap());
        assert!(restored_a.effective);
        assert!(rt.key_store().generation_dir(&gen1).unwrap().exists());
        assert!(!rt
            .key_store()
            .generation_dir(&leaked.generation)
            .unwrap()
            .exists());

        // 模擬 CAS 提交後 publish 失敗（換鑰）→ 必須安全關閉舊連線、停用註冊表（舊配對回 409），
        // 且狀態為 effective=false，不會回報「未更改原有服务」或讓舊金鑰繼續運行！
        let lgen_before_fail = rt.active_listener_generation().unwrap();
        let mut ws_ev = connect_tls_ws(sock1, &host, "/api/v1/events").await;
        assert_eq!(
            ws_ev.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        rt.fail_next_publish();
        let (s_pub_fail, e_pub_fail) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            1,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: None,
                rotate_key: true,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(s_pub_fail.revision, 2);
        assert_ne!(s_pub_fail.key_generation.as_deref(), Some(gen1.as_str()));
        assert!(!e_pub_fail.effective);
        assert_eq!(e_pub_fail.reason, Some(ERR_TLS_UNAVAILABLE.2));
        expect_ws_disconnected(&mut ws_ev).await;
        assert_eq!(registry.current(), None);
        assert_eq!(
            registry
                .verify_pairing_generation(&gen1, lgen_before_fail, 1_765_000_000_000)
                .unwrap_err()
                .1,
            ERR_PAIR_GENERATION_CHANGED.1
        );
        assert_eq!(
            registry
                .verify_pairing_generation(&gen1, lgen1, 1_765_000_000_000)
                .unwrap_err()
                .1,
            ERR_PAIR_GENERATION_CHANGED.1
        );

        // 崩潰點 B：CAS 已提交 gen2（且原 gen1 目錄還在磁碟），重啟 restore 採 gen2 並清理 gen1。
        let gen2 = s_pub_fail.key_generation.clone().unwrap();
        let _ = rt.restore_with_admin(&store, &admin, t0).await.unwrap();
        rt.wait_announcements_settled().await;
        let restored_b = rt.effective(&store.guidance_settings().unwrap());
        assert!(restored_b.effective);
        assert!(!rt.key_store().generation_dir(&gen1).unwrap().exists());
        assert!(rt.key_store().generation_dir(&gen2).unwrap().exists());

        // 重疊換址時若 CAS 提交後 publish 失敗，亦須安全關閉舊監聽、停用舊世代並回傳不生效（不回 port_in_use）。
        if has_v6 {
            let lgen_pre_overlap = rt.active_listener_generation().unwrap();
            let sock_pre = rt.bound_addrs()[0];
            let mut ws_ov = connect_tls_ws(sock_pre, &host, "/api/v1/events").await;
            assert_eq!(
                ws_ov.next().await.unwrap().unwrap(),
                ClientWsMsg::Text("events-ready".into())
            );
            rt.fail_next_publish();
            let (s_ov_fail, e_ov_fail) = apply_via_b_flow(
                &store,
                &rt,
                &admin,
                2,
                NearbyPatch {
                    enabled: true,
                    interface_id: Some("if-dual".into()),
                    instance_name: None,
                    rotate_key: false,
                    reselect_port: false,
                },
            )
            .await
            .unwrap();
            assert_eq!(s_ov_fail.revision, 3);
            assert!(!e_ov_fail.effective);
            assert_eq!(e_ov_fail.reason, Some(ERR_TLS_UNAVAILABLE.2));
            expect_ws_disconnected(&mut ws_ov).await;
            assert_eq!(registry.current(), None);
            assert_eq!(
                registry
                    .verify_pairing_generation(&gen2, lgen_pre_overlap, 1_765_000_000_000)
                    .unwrap_err()
                    .1,
                ERR_PAIR_GENERATION_CHANGED.1
            );
        }
        rt.shutdown_and_wait().await;

        // 崩潰點 C：已記住的 key 遺失時，重啟絕不靜默換鑰！
        std::fs::remove_file(rt.key_store().generation_dir(&gen2).unwrap().join(KEY_FILE)).unwrap();
        let missing_err = rt
            .restore_with_admin(&store, &admin, t0)
            .await
            .err()
            .unwrap();
        assert_eq!(missing_err.1, "tls_unavailable");
        assert_eq!(
            store.guidance_settings().unwrap().key_generation.as_deref(),
            Some(gen2.as_str())
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn tls13_renewal_keeps_ws_rename_syncs_registry_rotation_overlap_disable_and_cancelable_io(
    ) {
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let pairings = Arc::new(Mutex::new(HashMap::new()));
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::clone(&pairings),
        };
        let router = build_test_router(app);
        let clock_secs = Arc::new(AtomicU64::new(1_765_000_000));
        let clock_clone = Arc::clone(&clock_secs);

        let mut interfaces = vec![(
            "if-v4",
            "IPv4 Only",
            vec![BindAddr::v4(Ipv4Addr::LOCALHOST)],
        )];
        let has_v6 = ipv6_loopback_available();
        if has_v6 {
            interfaces.push((
                "if-dual",
                "IPv4 + IPv6",
                vec![
                    BindAddr::v4(Ipv4Addr::LOCALHOST),
                    BindAddr::v6(Ipv6Addr::LOCALHOST, 0),
                ],
            ));
        }
        let resolver = Arc::new(MapResolver::new(interfaces));
        let (range_lo, range_hi) = next_test_port_range();
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                resolver,
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(router.clone())
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || fixed_time(clock_clone.load(Ordering::Relaxed))),
        );
        let admin = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        // 1. 啟用並驗證拒絕明文 + TLS 1.3 DER SPKI 吻合。
        let (s1, e1) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-v4".into()),
                instance_name: Some("Tap-Code-Lab".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        let sock1 = rt.bound_addrs()[0];
        let host = s1.service_host.clone().unwrap();
        let gen1 = s1.key_generation.clone().unwrap();
        let lgen1 = rt.active_listener_generation().unwrap();
        let spki1 = e1.spki_sha256.clone().unwrap();

        // 不接明文 HTTP。
        {
            let mut plain = TcpStream::connect(sock1).await.unwrap();
            let _ = plain
                .write_all(b"GET /api/v1/info HTTP/1.1\r\nHost: localhost\r\n\r\n")
                .await;
            let mut buf = [0u8; 256];
            let read = timeout(Duration::from_secs(2), plain.read(&mut buf)).await;
            match read {
                Ok(Ok(0)) | Ok(Err(_)) => {}
                Ok(Ok(n)) => {
                    assert_eq!(buf[0], 0x15, "不应回应明文：{:?}", &buf[..n]);
                    assert!(!String::from_utf8_lossy(&buf[..n]).starts_with("HTTP/"));
                }
                Err(_) => panic!("明文连接未被拒绝"),
            }
        }

        let (resp1, cert1) = https_request(
            sock1,
            &host,
            &format!("GET /api/v1/info HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(resp1.contains("200 OK"), "{resp1}");
        let parsed1 = parse_x509_der(&cert1).unwrap();
        assert_eq!(URL_SAFE_NO_PAD.encode(parsed1.spki_sha256), spki1);

        // 2. 打開事件 WS、終端 WS 與「完全不看權杖」的 WS。
        let mut ws_ev = connect_tls_ws(sock1, &host, "/api/v1/events").await;
        let mut ws_st = connect_tls_ws(sock1, &host, "/api/v1/sessions/s1/stream").await;
        let mut ws_ob = connect_tls_ws(sock1, &host, "/api/v1/ws/oblivious").await;
        assert_eq!(
            ws_ev.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );
        assert_eq!(
            ws_ob.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("oblivious-ready".into())
        );

        // 未進入 14 天視窗前不應續簽。
        assert!(!rt
            .renew_if_due_with_admin(&admin, fixed_time(1_765_000_000 + 30 * 86_400))
            .await
            .unwrap());

        // 3. 獨立排程 `renew_if_due_with_admin` 於剩餘 14 天視窗續簽：
        //    - SPKI 不變、序號換新、有效期延長；
        //    - 已開啟的事件與終端 WS 全部保持不斷線！
        let t_renew =
            fixed_time(1_765_000_000 + CERT_LIFETIME_SECS - RENEW_BEFORE_EXPIRY_SECS + 3600);
        clock_secs.store(
            1_765_000_000 + CERT_LIFETIME_SECS - RENEW_BEFORE_EXPIRY_SECS + 3600,
            Ordering::Relaxed,
        );
        assert!(rt.renew_if_due_with_admin(&admin, t_renew).await.unwrap());
        assert_ws_still_alive(&mut ws_ev).await;
        assert_ws_still_alive(&mut ws_st).await;
        let (_, cert_renewed) = https_request(
            sock1,
            &host,
            &format!("GET /api/v1/info HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        let parsed_renewed = parse_x509_der(&cert_renewed).unwrap();
        assert_eq!(URL_SAFE_NO_PAD.encode(parsed_renewed.spki_sha256), spki1);
        assert_ne!(parsed_renewed.serial_number, parsed1.serial_number);
        assert!(parsed_renewed.not_after_unix > parsed1.not_after_unix);

        // 4. 只改 `instanceName`（不換鑰、不換址、不換埠）：
        //    - 既有 WS 不斷線；
        //    - 監聽世代與 `registry.current()` 一致，新建立的配對可正常 collect！
        let (s_rename, e_rename) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            1,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-v4".into()),
                instance_name: Some("Tap-Code-Renamed".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(s_rename.revision, 2);
        assert!(e_rename.effective);
        assert_ws_still_alive(&mut ws_ev).await;
        assert_ws_still_alive(&mut ws_st).await;
        assert_eq!(rt.active_listener_generation(), Some(lgen1));
        assert_eq!(registry.current(), Some((gen1.clone(), lgen1)));
        pairings
            .lock()
            .unwrap()
            .insert("pair-after-rename".into(), (gen1.clone(), lgen1));
        let (collect_ok, _) = https_request(
            sock1,
            &host,
            &format!(
                "POST /api/v1/pair/collect HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: 28\r\nConnection: close\r\n\r\n{{\"code\":\"pair-after-rename\"}}"
            ),
        )
        .await;
        assert!(collect_ok.contains("200 OK"), "{collect_ok}");

        // 5. 明示換鑰（rotateKey: true）：
        //    - 事件 WS、終端 WS 與「完全不看權杖」的 WS（CancelableIo）全部立即斷開！
        //    - 舊世代配對 collect 回 409 pair_generation_changed！
        let (s_rot, e_rot) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            2,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-v4".into()),
                instance_name: None,
                rotate_key: true,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        let gen2 = s_rot.key_generation.clone().unwrap();
        let spki2 = e_rot.spki_sha256.clone().unwrap();
        assert_ne!(gen2, gen1);
        assert_ne!(spki2, spki1);
        assert!(!rt.key_store().generation_dir(&gen1).unwrap().exists());

        expect_ws_disconnected(&mut ws_ev).await;
        expect_ws_disconnected(&mut ws_st).await;
        expect_ws_disconnected(&mut ws_ob).await;

        let (collect_stale, cert2) = https_request(
            sock1,
            &host,
            &format!(
                "POST /api/v1/pair/collect HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: 28\r\nConnection: close\r\n\r\n{{\"code\":\"pair-after-rename\"}}"
            ),
        )
        .await;
        assert!(collect_stale.contains("409 Conflict"), "{collect_stale}");
        assert!(
            collect_stale.contains("pair_generation_changed"),
            "{collect_stale}"
        );
        assert_eq!(
            URL_SAFE_NO_PAD.encode(parse_x509_der(&cert2).unwrap().spki_sha256),
            spki2
        );

        // 6. 重疊換址（[127.0.0.1] → [127.0.0.1, ::1]）無縫移交重疊 listener，
        //    不斷開埠，但觸發新監聽世代、斷開舊 WS 並使舊世代配對失效！
        //    （若環境無 IPv6 回環則改測 reselectPort: true 換埠，絕不綁 127.0.0.2 以相容 macOS）
        let lgen2 = rt.active_listener_generation().unwrap();
        let mut ws_ev2 = connect_tls_ws(sock1, &host, "/api/v1/events").await;
        let mut ws_st2 = connect_tls_ws(sock1, &host, "/api/v1/sessions/s1/stream").await;
        assert_eq!(
            ws_ev2.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st2.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );
        pairings
            .lock()
            .unwrap()
            .insert("pair-gen2".into(), (gen2.clone(), lgen2));

        let (s_move, e_move) = if has_v6 {
            apply_via_b_flow(
                &store,
                &rt,
                &admin,
                3,
                NearbyPatch {
                    enabled: true,
                    interface_id: Some("if-dual".into()),
                    instance_name: None,
                    rotate_key: false,
                    reselect_port: false,
                },
            )
            .await
            .unwrap()
        } else {
            apply_via_b_flow(
                &store,
                &rt,
                &admin,
                3,
                NearbyPatch {
                    enabled: true,
                    interface_id: Some("if-v4".into()),
                    instance_name: None,
                    rotate_key: false,
                    reselect_port: true,
                },
            )
            .await
            .unwrap()
        };
        assert_eq!(s_move.revision, 4);
        assert!(e_move.effective);
        assert_eq!(e_move.spki_sha256.as_deref(), Some(spki2.as_str()));
        expect_ws_disconnected(&mut ws_ev2).await;
        expect_ws_disconnected(&mut ws_st2).await;

        let new_sock = rt.bound_addrs()[0];
        let (collect_stale2, cert3) = https_request(
            new_sock,
            &host,
            &format!(
                "POST /api/v1/pair/collect HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{{\"code\":\"pair-gen2\"}}"
            ),
        )
        .await;
        assert!(collect_stale2.contains("409 Conflict"), "{collect_stale2}");
        assert!(
            collect_stale2.contains("pair_generation_changed"),
            "{collect_stale2}"
        );
        if has_v6 {
            let parsed3 = parse_x509_der(&cert3).unwrap();
            assert!(parsed3.san_ips.contains(&IpAddr::V6(Ipv6Addr::LOCALHOST)));
        }

        // 7. 停用（enabled: false）：兩條已升級 WS 與不看權杖 WS 全數立即斷開，註冊表停用。
        let lgen3 = rt.active_listener_generation().unwrap();
        let mut ws_ev3 = connect_tls_ws(new_sock, &host, "/api/v1/events").await;
        let mut ws_st3 = connect_tls_ws(new_sock, &host, "/api/v1/sessions/s1/stream").await;
        assert_eq!(
            ws_ev3.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st3.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );

        let (s_off, e_off) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            4,
            NearbyPatch {
                enabled: false,
                interface_id: None,
                instance_name: None,
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        rt.wait_pending_drains().await;
        assert_eq!(s_off.revision, 5);
        assert!(!e_off.effective);
        expect_ws_disconnected(&mut ws_ev3).await;
        expect_ws_disconnected(&mut ws_st3).await;
        assert_eq!(
            registry
                .verify_pairing_generation(&gen2, lgen3, 1_765_000_000_000)
                .unwrap_err()
                .1,
            ERR_PAIR_GENERATION_CHANGED.1
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn nearby_router_accepts_cert_san_dns_and_ip_authorities_and_enforces_405() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::AppState::for_test(dir.path());
        let token = state
            .store
            .create_token("附近合成裝置")
            .unwrap()
            .get("token")
            .unwrap()
            .as_str()
            .unwrap()
            .to_owned();
        let nearby_router = crate::http::nearby::router(Arc::clone(&state));
        let limits = Arc::new(Limits::default());
        let registry = Arc::new(GenerationRegistry::new());
        let has_v6 = ipv6_loopback_available();
        let mut interfaces = vec![(
            "if-v4",
            "Loopback v4",
            vec![BindAddr::v4(Ipv4Addr::LOCALHOST)],
        )];
        if has_v6 {
            interfaces.push((
                "if-dual",
                "Loopback Dual",
                vec![
                    BindAddr::v4(Ipv4Addr::LOCALHOST),
                    BindAddr::v6(Ipv6Addr::LOCALHOST, 0),
                ],
            ));
        }
        let resolver = Arc::new(MapResolver::new(interfaces));
        let (range_lo, range_hi) = next_test_port_range();
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                resolver,
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(nearby_router)
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        let target_if = if has_v6 { "if-dual" } else { "if-v4" };
        let (saved, eff) = apply_via_b_flow(
            &state.store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some(target_if.into()),
                instance_name: Some("Nearby-San-Test".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert!(eff.effective);
        let host = saved.service_host.clone().unwrap();
        let port = saved.port.unwrap();
        let v4_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);

        // 1. 合法 SAN .local 主機名 + 埠通過 D boundary 並經認證回 200。
        let (res_dns, cert_der) = https_request(
            v4_addr,
            &host,
            &format!(
                "GET /api/v1/info HTTP/1.1\r\nHost: {host}:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        assert!(res_dns.starts_with("HTTP/1.1 200 OK"), "{res_dns}");
        assert!(res_dns.contains("\"entry\":\"nearby\""), "{res_dns}");

        // 核對 build_cert_authorities 內容與當代憑證 SAN 一致。
        let parsed = parse_x509_der(&cert_der).unwrap();
        let authorities = build_cert_authorities(&parsed, port).unwrap();
        let auth_strs: Vec<&str> = authorities.iter().map(Authority::as_str).collect();
        assert!(auth_strs.contains(&format!("{host}:{port}").as_str()));
        assert!(auth_strs.contains(&format!("127.0.0.1:{port}").as_str()));
        if has_v6 {
            assert!(auth_strs.contains(&format!("[::1]:{port}").as_str()));
        }

        // 2. 當代憑證 SAN IPv4 位址 + 監聽埠亦獲 D boundary 放行回 200。
        let (res_v4, _) = https_request(
            v4_addr,
            &host,
            &format!(
                "GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        assert!(res_v4.starts_with("HTTP/1.1 200 OK"), "{res_v4}");

        // 3. 若具 IPv6，當代憑證 SAN IPv6（加方括號）+ 監聽埠亦獲放行回 200。
        if has_v6 {
            let v6_addr = SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), port);
            let (res_v6, _) = https_request(
                v6_addr,
                &host,
                &format!(
                    "GET /api/v1/info HTTP/1.1\r\nHost: [::1]:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            )
            .await;
            assert!(res_v6.starts_with("HTTP/1.1 200 OK"), "{res_v6}");
        }

        // 4. 不在當代憑證 SAN 內的 Host 或錯誤埠遭 D boundary 拒絕（403）。
        let (res_evil, _) = https_request(
            v4_addr,
            &host,
            &format!(
                "GET /api/v1/info HTTP/1.1\r\nHost: evil.local:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        assert!(res_evil.starts_with("HTTP/1.1 403 Forbidden"), "{res_evil}");

        let wrong_port = if port == 65535 { port - 1 } else { port + 1 };
        let (res_wrong_port, _) = https_request(
            v4_addr,
            &host,
            &format!(
                "GET /api/v1/info HTTP/1.1\r\nHost: 127.0.0.1:{wrong_port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        assert!(
            res_wrong_port.starts_with("HTTP/1.1 403 Forbidden"),
            "{res_wrong_port}"
        );

        // 5. 路徑存在但方法不允許時，未帶認證亦直接在認證前回 405。
        let (res_405, _) = https_request(
            v4_addr,
            &host,
            &format!(
                "DELETE /api/v1/credential HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
            ),
        )
        .await;
        assert!(
            res_405.starts_with("HTTP/1.1 405 Method Not Allowed"),
            "{res_405}"
        );

        rt.shutdown_and_wait().await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn own_port_rebind_retries_briefly_without_changing_port() {
        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::new(Mutex::new(HashMap::new())),
        };
        let router = build_test_router(app);
        let resolver = Arc::new(MapResolver::new(vec![(
            "if-loop",
            "Loopback",
            vec![BindAddr::v4(Ipv4Addr::LOCALHOST)],
        )]));
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                resolver,
                Arc::new(crate::discovery::bonjour::NoopAdvertiser),
                Handle::current(),
            )
            .with_router(router)
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        let (s1, _) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some("if-loop".into()),
                instance_name: None,
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        let port = s1.port.unwrap();
        assert!((range_lo..=range_hi).contains(&port));

        // 模擬本實例剛放掉該埠，但因非同步收尾或子程序 fork-exec 晚 120ms 才真正關閉。
        rt.shutdown_and_wait().await;
        let transient_holder =
            bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port))
                .unwrap();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(120)).await;
            drop(transient_holder);
        });

        // 在 1 秒有界重試內必須恢復於原埠（不偷換埠、不加 revision）。
        let _ = rt.restore_with_admin(&store, &admin, t0).await.unwrap();
        rt.wait_announcements_settled().await;
        let restored = rt.effective(&store.guidance_settings().unwrap());
        assert!(restored.effective);
        assert_eq!(rt.bound_addrs()[0].port(), port);
        assert_eq!(store.guidance_settings().unwrap().revision, 1);

        rt.shutdown_and_wait().await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn app_state_guidance_http_patch_late_router_binding_and_reason_code() {
        use crate::discovery::bonjour::{
            FakeAdvertiser, SystemInterfaceResolver, MAX_RECORD_TTL_SECS,
        };
        use crate::discovery::ingress::TaggedListener;
        use crate::system::{NetworkAddr, PhysicalInterface};
        use serde_json::{json, Value};

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let dir = tempfile::tempdir().unwrap();
        let mut state = crate::AppState::for_test(dir.path());
        let token = state.store.create_token("真管理路由整合測試").unwrap()["token"]
            .as_str()
            .unwrap()
            .to_owned();

        let iface_eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x11, 0x22, 0x33, 0x44, 0x55],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let iface_eth1 = PhysicalInterface {
            name: "eth1".into(),
            index: 3,
            hardware_id: vec![0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let list = Arc::new(Mutex::new(vec![iface_eth0.clone(), iface_eth1.clone()]));
        let list_for_resolver = Arc::clone(&list);
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x42u8; 32],
            move || list_for_resolver.lock().unwrap().clone(),
            false,
        ));
        let eth0_id = resolver.interface_id_for(&iface_eth0);

        let advertiser = Arc::new(FakeAdvertiser::new());
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let t0 = fixed_time(1_765_000_000);
        // 先建立 LanTlsRuntime（不傳 router），掛進 AppState.guidance，再晚綁定 router！
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path().join("data"),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        Arc::get_mut(&mut state).unwrap().guidance = Admin::with_runtime(Arc::new(Arc::clone(&rt)));

        // 開啟真正的 HTTP 管理路由（經過 B 的 Admin::patch_settings / get_settings）。
        let mgmt_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mgmt_addr = mgmt_listener.local_addr().unwrap();
        let mgmt_router = crate::http::guidance_router(Arc::clone(&state));
        let mgmt_task = tokio::spawn(async move {
            let _ = axum::serve(
                TaggedListener::new(mgmt_listener, Entry::Main),
                mgmt_router.into_make_service_with_connect_info::<Ingress>(),
            )
            .await;
        });

        let client = reqwest::Client::new();
        let base_url = format!("http://{mgmt_addr}/api/v1/system/connection-guidance");
        let send_patch = |payload: Value| {
            client
                .patch(&base_url)
                .bearer_auth(&token)
                .header(axum::http::header::CONTENT_TYPE, "application/json")
                .body(serde_json::to_vec(&payload).unwrap())
                .send()
        };
        let read_json = |resp: reqwest::Response| async move {
            let status = resp.status();
            let bytes = resp.bytes().await.unwrap();
            let value: Value = serde_json::from_slice(&bytes).unwrap();
            (status, value)
        };

        // 1. router 尚未晚綁定前，真 HTTP PATCH 啟用必須 fail-closed 回 503 tls_unavailable。
        let (status_unready, body_unready) = read_json(
            send_patch(json!({
                "expectedRevision": 0,
                "nearby": { "enabled": true, "interfaceId": eth0_id, "instanceName": "Tap-Lab" }
            }))
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status_unready, StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(body_unready["code"], "tls_unavailable");

        // 2. 晚綁定 D 的真實 nearby::router 後，透過真 HTTP PATCH 啟用。
        rt.bind_state(&state);
        rt.set_router(crate::http::nearby::router(Arc::clone(&state)))
            .expect("首次晚綁定 router 應成功");
        let send_get = || {
            let client = client.clone();
            let base_url = base_url.clone();
            let token = token.clone();
            async move {
                read_json(
                    client
                        .get(&base_url)
                        .bearer_auth(&token)
                        .send()
                        .await
                        .unwrap(),
                )
                .await
            }
        };
        let (status_on, body_on) = read_json(
            send_patch(json!({
                "expectedRevision": 0,
                "nearby": { "enabled": true, "interfaceId": eth0_id, "instanceName": "Tap-Lab" }
            }))
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status_on, StatusCode::OK);
        assert_eq!(body_on["revision"], 1);
        assert_eq!(body_on["nearby"]["enabled"], true);
        // 公告在 3 秒內完成時，PATCH 的回應本身就是「已生效」，頁面不必再輪詢。假廣播器瞬間完成，正常時
        // 一定是已生效；機器極忙、等待逾時時只能是「正在发布」，之後的 GET 才是已生效（不依賴真實時間）。
        let published = |body: &Value| {
            body["nearby"]["effective"] == true && body["nearby"]["reasonCode"].is_null()
                || body["nearby"]["reasonCode"] == "announcing"
        };
        assert!(published(&body_on), "{body_on}");
        rt.wait_announcements_settled().await;
        let (status_get1, body_get1) = send_get().await;
        assert_eq!(status_get1, StatusCode::OK);
        assert_eq!(body_get1["nearby"]["effective"], true);
        assert!(body_get1["nearby"]["authority"].is_string());
        assert!(body_get1["nearby"]["spkiSha256"].is_string());
        assert!(body_get1["nearby"]["reason"].is_null());
        assert!(body_get1["nearby"]["reasonCode"].is_null());
        let port1 = body_get1["nearby"]["port"].as_u64().unwrap() as u16;
        let pin1 = body_get1["nearby"]["spkiSha256"]
            .as_str()
            .unwrap()
            .to_owned();
        let lgen1 = rt.active_listener_generation().unwrap();

        // 驗證另一張卡 eth1 零公告、TTL 有界（<= 120s）且 TXT 只有 v=1、tls=1。
        assert_eq!(advertiser.registrations_on("eth0"), 1);
        assert_eq!(advertiser.registrations_on("eth1"), 0);
        let ann1 = advertiser.registrations().pop().unwrap();
        assert_eq!(ann1.instance_name, "Tap-Lab");
        assert!(ann1.host_ttl <= MAX_RECORD_TTL_SECS && ann1.other_ttl <= MAX_RECORD_TTL_SECS);
        assert_eq!(
            ann1.txt,
            vec![("v".into(), "1".into()), ("tls".into(), "1".into())]
        );

        // 3. 真 HTTP PATCH 改名稱：監聽世代不變、SPKI 不變、舊公告撤銷並以新名重註冊，eth1 仍零公告。
        let (status_rename, body_rename) = read_json(
            send_patch(json!({
                "expectedRevision": 1,
                "nearby": { "enabled": true, "interfaceId": eth0_id, "instanceName": "Tap-Lab-2" }
            }))
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status_rename, StatusCode::OK);
        assert_eq!(body_rename["revision"], 2);
        assert!(published(&body_rename), "{body_rename}");
        rt.wait_announcements_settled().await;
        let (_, body_get2) = send_get().await;
        assert_eq!(body_get2["nearby"]["effective"], true);
        assert_eq!(body_get2["nearby"]["spkiSha256"], pin1);
        assert_eq!(rt.active_listener_generation().unwrap(), lgen1);
        assert_eq!(advertiser.registrations_on("eth0"), 2);
        assert_eq!(advertiser.registrations_on("eth1"), 0);
        assert_eq!(advertiser.withdrawals().len(), 1);

        // 4. 真 HTTP PATCH 明示換鑰：SPKI 變更、監聽世代變更。
        let (status_rot, body_rot) = read_json(
            send_patch(json!({
                "expectedRevision": 2,
                "nearby": { "enabled": true, "interfaceId": eth0_id, "instanceName": "Tap-Lab-2", "rotateKey": true }
            }))
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status_rot, StatusCode::OK);
        assert_eq!(body_rot["revision"], 3);
        rt.wait_announcements_settled().await;
        let (_, body_get3) = send_get().await;
        assert_eq!(body_get3["nearby"]["effective"], true);
        assert_ne!(body_get3["nearby"]["spkiSha256"], pin1);
        assert_ne!(rt.active_listener_generation().unwrap(), lgen1);

        // 5. 模擬重啟後原埠被外部占用：GET 必須回傳機器可讀 reasonCode: "port_in_use"，前端據此重選埠後恢復生效！
        rt.shutdown_and_wait().await;
        let blocker =
            bind_test_tcp_with_retry(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port1))
                .unwrap();
        let err = rt
            .restore_with_admin(&state.store, &state.guidance, t0)
            .await
            .err()
            .unwrap();
        assert_eq!(err.1, "port_in_use");

        let (status_blocked, get_blocked) = send_get().await;
        assert_eq!(status_blocked, StatusCode::OK);
        assert_eq!(get_blocked["nearby"]["enabled"], true);
        assert_eq!(get_blocked["nearby"]["effective"], false);
        assert_eq!(get_blocked["nearby"]["reasonCode"], "port_in_use");
        assert_eq!(
            get_blocked["nearby"]["reason"],
            "端口已被占用，未更改原有服务"
        );
        assert!(get_blocked["nearby"]["spkiSha256"].is_null());

        let (status_reselect, body_reselect) = read_json(
            send_patch(json!({
                "expectedRevision": 3,
                "nearby": { "enabled": true, "interfaceId": eth0_id, "reselectPort": true }
            }))
            .await
            .unwrap(),
        )
        .await;
        assert_eq!(status_reselect, StatusCode::OK);
        assert_eq!(body_reselect["revision"], 4);
        rt.wait_announcements_settled().await;
        let (_, body_get4) = send_get().await;
        assert_eq!(body_get4["nearby"]["effective"], true);
        assert!(body_get4["nearby"]["reasonCode"].is_null());
        assert_ne!(body_get4["nearby"]["port"].as_u64().unwrap() as u16, port1);

        drop(blocker);
        rt.shutdown_and_wait().await;
        mgmt_task.abort();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn lifecycle_bind_cas_listen_register_partial_failure_wake_card_swap_and_ws_cancel() {
        use crate::discovery::bonjour::{
            AnnounceError, FakeAdvertiser, FakeNetworkWatcher, SystemInterfaceResolver, WatchEvent,
            LOCAL_NETWORK_PERMISSION_MSG, MAX_RECORD_TTL_SECS,
        };
        use crate::system::{NetworkAddr, PhysicalInterface};
        use std::sync::atomic::AtomicBool;

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let pairings = Arc::new(Mutex::new(HashMap::new()));
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::clone(&pairings),
        };
        let router = build_test_router(app);

        let iface_eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x10, 0x20, 0x30, 0x40, 0x50],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let iface_eth1 = PhysicalInterface {
            name: "eth1".into(),
            index: 3,
            hardware_id: vec![0x02, 0x60, 0x70, 0x80, 0x90, 0xa0],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let ifaces = Arc::new(Mutex::new(vec![iface_eth0.clone(), iface_eth1.clone()]));
        let ifaces_clone = Arc::clone(&ifaces);
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x77u8; 32],
            move || ifaces_clone.lock().unwrap().clone(),
            false,
        ));
        let eth0_id = resolver.interface_id_for(&iface_eth0);

        let advertiser = Arc::new(FakeAdvertiser::new());
        let watcher = Arc::new(FakeNetworkWatcher::new());
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_router(router)
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Arc::new(Admin::with_runtime(Arc::new(Arc::clone(&rt))));

        // 1. 驗證嚴格順序 bind → CAS → listen → register：
        //    在 register 回呼執行當下，SQLite 必須已提交 revision=1 且 TCP 監聽已開始接受連線！
        let order_verified = Arc::new(AtomicBool::new(false));
        let order_flag = Arc::clone(&order_verified);
        let store_for_cb = Arc::clone(&store);
        advertiser.set_on_register(move |ann| {
            let saved = store_for_cb.guidance_settings().unwrap();
            assert!(
                saved.enabled && saved.revision >= 1,
                "register 前必須已完成 CAS 提交"
            );
            assert_eq!(saved.port, Some(ann.port));
            assert!(ann.host_ttl <= MAX_RECORD_TTL_SECS && ann.other_ttl <= MAX_RECORD_TTL_SECS);
            let sock = SocketAddr::new(ann.addrs[0], ann.port);
            assert!(
                std::net::TcpStream::connect_timeout(&sock, Duration::from_millis(500)).is_ok(),
                "register 前必須已完成 listen"
            );
            order_flag.store(true, Ordering::SeqCst);
        });

        let (s1, e1) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some(eth0_id.clone()),
                instance_name: Some("Lab-Node".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert!(e1.effective);
        assert!(order_verified.load(Ordering::SeqCst));
        assert_eq!(advertiser.registrations_on("eth0"), 1);
        assert_eq!(advertiser.registrations_on("eth1"), 0);

        // 2. 部分失敗撤銷：注入廣播權限拒絕 → CAS 提交新 revision，但 listen 立即撤回關閉、
        //    註冊表停用，回傳 broadcast_unavailable 與本地網路權限簡體提示。
        advertiser.set_fail_next(AnnounceError::permission_denied("EPERM"));
        let (s_fail, e_fail) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            1,
            NearbyPatch {
                enabled: true,
                interface_id: Some(eth0_id.clone()),
                instance_name: Some("Lab-Node-Perm".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(s_fail.revision, 2);
        assert!(!e_fail.effective);
        assert_eq!(e_fail.reason_code, Some("local_network_denied"));
        assert_eq!(e_fail.reason, Some(LOCAL_NETWORK_PERMISSION_MSG));
        assert!(rt.bound_addrs().is_empty(), "公告失敗後必須立即撤回監聽器");
        assert_eq!(registry.current(), None);
        assert_eq!(advertiser.active_count(), 0);

        // 3. 啟動完整背景生命週期：自動恢復監聽與公告；建立事件與終端兩條已升級 WS。
        let (stop_tx, stop_rx) = watch::channel(false);
        let lifecycle = rt.spawn_lifecycle_with_interval(
            Arc::clone(&store),
            Arc::clone(&admin),
            Arc::clone(&watcher) as Arc<dyn NetworkWatcher>,
            Duration::from_secs(60),
            stop_rx,
        );
        // 等待啟動恢復完成。
        let deadline = Instant::now() + Duration::from_secs(3);
        while rt.bound_addrs().is_empty() {
            assert!(Instant::now() < deadline, "背景生命週期應自動恢復監聽");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let host = s1.service_host.clone().unwrap();
        let sock = rt.bound_addrs()[0];
        let lgen_before_periodic = rt.active_listener_generation().unwrap();
        let mut ws_ev = connect_tls_ws(sock, &host, "/api/v1/events").await;
        let mut ws_st = connect_tls_ws(sock, &host, "/api/v1/sessions/s1/stream").await;
        assert_eq!(
            ws_ev.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );

        // 4. 介面未變時送出 NetworkChanged：等到這次重核確實完成再斷言，必須冪等不切斷既有 WS、世代不變！
        let count_before_noop = rt.reconcile_count();
        watcher.emit(WatchEvent::NetworkChanged).await;
        let deadline = Instant::now() + Duration::from_secs(3);
        while rt.reconcile_count() <= count_before_noop {
            assert!(Instant::now() < deadline, "應完成介面未變時的重核");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        rt.wait_announcements_settled().await;
        assert_eq!(
            rt.active_listener_generation().unwrap(),
            lgen_before_periodic
        );
        assert_ws_still_alive(&mut ws_ev).await;
        assert_ws_still_alive(&mut ws_st).await;

        // 5. 系統喚醒（WatchEvent::Wake）：先廢止舊世代、斷開兩條已升級 WS、撤銷舊公告，再以新世代恢復！
        let lgen_before_wake = rt.active_listener_generation().unwrap();
        let gen_before_wake = s_fail.key_generation.clone().unwrap();
        watcher.emit(WatchEvent::Wake).await;
        expect_ws_disconnected(&mut ws_ev).await;
        expect_ws_disconnected(&mut ws_st).await;
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(new_lgen) = rt.active_listener_generation() {
                if new_lgen != lgen_before_wake && advertiser.active_count() == 1 {
                    break;
                }
            }
            assert!(
                Instant::now() < deadline,
                "喚醒後應以全新世代恢復監聽與公告"
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            registry
                .verify_pairing_generation(&gen_before_wake, lgen_before_wake, 1_765_000_000_000)
                .unwrap_err()
                .1,
            ERR_PAIR_GENERATION_CHANGED.1
        );

        // 6. 換卡（eth0 硬體識別變更，只剩換卡後的 eth0 與另一張 eth1）：
        //    兩條已升級 WS 立即斷開、撤銷舊公告、進入不生效並回 invalid_interface，絕不自動切到 eth1！
        let sock_after_wake = rt.bound_addrs()[0];
        let mut ws_ev2 = connect_tls_ws(sock_after_wake, &host, "/api/v1/events").await;
        let mut ws_st2 = connect_tls_ws(sock_after_wake, &host, "/api/v1/sessions/s1/stream").await;
        assert_eq!(
            ws_ev2.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st2.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );
        {
            let mut guard = ifaces.lock().unwrap();
            let mut swapped = iface_eth0.clone();
            swapped.hardware_id = vec![0x02, 0x99, 0x88, 0x77, 0x66, 0x55];
            *guard = vec![swapped, iface_eth1.clone()];
        }
        watcher.emit(WatchEvent::NetworkChanged).await;
        expect_ws_disconnected(&mut ws_ev2).await;
        expect_ws_disconnected(&mut ws_st2).await;
        let deadline = Instant::now() + Duration::from_secs(3);
        while !rt.bound_addrs().is_empty() || advertiser.active_count() != 0 {
            assert!(Instant::now() < deadline, "換卡後必須停止監聽並撤銷舊公告");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let eff_swapped = rt.effective(&store.guidance_settings().unwrap());
        assert!(!eff_swapped.effective);
        assert_eq!(eff_swapped.reason_code, Some("invalid_interface"));
        assert_eq!(
            advertiser.registrations_on("eth1"),
            0,
            "另一張卡全程必須零公告"
        );

        // 7. 優雅退出：送出 shutdown 後生命週期任務乾淨結束且無殘留公告，並關閉共用長駐 daemon。
        let _ = stop_tx.send(true);
        timeout(Duration::from_secs(3), lifecycle)
            .await
            .expect("生命週期任務應於關機時乾淨退出")
            .unwrap();
        assert_eq!(advertiser.active_count(), 0);
        assert_eq!(advertiser.shutdown_calls(), 1);
    }

    /// 廣播器阻塞時，PATCH 與 GET 皆不卡住設定鎖；放行後背景完成公告並自動轉為生效。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn blocking_advertiser_does_not_block_settings_lock_or_get() {
        use crate::discovery::bonjour::{FakeAdvertiser, SystemInterfaceResolver};
        use crate::discovery::ingress::TaggedListener;
        use crate::system::{NetworkAddr, PhysicalInterface};
        use serde_json::{json, Value};
        use std::sync::Condvar;

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let dir = tempfile::tempdir().unwrap();
        let mut state = crate::AppState::for_test(dir.path());
        let token = state
            .store
            .create_token("阻塞廣播器不卡設定鎖測試")
            .unwrap()["token"]
            .as_str()
            .unwrap()
            .to_owned();

        let iface_eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x31, 0x32, 0x33, 0x34, 0x35],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x66u8; 32],
            move || vec![iface_eth0.clone()],
            false,
        ));
        let eth0_id = resolver.interfaces()[0].id.clone();

        // 注入可控制的阻塞門檻，模擬慢速或阻塞的 mDNS 註冊。放行由 Drop 守衛負責：任何斷言失敗（panic）時也會
        // 放行，blocking 執行緒不會卡住、測試失敗而不是掛住。
        let gate = Arc::new((Mutex::new((false, false)), Condvar::new()));
        struct Release(Arc<(Mutex<(bool, bool)>, Condvar)>);
        impl Release {
            fn open(&self) {
                let (lock, cv) = &*self.0;
                lock.lock().unwrap_or_else(|e| e.into_inner()).1 = true;
                cv.notify_all();
            }
        }
        impl Drop for Release {
            fn drop(&mut self) {
                self.open();
            }
        }
        let release = Release(Arc::clone(&gate));
        let gate_for_cb = Arc::clone(&gate);
        let advertiser = Arc::new(FakeAdvertiser::new());
        advertiser.set_on_register(move |_| {
            let (lock, cv) = &*gate_for_cb;
            let mut st = lock.lock().unwrap();
            st.0 = true; // 已進入 register
            cv.notify_all();
            while !st.1 {
                st = cv.wait(st).unwrap();
            }
        });

        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        // tailnet 結果直接注入：回應投影不去找、不執行真的 `tailscale`，計時不含外部程序。
        Arc::get_mut(&mut state).unwrap().guidance = Admin::new(
            Arc::new(Arc::clone(&rt)),
            Arc::new(|_| {
                Box::pin(async {
                    crate::discovery::tailnet::TailnetGuidance {
                        state: crate::discovery::tailnet::TailnetState::NoServe,
                        private_url: None,
                        reason: None,
                        cli_version: None,
                        serve_example: None,
                    }
                })
            }),
        );
        rt.bind_state(&state);
        rt.set_router(crate::http::nearby::router(Arc::clone(&state)))
            .unwrap();

        let mgmt_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mgmt_addr = mgmt_listener.local_addr().unwrap();
        let mgmt_router = crate::http::guidance_router(Arc::clone(&state));
        let mgmt_task = tokio::spawn(async move {
            let _ = axum::serve(
                TaggedListener::new(mgmt_listener, Entry::Main),
                mgmt_router.into_make_service_with_connect_info::<Ingress>(),
            )
            .await;
        });

        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let base_url = format!("http://{mgmt_addr}/api/v1/system/connection-guidance");

        // 1. 送出 PATCH：廣播器完全卡在 gate 時，PATCH 放鎖後最多等 3 秒，回 `announcing`（不在鎖內等公告）。
        // 逾時 30 秒只防掛住；gate 關著還能回應，就證明它沒有等到公告完成。
        let patch_body = serde_json::to_vec(&json!({
            "expectedRevision": 0,
            "nearby": { "enabled": true, "interfaceId": eth0_id, "instanceName": "Blocked-Test" }
        }))
        .unwrap();
        let patch_resp = timeout(
            Duration::from_secs(30),
            client
                .patch(&base_url)
                .bearer_auth(&token)
                .header(reqwest::header::ORIGIN, format!("http://{mgmt_addr}"))
                .header(axum::http::header::CONTENT_TYPE, "application/json")
                .body(patch_body)
                .send(),
        )
        .await
        .expect("PATCH 不可被背景廣播器阻塞")
        .unwrap();
        assert_eq!(patch_resp.status(), StatusCode::OK);
        let patch_json: Value = serde_json::from_slice(&patch_resp.bytes().await.unwrap()).unwrap();
        assert_eq!(patch_json["nearby"]["effective"], false);
        assert_eq!(patch_json["nearby"]["reasonCode"], "announcing");

        // 等背景執行緒確認已進入阻塞中的 register（輪詢、期限 30 秒）。
        let entered = {
            let gate = Arc::clone(&gate);
            move || gate.0.lock().unwrap_or_else(|e| e.into_inner()).0
        };
        let deadline = Instant::now() + Duration::from_secs(30);
        while !entered() {
            assert!(Instant::now() < deadline, "背景廣播器應已開始執行 register");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        // 2. 廣播器仍阻塞期間，GET 照樣取得設定鎖回應：`announcing`，不誤報 tls_unavailable 或 broadcast_unavailable。
        let get_resp = timeout(
            Duration::from_secs(30),
            client.get(&base_url).bearer_auth(&token).send(),
        )
        .await
        .expect("廣播進行中 GET 不可被設定鎖阻塞")
        .unwrap();
        assert_eq!(get_resp.status(), StatusCode::OK);
        let get_body: Value = serde_json::from_slice(&get_resp.bytes().await.unwrap()).unwrap();
        assert_eq!(get_body["nearby"]["effective"], false);
        assert_eq!(get_body["nearby"]["reasonCode"], "announcing");

        // 3. 放行廣播器後等待背景完成：下一次 GET 立刻回傳 effective: true。
        release.open();
        timeout(Duration::from_secs(30), rt.wait_announcements_settled())
            .await
            .expect("放行後公告應完成");
        let final_resp = client
            .get(&base_url)
            .bearer_auth(&token)
            .send()
            .await
            .unwrap();
        let final_body: Value = serde_json::from_slice(&final_resp.bytes().await.unwrap()).unwrap();
        assert_eq!(final_body["nearby"]["effective"], true);
        assert!(final_body["nearby"]["reasonCode"].is_null());

        rt.shutdown_and_wait().await;
        mgmt_task.abort();
    }

    /// 公告不健康（set_healthy(false)）與名稱衝突（set_name_conflict(true)）只重試公告，
    /// 不重建 TLS 監聽、不斷開兩條 WS、不誤報 tls_unavailable，且名稱衝突自動加後綴 `(2)` 並回報 `name_conflict`。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn unhealthy_announcement_and_name_conflict_only_retry_announcement_without_dropping_tls()
    {
        use crate::discovery::bonjour::{FakeAdvertiser, SystemInterfaceResolver};
        use crate::system::{NetworkAddr, PhysicalInterface};

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let pairings = Arc::new(Mutex::new(HashMap::new()));
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::clone(&pairings),
        };
        let router = build_test_router(app);

        let iface_eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x41, 0x42, 0x43, 0x44, 0x45],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x55u8; 32],
            move || vec![iface_eth0.clone()],
            false,
        ));
        let eth0_id = resolver.interfaces()[0].id.clone();

        let advertiser = Arc::new(FakeAdvertiser::new());
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_router(router)
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Arc::new(Admin::with_runtime(Arc::new(Arc::clone(&rt))));
        rt.bind_admin(&admin, Some(&store));

        let (s1, e1) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some(eth0_id),
                instance_name: Some("Tap-Code-7QX4".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert!(e1.effective);
        let host = s1.service_host.clone().unwrap();
        let sock = rt.bound_addrs()[0];
        let lgen_initial = rt.active_listener_generation().unwrap();

        let mut ws_ev = connect_tls_ws(sock, &host, "/api/v1/events").await;
        let mut ws_st = connect_tls_ws(sock, &host, "/api/v1/sessions/s1/stream").await;
        assert_eq!(
            ws_ev.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("events-ready".into())
        );
        assert_eq!(
            ws_st.next().await.unwrap().unwrap(),
            ClientWsMsg::Text("stream-ready".into())
        );

        // 1. 一般公告不健康：不生效原因不可誤報 tls_unavailable；週期重核只重試公告，不斷線、世代不變！
        advertiser.set_healthy(false);
        let eff_unhealthy = rt.effective(&s1);
        assert!(!eff_unhealthy.effective);
        assert_ne!(eff_unhealthy.reason_code, Some("tls_unavailable"));
        assert_eq!(eff_unhealthy.reason_code, Some("broadcast_unavailable"));

        let _ = rt
            .reconcile_with_admin(&store, &admin, ReconcileTrigger::Periodic, t0)
            .await
            .unwrap();
        rt.wait_announcements_settled().await;
        assert!(rt.effective(&s1).effective);
        assert_eq!(
            rt.active_listener_generation().unwrap(),
            lgen_initial,
            "公告不健康重試絕不可重建 TLS 監聽世代"
        );
        assert_eq!(advertiser.registrations_on("eth0"), 2);
        assert_ws_still_alive(&mut ws_ev).await;
        assert_ws_still_alive(&mut ws_st).await;

        // 2. 名稱衝突：不生效立即回報 name_conflict（不誤報 tls_unavailable）；重核自動改用 `Tap-Code-7QX4 (2)`
        //    只重試公告，不斷線、世代不變！
        advertiser.set_name_conflict(true);
        let eff_conflict = rt.effective(&s1);
        assert!(!eff_conflict.effective);
        assert_eq!(eff_conflict.reason_code, Some("name_conflict"));
        assert_ne!(eff_conflict.reason_code, Some("tls_unavailable"));

        let _ = rt
            .reconcile_with_admin(&store, &admin, ReconcileTrigger::Periodic, t0)
            .await
            .unwrap();
        rt.wait_announcements_settled().await;
        assert!(rt.effective(&s1).effective);
        assert_eq!(
            rt.announced_instance_name().as_deref(),
            Some("Tap-Code-7QX4 (2)")
        );
        assert_eq!(
            advertiser.registrations().last().unwrap().instance_name,
            "Tap-Code-7QX4 (2)"
        );
        assert_eq!(
            rt.active_listener_generation().unwrap(),
            lgen_initial,
            "名稱衝突改加後綴重試絕不可重建 TLS 監聽世代"
        );
        assert_ws_still_alive(&mut ws_ev).await;
        assert_ws_still_alive(&mut ws_st).await;

        rt.shutdown_and_wait().await;
    }

    /// 持續失敗的退避與暫停（不依賴真實時間窗與固定 sleep）。退避用很大的基準（60 秒）證明「退避期間
    /// 不重試」，到期用測試直接把 `next_retry_at` 設成過去；網卡變化不重置退避、不解除暫停；權限被拒後只有
    /// 「重新检查」、PATCH、喚醒、啟動才重試。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn persistent_failure_backs_off_and_pauses_until_recheck() {
        use crate::discovery::bonjour::{
            AnnounceError, FakeAdvertiser, FakeNetworkWatcher, SystemInterfaceResolver, WatchEvent,
            LOCAL_NETWORK_PERMISSION_MSG,
        };
        use crate::system::{NetworkAddr, PhysicalInterface};
        use std::sync::atomic::AtomicUsize;

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let pairings = Arc::new(Mutex::new(HashMap::new()));
        let app = TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::clone(&pairings),
        };
        let router = build_test_router(app);

        let iface_eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x51, 0x52, 0x53, 0x54, 0x55],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x44u8; 32],
            move || vec![iface_eth0.clone()],
            false,
        ));
        let eth0_id = resolver.interfaces()[0].id.clone();

        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_cb = Arc::clone(&attempts);
        let advertiser = Arc::new(FakeAdvertiser::new());
        advertiser.set_on_register(move |_| {
            attempts_cb.fetch_add(1, Ordering::SeqCst);
        });
        advertiser.set_fail_always(Some(AnnounceError::other("multicast down")));

        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_router(router)
            .with_backoff_base(Duration::from_secs(60))
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Arc::new(Admin::with_runtime(Arc::new(Arc::clone(&rt))));
        rt.bind_admin(&admin, Some(&store));
        let expire = || {
            rt.state.lock().unwrap().retry.next_retry_at =
                Some(Instant::now() - Duration::from_millis(1));
        };
        let run = |trigger| {
            let rt = Arc::clone(&rt);
            let store = Arc::clone(&store);
            let admin = Arc::clone(&admin);
            async move {
                let _ = rt.reconcile_with_admin(&store, &admin, trigger, t0).await;
                rt.wait_announcements_settled().await;
            }
        };

        // 1. 首次啟用失敗：之後退避 60 秒，Periodic 與網卡變化都不重試（網卡變化不重置退避）。
        let (s1, e1) = apply_via_b_flow(
            &store,
            &rt,
            &admin,
            0,
            NearbyPatch {
                enabled: true,
                interface_id: Some(eth0_id.clone()),
                instance_name: Some("Backoff-Node".into()),
                rotate_key: false,
                reselect_port: false,
            },
        )
        .await
        .unwrap();
        assert!(!e1.effective);
        assert_eq!(e1.reason_code, Some("broadcast_unavailable"));
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
        for trigger in [
            ReconcileTrigger::Periodic,
            ReconcileTrigger::Periodic,
            ReconcileTrigger::NetworkChange,
            ReconcileTrigger::NetworkChange,
        ] {
            run(trigger).await;
        }
        assert_eq!(attempts.load(Ordering::SeqCst), 1, "退避期間不得重試");

        // 2. 退避到期：Periodic 重試一次。
        expire();
        run(ReconcileTrigger::Periodic).await;
        assert_eq!(attempts.load(Ordering::SeqCst), 2);

        // 3. 本地網路權限被拒：回報 local_network_denied 並暫停；即使退避到期，Periodic 與網卡變化都不重試。
        advertiser.set_fail_always(Some(AnnounceError::permission_denied("EPERM")));
        run(ReconcileTrigger::Wake).await;
        let eff_denied = rt.effective(&s1);
        assert!(!eff_denied.effective);
        assert_eq!(eff_denied.reason_code, Some("local_network_denied"));
        assert_eq!(eff_denied.reason, Some(LOCAL_NETWORK_PERMISSION_MSG));
        let count_after_denied = attempts.load(Ordering::SeqCst);
        expire();
        run(ReconcileTrigger::Periodic).await;
        run(ReconcileTrigger::NetworkChange).await;
        assert_eq!(
            attempts.load(Ordering::SeqCst),
            count_after_denied,
            "local_network_denied 後不得自動重試"
        );

        // 4. 使用者處理好權限、按「重新检查」：生命週期清掉暫停、立刻重試並恢復生效。啟動時那一次重核照樣被拒
        //    （權限還沒好）；之後網卡變化也不重試，只有重新检查才重試。
        let watcher = Arc::new(FakeNetworkWatcher::new());
        let (stop_tx, stop_rx) = watch::channel(false);
        let before_start = rt.reconcile_count.load(Ordering::Acquire);
        let lifecycle = rt.spawn_lifecycle_with_interval(
            Arc::clone(&store),
            Arc::clone(&admin),
            Arc::clone(&watcher) as Arc<dyn NetworkWatcher>,
            Duration::from_secs(3600),
            stop_rx,
        );
        let wait_reconciles = |at_least: u64| {
            let rt = Arc::clone(&rt);
            async move {
                let deadline = Instant::now() + Duration::from_secs(30);
                while rt.reconcile_count.load(Ordering::Acquire) < at_least {
                    assert!(Instant::now() < deadline, "生命週期應完成重核");
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                rt.wait_announcements_settled().await;
            }
        };
        wait_reconciles(before_start + 1).await;
        assert_eq!(rt.effective(&s1).reason_code, Some("local_network_denied"));
        advertiser.set_fail_always(None);
        let count_before_change = attempts.load(Ordering::SeqCst);
        watcher.emit(WatchEvent::NetworkChanged).await;
        wait_reconciles(before_start + 2).await;
        assert_eq!(
            attempts.load(Ordering::SeqCst),
            count_before_change,
            "暫停中網卡變化不重試"
        );
        assert_eq!(rt.effective(&s1).reason_code, Some("local_network_denied"));

        AdminRuntime::recheck(&rt).await;
        wait_reconciles(before_start + 3).await;
        let recovered = rt.effective(&s1);
        assert!(recovered.effective, "{:?}", recovered.reason_code);
        assert!(attempts.load(Ordering::SeqCst) > count_before_change);

        stop_tx.send(true).unwrap();
        timeout(Duration::from_secs(30), lifecycle)
            .await
            .expect("生命週期應在關閉訊號後結束")
            .unwrap();
    }

    /// 退避的倍增與上限、暫停的種類（純函式，用合成的時間）。
    #[test]
    fn retry_backoff_doubles_to_the_cap_and_pauses_for_permission_and_interface() {
        let t = Instant::now();
        let base = DEFAULT_BACKOFF_BASE;
        let mut backoff = RetryBackoff::default();
        let mut logged = Vec::new();
        for secs in [5, 10, 20, 40, 80, 160, 300, 300] {
            logged.push(backoff.record_failure(ERR_BROADCAST_UNAVAILABLE.1, t, base));
            assert_eq!(backoff.next_retry_at, Some(t + Duration::from_secs(secs)));
        }
        // 同一個原因只記一次日誌。
        assert_eq!(logged.iter().filter(|log| **log).count(), 1);
        assert!(backoff.should_skip_periodic(t + Duration::from_secs(299)));
        assert!(!backoff.should_skip_periodic(t + Duration::from_secs(300)));

        // 權限被拒：暫停，到多久以後都跳過；換了原因重新記日誌。
        assert!(backoff.record_failure(ERR_LOCAL_NETWORK_DENIED.1, t, base));
        assert!(backoff.paused_for_permission);
        assert!(backoff.should_skip_periodic(t + Duration::from_secs(86_400)));
        backoff.reset_all();
        assert!(!backoff.should_skip_periodic(t));

        // 介面消失：同樣暫停；成功之後全部清掉。
        backoff.record_failure(ERR_INTERFACE.1, t, base);
        assert!(backoff.paused_for_interface);
        assert!(backoff.should_skip_periodic(t + Duration::from_secs(86_400)));
        backoff.record_success();
        assert!(!backoff.should_skip_periodic(t));
        assert_eq!(backoff.consecutive_failures, 0);
    }

    /// 停用附近連接後關閉共用 daemon（釋放 5353 埠與執行緒）；再啟用時照常註冊。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn disabling_nearby_shuts_down_the_shared_daemon_and_reenabling_registers_again() {
        use crate::discovery::bonjour::{FakeAdvertiser, SystemInterfaceResolver};
        use crate::system::{NetworkAddr, PhysicalInterface};

        let _rebind_guard = rebind_test_lock().lock().await;
        let (range_lo, range_hi) = next_test_port_range();
        let (dir, store) = temp_store();
        let registry = Arc::new(GenerationRegistry::new());
        let limits = Arc::new(Limits::default());
        let router = build_test_router(TestLanApp {
            registry: Arc::clone(&registry),
            pairings: Arc::new(Mutex::new(HashMap::new())),
        });
        let iface = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x61, 0x62, 0x63, 0x64, 0x65],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                scope_id: 0,
            }],
        };
        let resolver = Arc::new(SystemInterfaceResolver::with_provider(
            [0x55u8; 32],
            move || vec![iface.clone()],
            false,
        ));
        let eth0_id = resolver.interfaces()[0].id.clone();
        let advertiser = Arc::new(FakeAdvertiser::new());
        let t0 = fixed_time(1_765_000_000);
        let rt = Arc::new(
            LanTlsRuntime::new(
                dir.path(),
                Arc::clone(&registry),
                Arc::clone(&limits),
                Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                Handle::current(),
            )
            .with_router(router)
            .with_ephemeral_provider(|| Some((32768, 60999)))
            .with_port_range(range_lo, range_hi)
            .with_clock(move || t0),
        );
        let admin = Arc::new(Admin::with_runtime(Arc::new(Arc::clone(&rt))));
        rt.bind_admin(&admin, Some(&store));
        let patch = |enabled: bool| NearbyPatch {
            enabled,
            interface_id: Some(eth0_id.clone()),
            instance_name: Some("Daemon-Node".into()),
            rotate_key: false,
            reselect_port: false,
        };

        let (_, on) = apply_via_b_flow(&store, &rt, &admin, 0, patch(true))
            .await
            .unwrap();
        rt.wait_announcements_settled().await;
        assert!(
            rt.effective(&store.guidance_settings().unwrap()).effective,
            "{:?}",
            on.reason_code
        );
        assert_eq!(advertiser.shutdown_calls(), 0);

        apply_via_b_flow(&store, &rt, &admin, 1, patch(false))
            .await
            .unwrap();
        rt.wait_announcements_settled().await;
        assert_eq!(advertiser.shutdown_calls(), 1, "停用後應關閉共用 daemon");
        // 停用狀態下的週期重核不再重複關閉。
        let _ = rt
            .reconcile_with_admin(&store, &admin, ReconcileTrigger::Periodic, t0)
            .await;
        rt.wait_announcements_settled().await;
        assert_eq!(advertiser.shutdown_calls(), 1);

        apply_via_b_flow(&store, &rt, &admin, 2, patch(true))
            .await
            .unwrap();
        rt.wait_announcements_settled().await;
        assert!(rt.effective(&store.guidance_settings().unwrap()).effective);

        rt.shutdown_and_wait().await;
    }

    /// 測試用：可隨時換掉網卡快照的附近連接執行器（回環位址、不綁實體網卡）。
    struct NetFixture {
        _dir: tempfile::TempDir,
        store: Arc<Store>,
        admin: Arc<Admin>,
        rt: Arc<LanTlsRuntime>,
        advertiser: Arc<crate::discovery::bonjour::FakeAdvertiser>,
        ifaces: Arc<Mutex<Vec<crate::system::PhysicalInterface>>>,
        eth0: crate::system::PhysicalInterface,
        eth0_id: String,
        t0: SystemTime,
    }

    impl NetFixture {
        fn new(hw: u8) -> Self {
            use crate::discovery::bonjour::{FakeAdvertiser, SystemInterfaceResolver};
            use crate::system::{NetworkAddr, PhysicalInterface};
            let (range_lo, range_hi) = next_test_port_range();
            let (dir, store) = temp_store();
            let registry = Arc::new(GenerationRegistry::new());
            let router = build_test_router(TestLanApp {
                registry: Arc::clone(&registry),
                pairings: Arc::new(Mutex::new(HashMap::new())),
            });
            let eth0 = PhysicalInterface {
                name: "eth0".into(),
                index: 2,
                hardware_id: vec![0x02, hw, 0x72, 0x73, 0x74, 0x75],
                addrs: vec![NetworkAddr {
                    ip: IpAddr::V4(Ipv4Addr::LOCALHOST),
                    scope_id: 0,
                }],
            };
            let ifaces = Arc::new(Mutex::new(vec![eth0.clone()]));
            let provided = Arc::clone(&ifaces);
            let resolver = Arc::new(SystemInterfaceResolver::with_provider(
                [hw; 32],
                move || provided.lock().unwrap().clone(),
                false,
            ));
            let eth0_id = resolver.interfaces()[0].id.clone();
            let advertiser = Arc::new(FakeAdvertiser::new());
            let t0 = fixed_time(1_765_000_000);
            let rt = Arc::new(
                LanTlsRuntime::new(
                    dir.path(),
                    Arc::clone(&registry),
                    Arc::new(Limits::default()),
                    Arc::clone(&resolver) as Arc<dyn InterfaceResolver>,
                    Arc::clone(&advertiser) as Arc<dyn Advertiser>,
                    Handle::current(),
                )
                .with_router(router)
                .with_backoff_base(Duration::from_secs(60))
                .with_ephemeral_provider(|| Some((32768, 60999)))
                .with_port_range(range_lo, range_hi)
                .with_clock(move || t0),
            );
            let admin = Arc::new(Admin::with_runtime(Arc::new(Arc::clone(&rt))));
            rt.bind_admin(&admin, Some(&store));
            Self {
                _dir: dir,
                store,
                admin,
                rt,
                advertiser,
                ifaces,
                eth0,
                eth0_id,
                t0,
            }
        }

        async fn enable(&self, name: &str) {
            let rev = self.store.guidance_settings().unwrap().revision;
            apply_via_b_flow(
                &self.store,
                &self.rt,
                &self.admin,
                rev,
                NearbyPatch {
                    enabled: true,
                    interface_id: Some(self.eth0_id.clone()),
                    instance_name: Some(name.into()),
                    rotate_key: false,
                    reselect_port: false,
                },
            )
            .await
            .unwrap();
            self.rt.wait_announcements_settled().await;
        }

        async fn run(&self, trigger: ReconcileTrigger) {
            let _ = self
                .rt
                .reconcile_with_admin(&self.store, &self.admin, trigger, self.t0)
                .await;
            self.rt.wait_announcements_settled().await;
        }

        /// 換掉網卡快照：`None` 是網卡不見（失去載波、Wi-Fi 關閉），`Some(addrs)` 是網卡在、位址是 `addrs`。
        /// 換址只用回環位址（127.0.0.1、::1）：macOS 的 lo0 預設只有 127.0.0.1，不能綁 127.0.0.2 這類位址
        /// （與同檔重疊換址測試一致）。
        fn set_eth0(&self, addrs: Option<&[IpAddr]>) {
            use crate::system::NetworkAddr;
            let mut list = self.ifaces.lock().unwrap();
            list.clear();
            if let Some(addrs) = addrs {
                let mut eth0 = self.eth0.clone();
                eth0.addrs = addrs
                    .iter()
                    .map(|ip| NetworkAddr {
                        ip: *ip,
                        scope_id: 0,
                    })
                    .collect();
                list.push(eth0);
            }
        }

        fn effective(&self) -> Effective {
            self.rt.effective(&self.store.guidance_settings().unwrap())
        }

        /// 監聽綁著的位址（排序後，跟列舉順序無關）。
        fn bound_ips(&self) -> Vec<IpAddr> {
            let mut ips: Vec<_> = self.rt.bound_addrs().iter().map(SocketAddr::ip).collect();
            ips.sort();
            ips.dedup();
            ips
        }
    }

    const V4: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);
    const V6: IpAddr = IpAddr::V6(Ipv6Addr::LOCALHOST);

    /// 「換到另一個位址」的回環組合：有 IPv6 回環時是 [127.0.0.1, ::1] 與 [::1]；沒有時只能測同一位址消失再出現。
    fn loopback_moves() -> Option<(Vec<IpAddr>, Vec<IpAddr>)> {
        ipv6_loopback_available().then(|| (vec![V4, V6], vec![V6]))
    }

    /// 網卡恢復後自動恢復：路由器重開或拔插網線（網卡消失再以同一位址出現）、Wi-Fi 關開換到新位址、
    /// 服務健康時換址，都在網卡變化時自動恢復；解析結果沒變的網卡變化不重試、不重置退避。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn interface_recovery_after_router_reboot_cable_and_wifi_resumes_automatically() {
        let _rebind_guard = rebind_test_lock().lock().await;
        let f = NetFixture::new(0x71);
        f.enable("Recover-Node").await;
        assert!(f.effective().effective);

        // 路由器重開或拔掉網線：網卡失去載波、從快照消失 → 不生效、介面暫停。
        f.set_eth0(None);
        f.run(ReconcileTrigger::NetworkChange).await;
        let lost = f.effective();
        assert!(!lost.effective);
        assert_eq!(lost.reason_code, Some("invalid_interface"));
        assert!(f.rt.bound_addrs().is_empty());
        // 網卡還沒回來：週期重核與結果沒變的網卡變化都不重試。
        let registered = f.advertiser.registrations().len();
        f.run(ReconcileTrigger::Periodic).await;
        f.run(ReconcileTrigger::NetworkChange).await;
        assert_eq!(f.advertiser.registrations().len(), registered);
        assert_eq!(f.effective().reason_code, Some("invalid_interface"));

        // 網卡以同一位址回來（路由器開好、網線插回）：網卡變化時自動恢復。
        f.set_eth0(Some(&[V4]));
        f.run(ReconcileTrigger::NetworkChange).await;
        assert!(f.effective().effective, "{:?}", f.effective().reason_code);
        assert_eq!(f.bound_ips(), vec![V4]);

        // Wi-Fi 關掉再打開、拿到新位址：一樣自動恢復，監聽換到新位址（沒有 IPv6 回環時以同一位址回來）。
        let moves = loopback_moves();
        f.set_eth0(None);
        f.run(ReconcileTrigger::NetworkChange).await;
        assert_eq!(f.effective().reason_code, Some("invalid_interface"));
        let wifi = moves.as_ref().map_or(vec![V4], |(wifi, _)| wifi.clone());
        f.set_eth0(Some(&wifi));
        f.run(ReconcileTrigger::NetworkChange).await;
        assert!(f.effective().effective, "{:?}", f.effective().reason_code);
        assert_eq!(f.bound_ips(), wifi);

        // 服務健康時換址（DHCP 換了位址）：照常換到新位址。
        if let Some((_, renewed)) = moves {
            f.set_eth0(Some(&renewed));
            f.run(ReconcileTrigger::NetworkChange).await;
            assert!(f.effective().effective);
            assert_eq!(f.bound_ips(), renewed);
        }

        f.rt.shutdown_and_wait().await;
    }

    /// 本地網路權限被拒：網卡變化（即使位址真的變了）也不自動重試，要使用者在系統設定允許後重新檢查。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn local_network_denied_is_not_retried_even_when_the_interface_changes() {
        use crate::discovery::bonjour::AnnounceError;
        let _rebind_guard = rebind_test_lock().lock().await;
        let f = NetFixture::new(0x72);
        f.enable("Denied-Node").await;
        f.advertiser
            .set_fail_always(Some(AnnounceError::permission_denied("EPERM")));
        f.run(ReconcileTrigger::Wake).await;
        assert_eq!(f.effective().reason_code, Some("local_network_denied"));
        let attempts = f.advertiser.registrations().len();
        // 權限暫停時不重核、不綁定，位址怎麼換都不會實際綁上。
        f.set_eth0(Some(&[V6]));
        f.run(ReconcileTrigger::NetworkChange).await;
        f.set_eth0(None);
        f.run(ReconcileTrigger::NetworkChange).await;
        f.set_eth0(Some(&[V4]));
        f.run(ReconcileTrigger::NetworkChange).await;
        assert_eq!(
            f.advertiser.registrations().len(),
            attempts,
            "權限暫停不得自動重試"
        );
        assert_eq!(f.effective().reason_code, Some("local_network_denied"));
        f.rt.shutdown_and_wait().await;
    }

    impl NetFixture {
        /// 每次公告都衝突，照 DNS-SD 慣例加後綴重試直到達上限暫停。
        async fn conflict_until_paused(&self) {
            // 假廣播器每次註冊成功都恢復健康：每一輪都重新標成衝突，模擬每個後綴名稱都已被占用。
            for _ in 0..(MAX_NAME_CONFLICT_RETRIES + 2) {
                self.advertiser.set_name_conflict(true);
                self.run(ReconcileTrigger::Periodic).await;
            }
            let paused = self.effective();
            assert!(!paused.effective);
            assert_eq!(paused.reason_code, Some("name_conflict"));
            assert!(self.rt.state.lock().unwrap().retry.paused_for_name_conflict);
            let names: Vec<_> = self
                .advertiser
                .registrations()
                .into_iter()
                .map(|a| a.instance_name)
                .collect();
            assert!(names.iter().any(|n| n.ends_with(" (2)")), "{names:?}");
        }
    }

    /// 名稱衝突達上限暫停期間換址：監聽換到新位址，公告維持暫停（不註冊、不改報其他原因）。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn name_conflict_pause_keeps_moving_the_listener_without_announcing() {
        let _rebind_guard = rebind_test_lock().lock().await;
        let f = NetFixture::new(0x73);
        f.enable("Conflict-Node").await;
        f.conflict_until_paused().await;
        let registered = f.advertiser.registrations().len();
        let generation = f.rt.active_listener_generation();
        match loopback_moves() {
            // 換到新位址：監聽跟著換。
            Some((moved, _)) => {
                f.set_eth0(Some(&moved));
                f.run(ReconcileTrigger::NetworkChange).await;
                assert_eq!(f.bound_ips(), moved);
            }
            // 沒有 IPv6 回環：網卡消失再以同一位址回來，監聽重新建立。
            None => {
                f.set_eth0(None);
                f.run(ReconcileTrigger::NetworkChange).await;
                f.set_eth0(Some(&[V4]));
                f.run(ReconcileTrigger::NetworkChange).await;
                assert_eq!(f.bound_ips(), vec![V4]);
            }
        }
        assert_ne!(f.rt.active_listener_generation(), generation);
        assert_eq!(f.advertiser.registrations().len(), registered);
        assert_eq!(f.effective().reason_code, Some("name_conflict"));
        f.rt.shutdown_and_wait().await;
    }

    /// 名稱衝突達上限後按「重新检查」：後綴計數歸零、以設定的名稱重新公告（避免後綴計數未歸零而立即再次進入暫停）。生命週期啟動時的重核照樣暫停，只有重新检查才重新公告。
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn recheck_after_name_conflict_pause_announces_the_original_name_again() {
        use crate::discovery::bonjour::{FakeNetworkWatcher, NetworkWatcher};
        let _rebind_guard = rebind_test_lock().lock().await;
        let f = NetFixture::new(0x74);
        f.enable("Conflict-Node").await;
        f.conflict_until_paused().await;

        let watcher = Arc::new(FakeNetworkWatcher::new());
        let (stop_tx, stop_rx) = watch::channel(false);
        let started = f.rt.reconcile_count.load(Ordering::Acquire);
        let lifecycle = f.rt.spawn_lifecycle_with_interval(
            Arc::clone(&f.store),
            Arc::clone(&f.admin),
            Arc::clone(&watcher) as Arc<dyn NetworkWatcher>,
            Duration::from_secs(3600),
            stop_rx,
        );
        let deadline = Instant::now() + Duration::from_secs(30);
        while f.rt.reconcile_count.load(Ordering::Acquire) == started {
            assert!(Instant::now() < deadline, "啟動時的重核應完成");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        f.rt.wait_announcements_settled().await;
        let registered = f.advertiser.registrations().len();
        assert_eq!(f.effective().reason_code, Some("name_conflict"));

        // 使用者把撞名的另一台改名，按「重新检查」。
        f.advertiser.set_name_conflict(false);
        AdminRuntime::recheck(&f.rt).await;
        let deadline = Instant::now() + Duration::from_secs(30);
        while f.rt.recheck_done.load(Ordering::Acquire) == 0 {
            assert!(Instant::now() < deadline, "重新检查應完成");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        f.rt.wait_announcements_settled().await;
        assert!(
            f.advertiser.registrations().len() > registered,
            "重新检查應重新公告"
        );
        let last = f.advertiser.registrations().pop().unwrap();
        assert_eq!(last.instance_name, "Conflict-Node");
        assert!(f.effective().effective, "{:?}", f.effective().reason_code);

        stop_tx.send(true).unwrap();
        timeout(Duration::from_secs(30), lifecycle)
            .await
            .expect("生命週期應在關閉訊號後結束")
            .unwrap();
    }
}
