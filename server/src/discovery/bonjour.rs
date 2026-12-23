//! 附近連線的 DNS-SD 公告（`_tap-code._tcp.local.`）、私有加鹽網卡識別與電源／介面事件監聽。
//!
//! 職責邊界：
//! - 透過可注入的 `Advertiser` 抽象隔離 `mdns-sd::ServiceDaemon`，確保正式環境僅在選定介面收發、
//!   主機與服務記錄 TTL 均不逾 120 秒、不啟用全介面自動補 IP，停用或失敗時立即送出 goodbye 並回收執行緒。
//! - 以跨重啟保存於 `connection-guidance/interface-salt`（0600）的隨機 salt 對長度分隔的介面名稱與
//!   硬體識別計算 HMAC-SHA256 作為 `interfaceId`；絕不對外公布 MAC，名稱或硬體身分改變須重新選擇。
//! - 透過可注入的 `NetworkWatcher` 匯聚 Linux netlink／`CLOCK_BOOTTIME` 差值或 macOS 週期重核與
//!   `mach_continuous_time` 差值事件，供 `LanTlsRuntime` 處理喚醒（先廢止舊世代再恢復）與換卡／改址。

use crate::{
    discovery::{
        admin::Interface,
        lan::{BindAddr, InterfaceResolver, ResolvedInterface},
        tls::TlsKeyStore,
    },
    system::{self, PhysicalInterface},
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use hmac::{Hmac, Mac};
use mdns_sd::{DaemonEvent, DaemonStatus, IfKind, ServiceDaemon, ServiceInfo};
use sha2::Sha256;
#[cfg(test)]
use std::time::Instant;
use std::{
    net::{IpAddr, SocketAddr},
    sync::{
        atomic::{AtomicU8, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::sync::{mpsc, watch};

/// DNS-SD 服務類型。
pub const SERVICE_TYPE: &str = "_tap-code._tcp.local.";
/// 主機（SRV/A/AAAA）與服務（PTR/TXT）記錄 TTL 上限（秒，不逾 120 秒）。
pub const MAX_RECORD_TTL_SECS: u32 = 120;
/// 預設 TTL（秒）。
pub const DEFAULT_RECORD_TTL_SECS: u32 = 120;
/// 廣播權限被拒（如 macOS 本地網路隱私權限）時的簡體提示文案。
pub const LOCAL_NETWORK_PERMISSION_MSG: &str = "执行内核无法访问本地网络，请检查系统的本地网络权限";
/// 原 Core 監聽涵蓋實體 LAN 介面時的簡體提醒文案。
pub const CORE_EXPOSED_ON_LAN_WARNING: &str =
    "原有地址可能已提供完整接口。附近连接的限制仅适用于新入口";
/// 休眠時鐘差值躍升門檻：超過此增量視為系統經歷休眠喚醒。
const WAKE_DELTA_JUMP_THRESHOLD: Duration = Duration::from_secs(2);
/// 電源／介面狀態週期重核間隔（macOS 啟用時每 5 秒重核；Linux 亦共用此喚醒輪詢間隔）。
pub const DEFAULT_RECHECK_INTERVAL: Duration = Duration::from_secs(5);
/// 等待 `mdns-sd` 狀態回報的有界逾時。
const MDNS_STATUS_TIMEOUT: Duration = Duration::from_secs(2);
/// 撤銷公告時等待送出 goodbye 與回收執行緒的有界逾時。
const MDNS_UNREGISTER_TIMEOUT: Duration = Duration::from_millis(500);
const MDNS_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(1);

type HmacSha256 = Hmac<Sha256>;

/// 單次 DNS-SD 公告的完整參數（只含選定介面與其具體單播 IP，不帶任何敏感資訊）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Announcement {
    pub interface_name: String,
    pub interface_index: u32,
    pub instance_name: String,
    /// 專用 `.local` 主機名（例如 `tap-code-a1b2c3d4e5f6.local`，不含尾端句點亦可）。
    pub service_host: String,
    pub addrs: Vec<IpAddr>,
    pub port: u16,
    pub host_ttl: u32,
    pub other_ttl: u32,
    pub txt: Vec<(String, String)>,
}

impl Announcement {
    /// 建構標準公告內容（TXT 固定為 `v=1`、`tls=1`，TTL 均封頂於 120 秒）。
    pub fn standard(
        interface_name: String,
        interface_index: u32,
        instance_name: String,
        service_host: String,
        addrs: Vec<IpAddr>,
        port: u16,
    ) -> Self {
        Self {
            interface_name,
            interface_index,
            instance_name,
            service_host,
            addrs,
            port,
            host_ttl: DEFAULT_RECORD_TTL_SECS,
            other_ttl: DEFAULT_RECORD_TTL_SECS,
            txt: vec![
                ("v".to_string(), "1".to_string()),
                ("tls".to_string(), "1".to_string()),
            ],
        }
    }

    /// 回傳合規的 DNS FQDN 主機名（確保以 `.` 結尾）。
    pub fn fqdn_host(&self) -> String {
        let trimmed = self.service_host.trim().trim_end_matches('.');
        format!("{trimmed}.")
    }

    /// 驗證公告參數合法（非空介面、非空位址、TTL 不逾 120 秒、TXT 僅含預期欄位）。
    pub fn validate(&self) -> Result<(), AnnounceError> {
        if self.interface_name.trim().is_empty() {
            return Err(AnnounceError::other("缺少目标局域网接口名称"));
        }
        if self.instance_name.trim().is_empty() || self.instance_name.len() > 63 {
            return Err(AnnounceError::other("附近服务实例名称无效"));
        }
        if self.addrs.is_empty() || self.addrs.iter().any(IpAddr::is_unspecified) {
            return Err(AnnounceError::other("附近服务缺少可用的单播地址"));
        }
        if self.port < 1024 {
            return Err(AnnounceError::other("附近服务端口无效"));
        }
        if self.host_ttl == 0
            || self.host_ttl > MAX_RECORD_TTL_SECS
            || self.other_ttl == 0
            || self.other_ttl > MAX_RECORD_TTL_SECS
        {
            return Err(AnnounceError::other("DNS-SD 记录 TTL 超出允许上限"));
        }
        let txt_valid = self.txt.len() == 2
            && self.txt.iter().any(|(k, v)| k == "v" && v == "1")
            && self.txt.iter().any(|(k, v)| k == "tls" && v == "1");
        if !txt_valid {
            return Err(AnnounceError::other("DNS-SD TXT 记录不符合规范"));
        }
        Ok(())
    }
}

/// 依 DNS-SD 慣例在名稱衝突時為實例名稱附加後綴（例如 `Tap-Code-7QX4 (2)`），同時確保 UTF-8 長度不逾 63 位元組。
pub fn suffixed_instance_name(base: &str, attempt: u32) -> String {
    let trimmed = base.trim();
    if attempt == 0 {
        return trimmed.to_string();
    }
    let suffix = format!(" ({})", attempt.saturating_add(1));
    let max_base = 63usize.saturating_sub(suffix.len());
    let mut end = 0usize;
    for (idx, ch) in trimmed.char_indices() {
        let next = idx + ch.len_utf8();
        if next > max_base {
            break;
        }
        end = next;
    }
    let prefix = trimmed[..end].trim_end();
    format!("{prefix}{suffix}")
}

/// 產生不含人名、專案或版本的穩定預設實例名（`Tap-Code-<6位短碼>`）。
pub fn default_instance_name(service_host: &str) -> String {
    let suffix = service_host
        .strip_prefix("tap-code-")
        .and_then(|s| s.strip_suffix(".local"))
        .unwrap_or("nearby");
    let short: String = suffix
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(6)
        .collect();
    if short.is_empty() {
        "Tap-Code-nearby".to_string()
    } else {
        format!("Tap-Code-{short}")
    }
}

/// DNS-SD 公告失敗細節。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnnounceError {
    /// 是否屬系統本地網路權限拒絕（如 macOS TN3179 拒絕或 EPERM／EACCES）。
    pub permission_denied: bool,
    /// 是否屬局域網實例名稱衝突。
    pub name_conflict: bool,
    pub detail: String,
}

impl AnnounceError {
    pub fn permission_denied(detail: impl Into<String>) -> Self {
        Self {
            permission_denied: true,
            name_conflict: false,
            detail: detail.into(),
        }
    }

    pub fn name_conflict(detail: impl Into<String>) -> Self {
        Self {
            permission_denied: false,
            name_conflict: true,
            detail: detail.into(),
        }
    }

    pub fn other(detail: impl Into<String>) -> Self {
        Self {
            permission_denied: false,
            name_conflict: false,
            detail: detail.into(),
        }
    }

    /// 對應回傳給設定頁的簡體說明文案。
    pub fn user_message(&self) -> &'static str {
        if self.permission_denied {
            LOCAL_NETWORK_PERMISSION_MSG
        } else if self.name_conflict {
            "名称与局域网中的其他服务冲突"
        } else {
            "当前网络无法发布附近服务"
        }
    }
}

/// 運行中公告的健康狀態。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnnouncementHealth {
    Healthy,
    /// 局域網名稱衝突（應依 DNS-SD 慣例加後綴重試公告，不重建 TLS 監聽）。
    NameConflict,
    /// 介面或廣播異常（只重試公告，不重建 TLS 監聽）。
    Unhealthy,
}

const HEALTH_OK: u8 = 0;
const HEALTH_UNHEALTHY: u8 = 1;
const HEALTH_NAME_CONFLICT: u8 = 2;

fn decode_health(raw: u8) -> AnnouncementHealth {
    match raw {
        HEALTH_OK => AnnouncementHealth::Healthy,
        HEALTH_NAME_CONFLICT => AnnouncementHealth::NameConflict,
        _ => AnnouncementHealth::Unhealthy,
    }
}

/// 正在運行中的單次公告控制權；撤銷或丟棄時必須送出 goodbye 並回收資源。
pub trait ActiveAnnouncement: Send + Sync {
    /// 查詢運行期公告的健康分類（健康、名稱衝突或異常）。
    fn health(&self) -> AnnouncementHealth {
        AnnouncementHealth::Healthy
    }
    /// 查詢運行期公告是否仍健康（例如未遭遇名稱衝突或介面中斷）。
    fn is_healthy(&self) -> bool {
        self.health() == AnnouncementHealth::Healthy
    }
    /// 顯式撤銷公告、送出 goodbye 並回收資源。
    fn withdraw(self: Box<Self>);
}

/// 可注入的 DNS-SD 廣播器抽象（正式為 `MdnsSdAdvertiser`，測試可注入假廣播器）。
pub trait Advertiser: Send + Sync {
    fn register(
        &self,
        announcement: &Announcement,
    ) -> Result<Box<dyn ActiveAnnouncement>, AnnounceError>;
    /// Core 正常退出時關閉共用長駐 daemon（若有）。
    fn shutdown(&self) {}
}

/// 空廣播器：供不需真實多播的隔離單元測試使用。
#[derive(Default)]
pub struct NoopAdvertiser;

struct NoopActive;
impl ActiveAnnouncement for NoopActive {
    fn withdraw(self: Box<Self>) {}
}

impl Advertiser for NoopAdvertiser {
    fn register(
        &self,
        announcement: &Announcement,
    ) -> Result<Box<dyn ActiveAnnouncement>, AnnounceError> {
        announcement.validate()?;
        Ok(Box::new(NoopActive))
    }
}

// ---------------------------------------------------------------------------
// 正式 DNS-SD 廣播器：封裝 `mdns-sd::ServiceDaemon`（Linux / macOS 共用）
// ---------------------------------------------------------------------------

/// 基於 `mdns-sd` 0.22 的單介面 DNS-SD 廣播器（全 Core 共用單一長駐 `ServiceDaemon`）：
/// - 整個 Core 只建立一個長駐 daemon 並重用，避免每次註冊與重試反覆建立、在各網卡加入退出多播；
/// - 只在新建 daemon 或換介面時才 `disable_interface(IfKind::All)` 再只啟用選定介面（避免每次註冊都讓選定網卡重新退出並加入多播、導致介面選擇清單持續成長）；每次註冊仍以 `status()` 確認
///   `enabled_intfs()` 不含任何其他網卡且已加入多播群組；
/// - 絕不呼叫 `enable_addr_auto()`，並透過 `ServiceInfo::set_interfaces` 雙重鎖定單介面；
/// - 明確將 host TTL 與 PTR/TXT TTL 設為 `<= 120` 秒；
/// - 撤銷公告時只呼叫 `unregister` 送出 goodbye（不銷毀共用 daemon）；停用附近連接、Core 退出呼叫 `shutdown`
///   （或 `Drop` 兜底）時才關閉並回收 `mDNS_daemon` 執行緒、釋放 5353 埠；再啟用時重建。
#[derive(Default)]
pub struct MdnsSdAdvertiser {
    daemon: Mutex<Option<Arc<ServiceDaemon>>>,
    /// 目前這個 daemon 已選定的介面名稱；換 daemon（新建、重建、關閉）時清掉。
    selected: Mutex<Option<String>>,
}

impl MdnsSdAdvertiser {
    pub fn new() -> Self {
        Self::default()
    }

    fn ensure_daemon(&self) -> Result<Arc<ServiceDaemon>, AnnounceError> {
        let mut guard = self.daemon.lock().unwrap();
        if let Some(existing) = guard.as_ref() {
            return Ok(Arc::clone(existing));
        }
        let created = ServiceDaemon::new().map_err(mdns_error_to_announce)?;
        let arc = Arc::new(created);
        *guard = Some(Arc::clone(&arc));
        *self.selected.lock().unwrap() = None;
        Ok(arc)
    }

    fn reset_daemon(&self, stale: &Arc<ServiceDaemon>) {
        let mut guard = self.daemon.lock().unwrap();
        if guard.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, stale)) {
            *self.selected.lock().unwrap() = None;
            if let Some(old) = guard.take() {
                drop(guard);
                if let Ok(rx) = old.shutdown() {
                    let _ = rx.recv_timeout(MDNS_SHUTDOWN_TIMEOUT);
                }
            }
        }
    }
}

impl Drop for MdnsSdAdvertiser {
    fn drop(&mut self) {
        self.shutdown();
    }
}

struct MdnsSdActive {
    daemon: Option<Arc<ServiceDaemon>>,
    fullname: String,
    health: Arc<AtomicU8>,
}

impl MdnsSdActive {
    fn teardown(&mut self) {
        self.health.store(HEALTH_UNHEALTHY, Ordering::Release);
        let Some(daemon) = self.daemon.take() else {
            return;
        };
        if let Ok(rx) = daemon.unregister(&self.fullname) {
            let _ = rx.recv_timeout(MDNS_UNREGISTER_TIMEOUT);
        }
    }
}

impl Drop for MdnsSdActive {
    fn drop(&mut self) {
        self.teardown();
    }
}

impl ActiveAnnouncement for MdnsSdActive {
    fn health(&self) -> AnnouncementHealth {
        decode_health(self.health.load(Ordering::Acquire))
    }

    fn withdraw(mut self: Box<Self>) {
        self.teardown();
    }
}

/// 只有 macOS 有「本地網路」權限（TN3179：被拒時多播送出回 EHOSTUNREACH，綁定回 EPERM／EACCES）。Linux 沒有這種
/// 權限，EHOSTUNREACH、EPERM 是路由或防火牆的問題，判成 `broadcast_unavailable` 照常退避，不顯示權限提示、不停止
/// 自動重試。
#[cfg(target_os = "macos")]
fn is_permission_errno(code: i32) -> bool {
    code == libc::EPERM || code == libc::EACCES || code == libc::EHOSTUNREACH
}

#[cfg(not(target_os = "macos"))]
fn is_permission_errno(_code: i32) -> bool {
    false
}

/// 精確從錯誤文字擷取所有 `os error <完整整數>` 的系統錯誤碼（避免子字串 `"os error 1"` 誤中 11、101、113）。
fn extract_os_error_codes(message: &str) -> Vec<i32> {
    let lower = message.to_ascii_lowercase();
    let needle = "os error ";
    let mut out = Vec::new();
    let mut rest = lower.as_str();
    while let Some(pos) = rest.find(needle) {
        let after = &rest[pos + needle.len()..];
        let digits_len = after.bytes().take_while(|b| b.is_ascii_digit()).count();
        if digits_len > 0 {
            if let Ok(code) = after[..digits_len].parse::<i32>() {
                out.push(code);
            }
        }
        rest = &after[digits_len..];
    }
    out
}

fn is_permission_denied_io(err: &std::io::Error) -> bool {
    if cfg!(target_os = "macos") && err.kind() == std::io::ErrorKind::PermissionDenied {
        return true;
    }
    err.raw_os_error().is_some_and(is_permission_errno)
}

fn looks_like_permission_denied(message: &str) -> bool {
    let codes = extract_os_error_codes(message);
    if !codes.is_empty() {
        return codes.into_iter().any(is_permission_errno);
    }
    if !cfg!(target_os = "macos") {
        return false;
    }
    let lower = message.to_ascii_lowercase();
    lower.contains("permission denied")
        || lower.contains("operation not permitted")
        || lower.contains("no route to host")
}

fn mdns_error_to_announce(err: mdns_sd::Error) -> AnnounceError {
    let text = err.to_string();
    let mut source_perm = None;
    let mut cur: Option<&(dyn std::error::Error + 'static)> = std::error::Error::source(&err);
    while let Some(src) = cur {
        if let Some(io_err) = src.downcast_ref::<std::io::Error>() {
            source_perm = Some(is_permission_denied_io(io_err));
            break;
        }
        cur = src.source();
    }
    let perm = source_perm.unwrap_or_else(|| looks_like_permission_denied(&text));
    if perm {
        AnnounceError::permission_denied(text)
    } else {
        AnnounceError::other(text)
    }
}

impl Advertiser for MdnsSdAdvertiser {
    fn shutdown(&self) {
        let taken = self.daemon.lock().unwrap().take();
        *self.selected.lock().unwrap() = None;
        if let Some(daemon) = taken {
            if let Ok(rx) = daemon.shutdown() {
                let _ = rx.recv_timeout(MDNS_SHUTDOWN_TIMEOUT);
            }
        }
    }

    fn register(
        &self,
        announcement: &Announcement,
    ) -> Result<Box<dyn ActiveAnnouncement>, AnnounceError> {
        announcement.validate()?;

        let mut daemon = self.ensure_daemon()?;

        // 1. 停用全部介面、只啟用選定單一介面，確保絕不向其他網卡發送服務公告或回應。只在這個 daemon 還沒選、或換了
        //    介面時做：每做一次選定網卡就退出再加入多播，mdns-sd 也會多記兩筆選擇。
        let select_intf = |d: &ServiceDaemon| {
            d.disable_interface(IfKind::All).and_then(|()| {
                d.enable_interface(IfKind::Name(announcement.interface_name.clone()))
            })
        };
        let already =
            self.selected.lock().unwrap().as_deref() == Some(announcement.interface_name.as_str());
        if !already {
            if let Err(err) = select_intf(&daemon) {
                // 若共用 daemon 已異常關閉，重建一次再試。
                self.reset_daemon(&daemon);
                daemon = self.ensure_daemon()?;
                if let Err(err2) = select_intf(&daemon) {
                    return Err(mdns_error_to_announce(err2));
                }
                let _ = err;
            }
            *self.selected.lock().unwrap() = Some(announcement.interface_name.clone());
        }

        // 2. 透過 `status()` 同步確認 daemon 已處理介面篩選：只剩選定介面且成功加入多播群組。
        let status = daemon
            .status()
            .and_then(|rx| {
                rx.recv_timeout(MDNS_STATUS_TIMEOUT)
                    .map_err(|e| mdns_sd::Error::Msg(e.to_string()))
            })
            .map_err(mdns_error_to_announce);

        let running = match status {
            Ok(DaemonStatus::Running(state)) => state,
            Ok(DaemonStatus::Shutdown) => {
                self.reset_daemon(&daemon);
                return Err(AnnounceError::other("mDNS 守护线程已提前退出"));
            }
            Ok(_) => {
                return Err(AnnounceError::other("mDNS 守护线程状态异常"));
            }
            Err(err) => {
                return Err(err);
            }
        };

        let enabled = running.enabled_intfs();
        if enabled.is_empty()
            || enabled
                .iter()
                .any(|intf| intf.name() != announcement.interface_name)
        {
            // 下一次註冊重新選定介面。
            *self.selected.lock().unwrap() = None;
            return Err(AnnounceError::other("mDNS 无法将广播严格限制在所选接口"));
        }

        let want_v4 = announcement.addrs.iter().any(IpAddr::is_ipv4);
        let want_v6 = announcement.addrs.iter().any(IpAddr::is_ipv6);
        let joined_ok = enabled.iter().any(|intf| {
            let v4_ok = want_v4 && intf.ipv4().is_some_and(|m| m.is_joined());
            let v6_ok = want_v6 && intf.ipv6().is_some_and(|m| m.is_joined());
            v4_ok || v6_ok
        });
        if !joined_ok {
            let mut perm_denied = false;
            let mut details = Vec::new();
            for sock_err in [
                running.ipv4_socket().bind_error(),
                running.ipv6_socket().bind_error(),
            ]
            .into_iter()
            .flatten()
            {
                perm_denied |= looks_like_permission_denied(sock_err);
                details.push(sock_err.to_string());
            }
            for intf in enabled {
                for join_err in [
                    intf.ipv4().and_then(|m| m.join_error()),
                    intf.ipv6().and_then(|m| m.join_error()),
                ]
                .into_iter()
                .flatten()
                {
                    perm_denied |= looks_like_permission_denied(join_err);
                    details.push(join_err.to_string());
                }
            }
            let msg = if details.is_empty() {
                "所选接口未能加入 mDNS 多播组".to_string()
            } else {
                details.join("; ")
            };
            return Err(if perm_denied {
                AnnounceError::permission_denied(msg)
            } else {
                AnnounceError::other(msg)
            });
        }

        // 3. 建構 ServiceInfo：顯式指定選定介面之 IP，不啟用 enable_addr_auto，雙重限制單介面，並限制 TTL <= 120s。
        let txt_refs: Vec<(&str, &str)> = announcement
            .txt
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect();
        let fqdn_host = announcement.fqdn_host();
        let mut info = ServiceInfo::new(
            SERVICE_TYPE,
            &announcement.instance_name,
            &fqdn_host,
            announcement.addrs.as_slice(),
            announcement.port,
            txt_refs.as_slice(),
        )
        .map_err(mdns_error_to_announce)?;
        info.set_interfaces(vec![IfKind::Name(announcement.interface_name.clone())]);
        let host_ttl = announcement.host_ttl.min(MAX_RECORD_TTL_SECS);
        let other_ttl = announcement.other_ttl.min(MAX_RECORD_TTL_SECS);
        info.set_host_ttl(host_ttl)
            .and_then(|()| info.set_other_ttl(other_ttl))
            .map_err(mdns_error_to_announce)?;
        let fullname = info.get_fullname().to_string();

        // 4. 訂閱 daemon 事件以偵測名稱衝突或運行期介面故障（區分 NameConflict 與 Unhealthy）。
        let health = Arc::new(AtomicU8::new(HEALTH_OK));
        if let Ok(monitor_rx) = daemon.monitor() {
            let health_flag = Arc::clone(&health);
            let target_if = announcement.interface_name.clone();
            let watched_fullname = fullname.clone();
            let _ = std::thread::Builder::new()
                .name("tap-mdns-monitor".to_string())
                .spawn(move || {
                    while let Ok(event) = monitor_rx.recv() {
                        // 本次公告已撤銷或被替換，停止監聽避免累積舊執行緒。
                        if health_flag.load(Ordering::Acquire) != HEALTH_OK {
                            break;
                        }
                        match event {
                            DaemonEvent::NameChange(ref changed) => {
                                crate::log_warn!(
                                    "附近连接 DNS-SD 检测到名称冲突（{watched_fullname} -> {changed:?}）"
                                );
                                health_flag.store(HEALTH_NAME_CONFLICT, Ordering::Release);
                                break;
                            }
                            DaemonEvent::Error(_) => {
                                crate::log_warn!("附近连接 DNS-SD 公告运行异常：{event:?}");
                                health_flag.store(HEALTH_UNHEALTHY, Ordering::Release);
                                break;
                            }
                            DaemonEvent::IpDel(_) => {
                                crate::log_warn!(
                                    "附近连接 DNS-SD 监测到接口 {target_if} 地址移除，标记仅重试公告"
                                );
                                health_flag.store(HEALTH_UNHEALTHY, Ordering::Release);
                                break;
                            }
                            _ => {}
                        }
                    }
                });
        }

        if let Err(err) = daemon.register(info) {
            health.store(HEALTH_UNHEALTHY, Ordering::Release);
            return Err(mdns_error_to_announce(err));
        }

        Ok(Box::new(MdnsSdActive {
            daemon: Some(daemon),
            fullname,
            health,
        }))
    }
}

// ---------------------------------------------------------------------------
// 私有加鹽網卡識別（interfaceId）與實體 LAN 介面解析器
// ---------------------------------------------------------------------------

/// 以私有隨機 salt 對長度分隔的介面名與硬體識別計算 HMAC-SHA256，產生穩定且不洩漏 MAC 的 `interfaceId`。
/// 名稱或硬體識別任一變更皆產生全新 ID（換卡須由使用者重新選擇）。
pub fn compute_interface_id(salt: &[u8; 32], name: &str, hardware_id: &[u8]) -> String {
    let mut mac = HmacSha256::new_from_slice(salt).expect("HMAC-SHA256 accepts any key length");
    mac.update(&(name.len() as u32).to_be_bytes());
    mac.update(name.as_bytes());
    mac.update(&(hardware_id.len() as u32).to_be_bytes());
    mac.update(hardware_id);
    let digest = mac.finalize().into_bytes();
    URL_SAFE_NO_PAD.encode(digest)
}

/// 產生面向設定頁的友善介面標籤（只含介面名與代表 IP，絕不暴露 MAC）。
fn format_interface_label(iface: &PhysicalInterface) -> String {
    let primary_ip = iface
        .addrs
        .iter()
        .find(|a| a.ip.is_ipv4())
        .or_else(|| iface.addrs.first())
        .map(|a| a.ip.to_string());
    match primary_ip {
        Some(ip) => format!("{} ({})", iface.name, ip),
        None => iface.name.clone(),
    }
}

/// 依啟用中的實體 LAN 介面集合判定原 Core 監聽是否涵蓋實體 LAN：
/// 只綁回環或 Docker bridge（不在實體 LAN 集合內）不提示，依介面型別而非硬編 IP 判定。
pub fn compute_core_lan_warnings(
    core_listening: &[SocketAddr],
    physical_interfaces: &[PhysicalInterface],
) -> Vec<String> {
    if physical_interfaces.is_empty() || core_listening.is_empty() {
        return Vec::new();
    }
    let exposed = core_listening.iter().any(|addr| {
        let ip = addr.ip();
        if ip.is_unspecified() {
            // 萬用位址涵蓋所有啟用中的實體 LAN 介面。
            return true;
        }
        physical_interfaces
            .iter()
            .any(|iface| iface.addrs.iter().any(|a| a.ip == ip))
    });
    if exposed {
        vec![CORE_EXPOSED_ON_LAN_WARNING.to_string()]
    } else {
        Vec::new()
    }
}

/// 正式系統網卡解析器（亦可注入假介面列舉函式供測試模擬多卡、換卡與 Docker bridge）。
pub struct SystemInterfaceResolver {
    salt: [u8; 32],
    list_fn: Arc<dyn Fn() -> Vec<PhysicalInterface> + Send + Sync>,
    enforce_device_bind: bool,
}

impl SystemInterfaceResolver {
    /// 從資料目錄載入或建立跨重啟保存的 `interface-salt`（0600），接上真實平台枚舉。
    pub fn open(keys: &TlsKeyStore) -> anyhow::Result<Self> {
        let salt = keys.load_or_create_interface_salt()?;
        Ok(Self {
            salt,
            list_fn: Arc::new(system::physical_lan_interfaces),
            enforce_device_bind: true,
        })
    }

    /// 供測試注入自訂 salt 與假介面清單（可控制是否強制呼叫 `SO_BINDTODEVICE`/`IP_BOUND_IF`）。
    pub fn with_provider(
        salt: [u8; 32],
        list_fn: impl Fn() -> Vec<PhysicalInterface> + Send + Sync + 'static,
        enforce_device_bind: bool,
    ) -> Self {
        Self {
            salt,
            list_fn: Arc::new(list_fn),
            enforce_device_bind,
        }
    }

    pub fn interface_id_for(&self, iface: &PhysicalInterface) -> String {
        compute_interface_id(&self.salt, &iface.name, &iface.hardware_id)
    }

    fn snapshot(&self) -> Vec<PhysicalInterface> {
        (self.list_fn)()
    }
}

impl InterfaceResolver for SystemInterfaceResolver {
    fn interfaces(&self) -> Vec<Interface> {
        self.snapshot()
            .into_iter()
            .map(|iface| Interface {
                id: self.interface_id_for(&iface),
                label: format_interface_label(&iface),
            })
            .collect()
    }

    fn resolve_target(&self, interface_id: &str) -> Option<ResolvedInterface> {
        let found = self
            .snapshot()
            .into_iter()
            .find(|iface| self.interface_id_for(iface) == interface_id)?;
        let addrs: Vec<BindAddr> = found
            .addrs
            .into_iter()
            .map(|a| BindAddr {
                ip: a.ip,
                scope_id: a.scope_id,
            })
            .collect();
        if addrs.is_empty() {
            return None;
        }
        Some(ResolvedInterface {
            name: found.name,
            index: found.index,
            addrs,
            enforce_device_bind: self.enforce_device_bind,
        })
    }

    fn warnings(&self, core: &[SocketAddr]) -> Vec<String> {
        compute_core_lan_warnings(core, &self.snapshot())
    }
}

// ---------------------------------------------------------------------------
// 可注入電源喚醒與介面變更監聽器（Linux netlink + BOOTTIME；macOS 5s 重核 + mach）
// ---------------------------------------------------------------------------

/// 背景網路／電源監聽器送出的事件。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WatchEvent {
    /// 系統自休眠喚醒：須先廢止舊世代再恢復服務。
    Wake,
    /// 網卡上下線或位址集合變更：須重新枚舉核對介面與位址。
    NetworkChanged,
}

/// 可注入的網路與喚醒事件來源（正式用 `SystemNetworkWatcher`，測試可注入假 watcher）。
pub trait NetworkWatcher: Send + Sync {
    fn start(&self, stop: watch::Receiver<bool>) -> mpsc::Receiver<WatchEvent>;
}

/// 追蹤休眠時鐘差值（`BOOTTIME - MONOTONIC` 或 `mach_continuous - mach_absolute`）的純偵測器。
#[derive(Debug)]
pub struct WakeClockDetector {
    last_delta: Option<Duration>,
    threshold: Duration,
}

impl WakeClockDetector {
    pub fn new(initial: Option<Duration>) -> Self {
        Self {
            last_delta: initial,
            threshold: WAKE_DELTA_JUMP_THRESHOLD,
        }
    }

    /// 餵入最新差值；若相較前次增加超過閾值則判定發生休眠喚醒。
    pub fn observe(&mut self, current: Option<Duration>) -> bool {
        let Some(curr) = current else {
            return false;
        };
        let woke = self
            .last_delta
            .is_some_and(|prev| curr.saturating_sub(prev) >= self.threshold);
        self.last_delta = Some(curr);
        woke
    }
}

/// 正式跨平台網路／喚醒監聽器：
/// - Linux：非阻塞 `NETLINK_ROUTE` 訂閱 link／addr 事件（零輪詢）＋ 定期檢查 `CLOCK_BOOTTIME - CLOCK_MONOTONIC`；
/// - macOS：每 5 秒重核 `physical_lan_interfaces()` 快照與 `mach_continuous_time - mach_absolute_time` 差值。
pub struct SystemNetworkWatcher {
    interval: Duration,
}

impl Default for SystemNetworkWatcher {
    fn default() -> Self {
        Self::new(DEFAULT_RECHECK_INTERVAL)
    }
}

impl SystemNetworkWatcher {
    pub fn new(interval: Duration) -> Self {
        Self { interval }
    }
}

impl NetworkWatcher for SystemNetworkWatcher {
    fn start(&self, mut stop: watch::Receiver<bool>) -> mpsc::Receiver<WatchEvent> {
        let (tx, rx) = mpsc::channel(16);
        let interval = self.interval;

        #[cfg(target_os = "linux")]
        {
            tokio::spawn(async move {
                let mut wake = WakeClockDetector::new(system::sleep_clock_delta());
                let mut last_snapshot = system::physical_lan_interfaces();
                let mut ticker = tokio::time::interval(interval);
                ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                ticker.tick().await;

                let async_nl = system::NetlinkRouteSocket::open()
                    .ok()
                    .and_then(|sock| tokio::io::unix::AsyncFd::new(sock).ok());

                loop {
                    if *stop.borrow() {
                        break;
                    }
                    enum NlStep {
                        Stop,
                        Changed,
                        Retry,
                        Tick,
                    }
                    let step = if let Some(ref nl) = async_nl {
                        tokio::select! {
                            biased;
                            _ = stop.wait_for(|stopped| *stopped) => NlStep::Stop,
                            guard = nl.readable() => match guard {
                                Ok(mut ready) => {
                                    let changed = ready
                                        .get_inner()
                                        .drain_relevant_events()
                                        .unwrap_or(false);
                                    ready.clear_ready();
                                    if changed { NlStep::Changed } else { NlStep::Tick }
                                }
                                Err(_) => NlStep::Retry,
                            },
                            _ = ticker.tick() => NlStep::Tick,
                        }
                    } else {
                        tokio::select! {
                            biased;
                            _ = stop.wait_for(|stopped| *stopped) => NlStep::Stop,
                            _ = ticker.tick() => NlStep::Tick,
                        }
                    };
                    match step {
                        NlStep::Stop => break,
                        NlStep::Changed => {
                            // netlink 只說「有介面或位址變了」：Docker 的 veth、路由器通告更新位址壽命、暫時性 IPv6
                            // 都會送。照 Tick 一樣先比對過濾後的快照（只含實體 LAN 與穩定位址），真的不同才通知，
                            // 這些雜訊不觸發重核。
                            let current = system::physical_lan_interfaces();
                            if current != last_snapshot {
                                last_snapshot = current;
                                let _ = tx.try_send(WatchEvent::NetworkChanged);
                            }
                        }
                        NlStep::Retry => {
                            tokio::time::sleep(Duration::from_millis(200)).await;
                        }
                        NlStep::Tick => {
                            if wake.observe(system::sleep_clock_delta()) {
                                let _ = tx.try_send(WatchEvent::Wake);
                                last_snapshot = system::physical_lan_interfaces();
                            } else {
                                let current = system::physical_lan_interfaces();
                                if current != last_snapshot {
                                    last_snapshot = current;
                                    let _ = tx.try_send(WatchEvent::NetworkChanged);
                                }
                            }
                        }
                    }
                }
            });
        }

        #[cfg(target_os = "macos")]
        {
            tokio::spawn(async move {
                let mut wake = WakeClockDetector::new(system::sleep_clock_delta());
                let mut last_snapshot = system::physical_lan_interfaces();
                let mut ticker = tokio::time::interval(interval);
                ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                ticker.tick().await;
                // 查 IPv6 位址旗標失敗時那些位址不公告（system/macos.rs）：記一次警告，不每 5 秒重複。
                let mut flag_warned = false;

                loop {
                    if !flag_warned && system::ipv6_flag_query_failures() > 0 {
                        flag_warned = true;
                        crate::log_warn!("无法查询 IPv6 地址的标志，相关地址不会用于附近连接");
                    }
                    tokio::select! {
                        biased;
                        _ = stop.wait_for(|stopped| *stopped) => break,
                        _ = ticker.tick() => {
                            if wake.observe(system::sleep_clock_delta()) {
                                let _ = tx.try_send(WatchEvent::Wake);
                                last_snapshot = system::physical_lan_interfaces();
                            } else {
                                let current = system::physical_lan_interfaces();
                                if current != last_snapshot {
                                    last_snapshot = current;
                                    let _ = tx.try_send(WatchEvent::NetworkChanged);
                                }
                            }
                        }
                    }
                }
            });
        }

        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            let _ = interval;
            tokio::spawn(async move {
                let _ = stop.wait_for(|stopped| *stopped).await;
                drop(tx);
            });
        }

        rx
    }
}

/// 供測試注入的假廣播器：記錄所有註冊／撤銷、依介面統計公告數、並可注入失敗、權限拒絕或不健康狀態。
#[cfg(test)]
#[derive(Default)]
pub struct FakeAdvertiser {
    state: Arc<Mutex<FakeAdvertiserState>>,
}

#[cfg(test)]
#[derive(Default)]
pub struct FakeAdvertiserState {
    pub registrations: Vec<Announcement>,
    pub withdrawals: Vec<(String, String)>,
    pub active_count: usize,
    pub fail_next: Option<AnnounceError>,
    pub fail_always: Option<AnnounceError>,
    pub health: Option<AnnouncementHealth>,
    pub on_register: Option<Arc<dyn Fn(&Announcement) + Send + Sync>>,
    pub shutdown_calls: usize,
}

#[cfg(test)]
impl FakeAdvertiser {
    pub fn new() -> Self {
        Self {
            state: Arc::new(Mutex::new(FakeAdvertiserState {
                health: Some(AnnouncementHealth::Healthy),
                ..Default::default()
            })),
        }
    }

    pub fn set_fail_next(&self, err: AnnounceError) {
        self.state.lock().unwrap().fail_next = Some(err);
    }

    pub fn set_fail_always(&self, err: Option<AnnounceError>) {
        self.state.lock().unwrap().fail_always = err;
    }

    pub fn set_healthy(&self, healthy: bool) {
        self.state.lock().unwrap().health = Some(if healthy {
            AnnouncementHealth::Healthy
        } else {
            AnnouncementHealth::Unhealthy
        });
    }

    pub fn set_name_conflict(&self, conflict: bool) {
        self.state.lock().unwrap().health = Some(if conflict {
            AnnouncementHealth::NameConflict
        } else {
            AnnouncementHealth::Healthy
        });
    }

    pub fn set_on_register(&self, cb: impl Fn(&Announcement) + Send + Sync + 'static) {
        self.state.lock().unwrap().on_register = Some(Arc::new(cb));
    }

    pub fn clear_on_register(&self) {
        self.state.lock().unwrap().on_register = None;
    }

    pub fn shutdown_calls(&self) -> usize {
        self.state.lock().unwrap().shutdown_calls
    }

    pub fn registrations(&self) -> Vec<Announcement> {
        self.state.lock().unwrap().registrations.clone()
    }

    pub fn registrations_on(&self, interface_name: &str) -> usize {
        self.state
            .lock()
            .unwrap()
            .registrations
            .iter()
            .filter(|a| a.interface_name == interface_name)
            .count()
    }

    pub fn withdrawals(&self) -> Vec<(String, String)> {
        self.state.lock().unwrap().withdrawals.clone()
    }

    pub fn active_count(&self) -> usize {
        self.state.lock().unwrap().active_count
    }
}

#[cfg(test)]
struct FakeActive {
    state: Arc<Mutex<FakeAdvertiserState>>,
    interface_name: String,
    instance_name: String,
    withdrawn: bool,
}

#[cfg(test)]
impl FakeActive {
    fn do_withdraw(&mut self) {
        if self.withdrawn {
            return;
        }
        self.withdrawn = true;
        let mut st = self.state.lock().unwrap();
        st.active_count = st.active_count.saturating_sub(1);
        st.withdrawals
            .push((self.interface_name.clone(), self.instance_name.clone()));
    }
}

#[cfg(test)]
impl Drop for FakeActive {
    fn drop(&mut self) {
        self.do_withdraw();
    }
}

#[cfg(test)]
impl ActiveAnnouncement for FakeActive {
    fn health(&self) -> AnnouncementHealth {
        self.state
            .lock()
            .unwrap()
            .health
            .unwrap_or(AnnouncementHealth::Healthy)
    }

    fn withdraw(mut self: Box<Self>) {
        self.do_withdraw();
    }
}

#[cfg(test)]
impl Advertiser for FakeAdvertiser {
    fn shutdown(&self) {
        self.state.lock().unwrap().shutdown_calls += 1;
    }

    fn register(
        &self,
        announcement: &Announcement,
    ) -> Result<Box<dyn ActiveAnnouncement>, AnnounceError> {
        announcement.validate()?;
        let cb = self.state.lock().unwrap().on_register.clone();
        if let Some(cb) = cb {
            cb(announcement);
        }
        let mut st = self.state.lock().unwrap();
        if let Some(err) = st.fail_next.take() {
            return Err(err);
        }
        if let Some(err) = st.fail_always.clone() {
            return Err(err);
        }
        st.registrations.push(announcement.clone());
        st.active_count += 1;
        // 每次新註冊成功預設恢復健康，便於測試模擬不健康／名稱衝突後的公告重建。
        st.health = Some(AnnouncementHealth::Healthy);
        Ok(Box::new(FakeActive {
            state: Arc::clone(&self.state),
            interface_name: announcement.interface_name.clone(),
            instance_name: announcement.instance_name.clone(),
            withdrawn: false,
        }))
    }
}

/// 供測試注入的可控假 watcher，隨時送出 `Wake` 或 `NetworkChanged` 事件。
#[cfg(test)]
pub struct FakeNetworkWatcher {
    sender: Mutex<Option<mpsc::Sender<WatchEvent>>>,
}

#[cfg(test)]
impl Default for FakeNetworkWatcher {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
impl FakeNetworkWatcher {
    pub fn new() -> Self {
        Self {
            sender: Mutex::new(None),
        }
    }

    pub async fn emit(&self, event: WatchEvent) {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let tx = self.sender.lock().unwrap().clone();
            if let Some(tx) = tx {
                let _ = tx.send(event).await;
                return;
            }
            assert!(Instant::now() < deadline, "FakeNetworkWatcher 尚未被啟動");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}

#[cfg(test)]
impl NetworkWatcher for FakeNetworkWatcher {
    fn start(&self, mut stop: watch::Receiver<bool>) -> mpsc::Receiver<WatchEvent> {
        let (tx, rx) = mpsc::channel(16);
        *self.sender.lock().unwrap() = Some(tx.clone());
        tokio::spawn(async move {
            let _ = stop.wait_for(|stopped| *stopped).await;
            drop(tx);
        });
        rx
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::system::NetworkAddr;
    use std::net::Ipv4Addr;

    #[test]
    fn interface_id_is_stable_across_restarts_hides_mac_and_changes_on_swap() {
        let dir = tempfile::tempdir().unwrap();
        let keys = TlsKeyStore::new(dir.path());
        let salt1 = keys.load_or_create_interface_salt().unwrap();
        let salt2 = keys.load_or_create_interface_salt().unwrap();
        assert_eq!(salt1, salt2, "跨重啟必須沿用同一份私有隨機 salt");

        let mac = vec![0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff];
        let id1 = compute_interface_id(&salt1, "eth0", &mac);
        let id2 = compute_interface_id(&salt1, "eth0", &mac);
        assert_eq!(id1, id2);
        assert!(
            !id1.to_ascii_lowercase().contains("aabbcc"),
            "interfaceId 絕不可暴露原始 MAC"
        );

        // 名稱或硬體識別任一變更皆產生不同 ID（換卡必須重選）。
        let id_renamed = compute_interface_id(&salt1, "eth1", &mac);
        let id_swapped_mac =
            compute_interface_id(&salt1, "eth0", &[0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0x01]);
        assert_ne!(id1, id_renamed);
        assert_ne!(id1, id_swapped_mac);

        // 驗證標籤亦不含 MAC。
        let iface = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: mac,
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20)),
                scope_id: 0,
            }],
        };
        let label = format_interface_label(&iface);
        assert_eq!(label, "eth0 (192.168.1.20)");
    }

    #[test]
    fn warnings_only_trigger_for_physical_lan_or_wildcard_not_docker_bridge() {
        let eth0 = PhysicalInterface {
            name: "eth0".into(),
            index: 2,
            hardware_id: vec![0x02, 0x11, 0x22, 0x33, 0x44, 0x55],
            addrs: vec![NetworkAddr {
                ip: IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20)),
                scope_id: 0,
            }],
        };

        // 只綁 127.0.0.1 或 Docker bridge（172.18.0.1 不在實體 LAN 介面內）：無警告。
        assert!(compute_core_lan_warnings(
            &["127.0.0.1:3001".parse().unwrap()],
            std::slice::from_ref(&eth0),
        )
        .is_empty());
        assert!(compute_core_lan_warnings(
            &[
                "172.18.0.1:3001".parse().unwrap(),
                "127.0.0.1:3001".parse().unwrap()
            ],
            std::slice::from_ref(&eth0),
        )
        .is_empty());

        // 綁 0.0.0.0 或實體 LAN 位址：回傳固定警告。
        assert_eq!(
            compute_core_lan_warnings(
                &["0.0.0.0:3001".parse().unwrap()],
                std::slice::from_ref(&eth0)
            ),
            vec![CORE_EXPOSED_ON_LAN_WARNING.to_string()]
        );
        assert_eq!(
            compute_core_lan_warnings(
                &["192.168.1.20:3001".parse().unwrap()],
                std::slice::from_ref(&eth0)
            ),
            vec![CORE_EXPOSED_ON_LAN_WARNING.to_string()]
        );
        // 無任何啟用實體 LAN 介面時即使綁 0.0.0.0 亦無 LAN 警告。
        assert!(compute_core_lan_warnings(&["0.0.0.0:3001".parse().unwrap()], &[]).is_empty());
    }

    #[test]
    fn announcement_validation_enforces_bounded_ttl_and_default_name() {
        let valid = Announcement::standard(
            "eth0".into(),
            2,
            default_instance_name("tap-code-a1b2c3d4e5f6.local"),
            "tap-code-a1b2c3d4e5f6.local".into(),
            vec![IpAddr::V4(Ipv4Addr::new(192, 168, 1, 20))],
            18443,
        );
        assert_eq!(valid.instance_name, "Tap-Code-a1b2c3");
        assert!(valid.host_ttl <= MAX_RECORD_TTL_SECS);
        assert!(valid.other_ttl <= MAX_RECORD_TTL_SECS);
        assert_eq!(
            valid.txt,
            vec![("v".into(), "1".into()), ("tls".into(), "1".into())]
        );
        assert!(valid.validate().is_ok());

        let mut bad_ttl = valid.clone();
        bad_ttl.other_ttl = 4500;
        assert!(bad_ttl.validate().is_err());

        let mut bad_host_ttl = valid.clone();
        bad_host_ttl.host_ttl = 121;
        assert!(bad_host_ttl.validate().is_err());

        let mut bad_txt = valid;
        bad_txt.txt.push(("extra".into(), "1".into()));
        assert!(bad_txt.validate().is_err());
    }

    /// 只有 macOS 有本地網路權限；Linux 的 EPERM、EACCES、EHOSTUNREACH 不判成權限被拒（照常退避）。
    // 錯誤碼取自 libc（只在 Unix 引入）。
    #[cfg(unix)]
    #[test]
    fn permission_denied_detection_checks_exact_os_error_codes() {
        #[cfg(target_os = "macos")]
        {
            assert!(is_permission_denied_io(&std::io::Error::from_raw_os_error(
                libc::EPERM
            )));
            assert!(is_permission_denied_io(&std::io::Error::from_raw_os_error(
                libc::EACCES
            )));
            assert!(is_permission_denied_io(&std::io::Error::from_raw_os_error(
                libc::EHOSTUNREACH
            )));
            assert!(looks_like_permission_denied("bind failed (os error 1)"));
            assert!(looks_like_permission_denied("bind failed (os error 13)"));
            assert!(looks_like_permission_denied("no route (os error 65)"));
            assert!(looks_like_permission_denied("Permission denied"));
            assert!(looks_like_permission_denied("Operation not permitted"));
        }
        #[cfg(not(target_os = "macos"))]
        {
            for code in [libc::EPERM, libc::EACCES, libc::EHOSTUNREACH] {
                assert!(!is_permission_denied_io(
                    &std::io::Error::from_raw_os_error(code)
                ));
            }
            assert!(!looks_like_permission_denied("bind failed (os error 1)"));
            assert!(!looks_like_permission_denied("no route (os error 113)"));
            assert!(!looks_like_permission_denied("Permission denied"));
            assert!(!looks_like_permission_denied("Operation not permitted"));
        }
        #[cfg(unix)]
        {
            assert!(!is_permission_denied_io(
                &std::io::Error::from_raw_os_error(libc::EAGAIN)
            ));
            assert!(!is_permission_denied_io(
                &std::io::Error::from_raw_os_error(libc::ENETUNREACH)
            ));
            // 絕不可把 os error 11 / 101 誤判成 os error 1。
            assert!(!looks_like_permission_denied(
                "temporarily unavailable (os error 11)"
            ));
            assert!(!looks_like_permission_denied(
                "network unreachable (os error 101)"
            ));
        }
    }

    #[test]
    fn suffixed_instance_name_follows_dns_sd_convention_and_bounds_utf8() {
        assert_eq!(suffixed_instance_name("Tap-Code-7QX4", 0), "Tap-Code-7QX4");
        assert_eq!(
            suffixed_instance_name("Tap-Code-7QX4", 1),
            "Tap-Code-7QX4 (2)"
        );
        assert_eq!(
            suffixed_instance_name("Tap-Code-7QX4", 2),
            "Tap-Code-7QX4 (3)"
        );
        let long = "工作室主机".repeat(10);
        let suffixed = suffixed_instance_name(&long, 1);
        assert!(suffixed.len() <= 63);
        assert!(suffixed.ends_with(" (2)"));
    }

    #[cfg(unix)]
    #[test]
    fn interface_salt_file_is_created_with_0600_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let keys = TlsKeyStore::new(dir.path());
        let _ = keys.load_or_create_interface_salt().unwrap();
        let meta =
            std::fs::metadata(dir.path().join("connection-guidance/interface-salt")).unwrap();
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    }

    #[test]
    fn wake_clock_detector_detects_sleep_jump_only() {
        let mut detector = WakeClockDetector::new(Some(Duration::from_secs(10)));
        assert!(!detector.observe(Some(Duration::from_secs(10))));
        assert!(!detector.observe(Some(Duration::from_secs(11))));
        assert!(detector.observe(Some(Duration::from_secs(15))));
        assert!(!detector.observe(Some(Duration::from_secs(15))));
    }
}
