//! 這台機器的程序與資源：程序清單（父程序、工作階段、CPU、記憶體、啟動時間）、整台的 CPU 與記憶體、
//! 命令列與環境變數、在聽的連接埠、開著的檔案、終端的前景程序。「本机」頁（resources.rs）、開發伺服器
//! 預覽（devproxy.rs）、背景命令與 Codex 開著哪份紀錄（sessions.rs、harness/codex）、關終端前的確認
//! （sessions/companion.rs）都照這裡問，不直接讀系統。
//!
//! Linux 讀 /proc（linux.rs），macOS 問 libproc、sysctl 與 Mach（macos.rs，資料格式在 darwin.rs），Windows 在
//! windows.rs（還沒接上 Win32 的部分讀不到，別的程序只讀存活與名稱）；其他系統（還沒接上的）讀不到：清單是
//! 空的，用到它的功能照有就顯示、沒有就不顯示（other.rs）。
//!
//! 把程序放進有記憶體上限的群組（systemd 的暫時 scope、slice 與 cgroup v2 的讀數）在 `cgroup`：只有 Linux
//! 加 systemd 支援，其他回「不支援」。程序控制（送訊號、程序群組）在 `process`，每個會話一個
//! Job Object（Windows）在 `job`，本機通訊（Unix socket，Windows 的 named pipe）在 `ipc`，檔案權限與身分在
//! `access`：呼叫的一方只用這些介面，不直接呼叫系統。

#[cfg(unix)]
use std::os::fd::RawFd;
use std::{
    collections::HashMap,
    io,
    net::IpAddr,
    path::{Path, PathBuf},
    time::Duration,
};

pub mod access;
pub mod cgroup;
#[cfg(any(target_os = "macos", test))]
mod darwin;
#[cfg(target_os = "linux")]
pub mod guard;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
use linux as os;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
use macos as os;
pub mod ipc;
pub mod job;
#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
mod other;
#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
use other as os;
pub mod process;
pub mod pty;
#[cfg(windows)]
mod windows;
#[cfg(windows)]
use windows as os;

pub use os::Listening;
#[cfg(target_os = "linux")]
pub use os::NetlinkRouteSocket;

/// 一個程序。CPU 與啟動時間的單位照各系統，只拿來跟同一台的另一次比。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Proc {
    pub pid: u32,
    pub ppid: u32,
    /// 終端工作階段（session ID）：會話的 CLI 是領頭，它在背景開、父程序已經結束的程式也還在同一個
    /// 工作階段。
    pub sid: u32,
    /// 已結束、等父程序收的（殭屍）。
    pub zombie: bool,
    /// 用掉的 CPU（user + system），單位跟 `Cpu` 一樣。
    pub cpu: u64,
    /// 啟動的時間點：跟 PID 一起認一個程序（PID 會被重複用）。
    pub start: u64,
    /// 什麼時候啟動的（毫秒）。
    pub since: u64,
    /// 常駐記憶體（位元組）；核心的執行緒是 0。
    pub memory: u64,
}

/// 整台的 CPU：一共的與閒著的時間（單位跟 `Proc::cpu` 一樣，兩次相減才有意義）、幾個核心。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cpu {
    pub total: u64,
    pub idle: u64,
    pub cores: u32,
}

/// Linux `/proc/pressure/memory` 的記憶體停滯壓力讀數（百分比 `0.0..=100.0`）。
/// `some_avg10` 表示至少有一個工作因記憶體壓力停滯；`full_avg10` 表示所有非閒置工作同時停滯。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct MemoryPressure {
    pub some_avg10: f64,
    pub full_avg10: f64,
}

/// 記憶體保護觀測讀數無法取得時的原因：區分檔案不存在（如核心未啟用 PSI）與權限／超長／格式異常。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UnavailableReason {
    Missing,
    Invalid,
}

/// 記憶體保護觀測讀數結果：區分「平台不支援」與「當次無法取得有效讀數」。
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MemoryGuardRead<T> {
    Ok(T),
    Unavailable(UnavailableReason),
    Unsupported,
}

impl<T> MemoryGuardRead<T> {
    pub fn ok(self) -> Option<T> {
        match self {
            Self::Ok(value) => Some(value),
            Self::Unavailable(_) | Self::Unsupported => None,
        }
    }

    pub fn is_supported(&self) -> bool {
        !matches!(self, Self::Unsupported)
    }

    pub fn unavailable_reason(&self) -> Option<UnavailableReason> {
        match self {
            Self::Unavailable(reason) => Some(*reason),
            Self::Ok(_) | Self::Unsupported => None,
        }
    }
}

/// 這一刻所有的程序（讀不到的跳過）。
pub fn processes() -> Vec<Proc> {
    os::processes()
}

pub fn process(pid: u32) -> Option<Proc> {
    os::process(pid)
}

/// 路徑的 8.3 短名稱（Windows：給放不進命令的路徑用，例如使用者名稱有空白）；其他系統、檔案系統關了短名稱時是
/// `None`。
pub fn short_path(path: &Path) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        windows::short_path(path)
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        None
    }
}

/// 可瀏覽的磁碟根目錄（Windows：`C:\`、`D:\`…，略過光碟機與不存在的代號），選資料夾時切換磁碟用；其他系統沒有
/// 磁碟代號，回空清單。
pub fn drives() -> Vec<PathBuf> {
    #[cfg(windows)]
    {
        windows::drives()
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

/// 即時讀取 Windows 登錄檔的系統與目前使用者 `Path`（展開 `%VAR%` 後拆成項目）；其他系統回空清單。
/// 執行內核於登入時啟動後，使用者新裝的工具只改寫登錄檔 `Environment\Path`，此函式讓後端不重啟也能立即找到。
pub fn windows_registry_path() -> Vec<String> {
    #[cfg(windows)]
    {
        windows::registry_path()
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

/// 讀取環境變數（Windows 上若目前程序尚未繼承，退回查詢 `HKCU\Environment` 與系統 `Environment` 並展開 `%VAR%`）。
pub fn windows_live_env(name: &str) -> Option<String> {
    #[cfg(windows)]
    {
        windows::live_env(name)
    }
    #[cfg(not(windows))]
    {
        std::env::var(name)
            .ok()
            .map(|v| v.trim().to_owned())
            .filter(|v| !v.is_empty())
    }
}

/// 展開 Windows `%VAR%` 佔位符：由 `lookup` 查值（呼叫端負責不分大小寫），未知變數或落單 `%` 原樣保留；
/// 最多展開 4 層且限制長度上限，避免巢狀或自我參照變數造成無限展開。
#[cfg(any(windows, test))]
pub(crate) fn expand_windows_env_vars(
    input: &str,
    lookup: impl Fn(&str) -> Option<String>,
) -> String {
    const MAX_PASSES: usize = 4;
    const MAX_LEN: usize = 64 * 1024;

    let mut current = input.to_owned();
    for _ in 0..MAX_PASSES {
        if !current.contains('%') || current.len() > MAX_LEN {
            break;
        }
        let mut out = String::with_capacity(current.len());
        let mut changed = false;
        let bytes = current.as_bytes();
        let mut i = 0;
        while i < bytes.len() {
            if bytes[i] == b'%' {
                if let Some(rel_end) = current[i + 1..].find('%') {
                    let end = i + 1 + rel_end;
                    let name = &current[i + 1..end];
                    if !name.is_empty()
                        && !name.contains([';', '/', '\\'])
                        && !name.chars().any(char::is_whitespace)
                    {
                        if let Some(val) = lookup(name) {
                            if out.len() + val.len() <= MAX_LEN {
                                out.push_str(&val);
                                i = end + 1;
                                changed = true;
                                continue;
                            }
                        }
                    }
                }
                out.push('%');
                i += 1;
            } else {
                let ch = current[i..].chars().next().unwrap();
                out.push(ch);
                i += ch.len_utf8();
            }
        }
        current = out;
        if !changed {
            break;
        }
    }
    current
}

pub fn cpu() -> Option<Cpu> {
    os::cpu()
}

/// 記憶體：一共的與還能用的（位元組）。
pub fn memory() -> Option<(u64, u64)> {
    os::memory()
}

/// 此平台是否支援內建記憶體保護觀測（僅 Linux 支援；macOS 與其他系統回傳 `false`）。
pub fn memory_guard_supported() -> bool {
    os::memory_guard_supported()
}

/// 記憶體保護專用的主機水位讀數 `(total, available)`（位元組）：
/// Linux 嚴格讀取 `/proc/meminfo` 的 `MemTotal` 與 `MemAvailable`（有大小上限，缺欄回 `Unavailable`）；
/// macOS 與其他系統回 `Unsupported`。
pub fn memory_watermark() -> MemoryGuardRead<(u64, u64)> {
    os::memory_watermark()
}

/// 記憶體停滯壓力讀數（Linux `/proc/pressure/memory` 的 `some`／`full` `avg10`）：
/// 缺檔回 `Unavailable(Missing)`、格式異常回 `Unavailable(Invalid)`；macOS 與其他系統回 `Unsupported`。
pub fn memory_pressure() -> MemoryGuardRead<MemoryPressure> {
    os::memory_pressure()
}

/// Linux `CLOCK_BOOTTIME` 單調時鐘（含系統休眠時間），作為記憶體保護狀態機的統一時間基準；
/// macOS 與其他系統回傳 `None`。
pub fn boottime() -> Option<Duration> {
    os::boottime()
}

/// Linux 本次開機識別碼（`/proc/sys/kernel/random/boot_id`），供跨守護程序重啟判別是否同一次開機；
/// macOS 與其他系統回傳 `None`。
pub fn boot_id() -> Option<String> {
    os::boot_id()
}

/// 負載（1、5、15 分鐘）；讀不到時是空的。
pub fn load() -> Vec<f64> {
    os::load()
}

/// 程序的命令列（程式與參數）。
pub fn args(pid: u32) -> Option<Vec<String>> {
    os::args(pid)
}

/// 程序的短名稱（Linux 的 comm，最多 15 個字）。
pub fn name(pid: u32) -> Option<String> {
    os::name(pid)
}

/// 程序環境變數裡的 `key`（只找這一個，其他的不留）。macOS 讀不到（新版不再給別的程序的環境變數）。
pub fn env_var(pid: u32, key: &str) -> Option<String> {
    os::env_var(pid, key)
}

/// 程序開著的檔案裡 `keep` 留下的那些：路徑，與是不是以寫入模式開的。先篩再看模式：有的系統要
/// 一個一個讀才知道模式，每秒跑的（Codex 開著哪份紀錄）不能每個都讀。
pub fn open_files(pid: u32, keep: impl Fn(&Path) -> bool) -> Vec<(PathBuf, bool)> {
    os::open_files(pid, &keep)
}

/// 這個程序的控制終端現在的前景行程群組。
pub fn foreground_group(pid: u32) -> Option<u32> {
    os::foreground_group(pid)
}

/// 執行機器的主機名稱。
pub fn hostname() -> Option<String> {
    os::hostname()
        .map(|name| name.trim().chars().take(64).collect::<String>())
        .filter(|name| !name.is_empty())
}

/// 程序還在不在（殭屍也算還在）。
pub fn alive(pid: u32) -> bool {
    os::alive(pid)
}

/// 後端自己用掉的 CPU 時間與常駐記憶體（位元組）。
pub fn own_usage() -> Option<(Duration, u64)> {
    os::own_usage()
}

/// 綁定所需的單播位址（IPv6 保留 `scope_id`）。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct NetworkAddr {
    pub ip: IpAddr,
    pub scope_id: u32,
}

/// 啟用中、可多播的實體 LAN 網路介面（已排除回環、VPN、隧道、橋接與虛擬介面）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PhysicalInterface {
    /// OS 介面名稱（如 `eth0`、`en0`）。
    pub name: String,
    /// OS 介面索引（`if_nametoindex`）。
    pub index: u32,
    /// 實體硬體識別（如 MAC 位址；絕不對外公布，只供本機加鹽雜湊計算 `interfaceId`）。
    pub hardware_id: Vec<u8>,
    /// 該介面目前的具體單播位址（已排序去重，排除未指定、回環與多播位址）。
    pub addrs: Vec<NetworkAddr>,
}

/// 系統臨時連接埠範圍（含端點的閉區間 `(low, high)`，`1 <= low <= high`）。
/// Linux 讀 `/proc/sys/net/ipv4/ip_local_port_range`，macOS 讀 `sysctlbyname` 的
/// `net.inet.ip.portrange.first/last`；讀不到或格式無效時回傳 `None`，不猜測範圍。
pub fn ephemeral_port_range() -> Option<(u16, u16)> {
    os::ephemeral_port_range()
}

/// 枚舉啟用中、支援多播的實體 LAN 網路介面（排除回環、VPN、隧道、橋接、容器與虛擬介面）。
pub fn physical_lan_interfaces() -> Vec<PhysicalInterface> {
    os::physical_lan_interfaces()
}

/// 是否屬於區域網（RFC1918：`10/8`、`172.16/12`、`192.168/16`）或 Tailscale CGNAT（`100.64/10`）的可用單播 IPv4。
/// 排除回環、未指定、多播、廣播、`169.254/16` 鏈路本地位址與 Tailscale 本機 MagicDNS 服務位址 `100.100.100.100`。
pub fn is_lan_or_tailnet_ipv4(ip: std::net::Ipv4Addr) -> bool {
    if ip.is_loopback()
        || ip.is_unspecified()
        || ip.is_link_local()
        || ip.is_multicast()
        || ip.is_broadcast()
    {
        return false;
    }
    let [a, b, c, d] = ip.octets();
    if [a, b, c, d] == [100, 100, 100, 100] {
        return false;
    }
    let rfc1918 = a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168);
    let cgnat = a == 100 && (64..=127).contains(&b);
    rfc1918 || cgnat
}

fn is_container_or_bridge_interface(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    const PREFIXES: &[&str] = &[
        "docker", "br-", "virbr", "veth", "cni", "flannel", "calico", "kube-", "podman", "lxcbr",
        "nerdctl", "vmnet", "vboxnet", "awdl", "llw", "anpi", "bridge",
    ];
    PREFIXES.iter().any(|prefix| lower.starts_with(prefix))
}

fn is_tailnet_or_tunnel_interface(name: &str, ip: std::net::Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    if a == 100 && (64..=127).contains(&b) {
        return true;
    }
    let lower = name.trim().to_ascii_lowercase();
    const PREFIXES: &[&str] = &["tailscale", "ts", "utun", "tun", "wg"];
    PREFIXES.iter().any(|prefix| lower.starts_with(prefix))
}

pub(crate) fn filter_and_rank_lan_ipv4(
    entries: impl IntoIterator<Item = (String, std::net::Ipv4Addr)>,
) -> Vec<String> {
    let mut physical = Vec::new();
    let mut tailnet = Vec::new();
    let mut fallback = Vec::new();
    for (name, ip) in entries {
        if !is_lan_or_tailnet_ipv4(ip) {
            continue;
        }
        if is_container_or_bridge_interface(&name) || ip == std::net::Ipv4Addr::new(172, 17, 0, 1) {
            continue;
        }
        if is_tailnet_or_tunnel_interface(&name, ip) {
            tailnet.push(ip);
        } else if name.trim().is_empty() {
            fallback.push(ip);
        } else {
            physical.push(ip);
        }
    }
    let mut out = Vec::new();
    for ip in physical.into_iter().chain(tailnet).chain(fallback) {
        let text = ip.to_string();
        if !out.contains(&text) {
            out.push(text);
        }
    }
    out
}

/// 枚舉本機可用於區域網或 Tailscale 直連的 IPv4 位址字串（實體區域網優先，其次為 Tailscale／隧道）。
pub fn lan_ipv4_addresses() -> Vec<String> {
    filter_and_rank_lan_ipv4(os::active_ipv4_interfaces())
}

/// macOS 查 IPv6 位址旗標失敗的累計次數（失敗的位址照不穩定排除，不公告）；其他系統一律是 0。呼叫端照它記一次警告。
pub fn ipv6_flag_query_failures() -> u64 {
    #[cfg(target_os = "macos")]
    {
        os::ipv6_flag_query_failures()
    }
    #[cfg(not(target_os = "macos"))]
    {
        0
    }
}

/// 限制 socket 僅接受來自指定網路介面的連線（Linux `SO_BINDTODEVICE`，macOS `IP_BOUND_IF`／`IPV6_BOUND_IF`）。
/// 無法設定或權限不足時回傳錯誤，呼叫端不可降級為 wildcard。
#[cfg(unix)]
pub fn bind_socket_to_interface(
    fd: RawFd,
    is_ipv6: bool,
    if_name: &str,
    if_index: u32,
) -> io::Result<()> {
    os::bind_socket_to_interface(fd, is_ipv6, if_name, if_index)
}

/// 檢查是否有同 UID 的本機程序正以萬用位址（`0.0.0.0`／`::`）監聽指定埠。
/// macOS 設 `SO_REUSEADDR` 時核心允許同 UID 的具體位址覆蓋萬用監聽，須先經 libproc 確認無衝突；
/// Linux 核心本身已嚴格拒絕此覆蓋，直接回傳 `Ok(false)`。
pub fn same_uid_wildcard_listening(port: u16, is_ipv6: bool) -> io::Result<bool> {
    os::same_uid_wildcard_listening(port, is_ipv6)
}

/// 系統休眠累計時間差（Linux：`CLOCK_BOOTTIME - CLOCK_MONOTONIC`；macOS：`mach_continuous_time - mach_absolute_time`）。
/// 若該差值相較前次讀數明顯增加，即代表系統經歷過睡眠喚醒。
pub fn sleep_clock_delta() -> Option<Duration> {
    os::sleep_clock_delta()
}

/// 判斷介面名稱是否屬於回環、VPN、隧道、橋接、容器或 Apple P2P 等虛擬介面。
#[cfg(any(target_os = "linux", target_os = "macos", test))]
pub(super) fn is_virtual_or_tunnel_name(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    const PREFIXES: &[&str] = &[
        "lo",
        "utun",
        "tun",
        "tap",
        "wg",
        "tailscale",
        "ts",
        "docker",
        "br-",
        "virbr",
        "veth",
        "cni",
        "flannel",
        "calico",
        "kube-",
        "podman",
        "bridge",
        "awdl",
        "llw",
        "anpi",
        "ap",
        "gif",
        "stf",
        "ipsec",
        "ppp",
        "vmnet",
        "vboxnet",
        "zt",
        "ham",
        "dummy",
        "bond",
        "vxlan",
        "gre",
        "sit",
        "ip6tnl",
        "erspan",
        "xfrm",
        "nordlynx",
        "mullvad",
        "warp",
        "cloudflare",
        "feth",
        "vh",
    ];
    PREFIXES.iter().any(|prefix| lower.starts_with(prefix))
}

/// 實體硬體識別須至少 6 bytes，且不得為全零或全 0xFF 廣播位址。
#[cfg(any(target_os = "linux", target_os = "macos", test))]
pub(super) fn is_valid_hardware_id(bytes: &[u8]) -> bool {
    bytes.len() >= 6 && bytes.iter().any(|&b| b != 0x00) && bytes.iter().any(|&b| b != 0xff)
}

/// 僅允許非未指定、非回環、非多播、非廣播與非 IPv4-mapped 的具體單播位址。
#[cfg(any(target_os = "linux", target_os = "macos", test))]
pub(super) fn is_usable_unicast(ip: IpAddr) -> bool {
    use std::net::{Ipv4Addr, Ipv6Addr};
    match ip {
        IpAddr::V4(v4) => {
            !v4.is_unspecified()
                && !v4.is_loopback()
                && !v4.is_multicast()
                && !v4.is_broadcast()
                && v4 != Ipv4Addr::BROADCAST
        }
        IpAddr::V6(v6) => {
            !v6.is_unspecified()
                && !v6.is_loopback()
                && !v6.is_multicast()
                && v6.to_ipv4_mapped().is_none()
                && v6 != Ipv6Addr::UNSPECIFIED
        }
    }
}

/// 驗證並排序系統臨時埠端點（拒絕 0 或超過 65535 的無效埠號）。
#[cfg(any(target_os = "linux", target_os = "macos", test))]
pub(super) fn normalize_ephemeral_port_range(a: i64, b: i64) -> Option<(u16, u16)> {
    let first = u16::try_from(a).ok().filter(|&p| p >= 1)?;
    let last = u16::try_from(b).ok().filter(|&p| p >= 1)?;
    Some((first.min(last), first.max(last)))
}

/// 程序本身與它的所有子孫（照父程序），最多 256 個。
pub fn process_tree(root: u32) -> Vec<u32> {
    tree_of(root, &processes())
}

/// 同上，用已經讀好的程序清單。
pub fn tree_of(root: u32, procs: &[Proc]) -> Vec<u32> {
    let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
    for proc in procs {
        children.entry(proc.ppid).or_default().push(proc.pid);
    }
    let mut tree = vec![root];
    let mut index = 0;
    while index < tree.len() && tree.len() < 256 {
        if let Some(found) = children.get(&tree[index]) {
            tree.extend(found.iter().filter(|pid| **pid != root));
        }
        index += 1;
    }
    tree
}

/// 命令列的第一段（程式）去掉路徑。
pub fn program_name(args: &[String]) -> Option<&str> {
    let first = args.first()?;
    Some(first.rsplit('/').next().unwrap_or(first))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn proc(pid: u32, ppid: u32) -> Proc {
        Proc {
            pid,
            ppid,
            sid: 1,
            zombie: false,
            cpu: 0,
            start: 0,
            since: 0,
            memory: 0,
        }
    }

    #[test]
    fn the_tree_is_a_process_and_all_its_descendants() {
        let procs = [
            proc(1, 0),
            proc(10, 1),
            proc(11, 10),
            proc(12, 11),
            proc(20, 1),
            proc(13, 10),
        ];
        let mut tree = tree_of(10, &procs);
        tree.sort_unstable();
        assert_eq!(tree, [10, 11, 12, 13]);
        assert_eq!(tree_of(99, &procs), [99]);
    }

    #[test]
    fn the_program_name_drops_the_path() {
        let args = |list: &[&str]| list.iter().map(|arg| arg.to_string()).collect::<Vec<_>>();
        assert_eq!(
            program_name(&args(&["/usr/local/bin/tap-code-server", "serve"])),
            Some("tap-code-server")
        );
        assert_eq!(program_name(&args(&["node", "vite.js"])), Some("node"));
        assert_eq!(program_name(&[]), None);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn this_process_is_listed_with_its_command_line() {
        let me = std::process::id();
        let found = process(me).expect("讀得到自己");
        assert_eq!(found.pid, me);
        assert!(found.memory > 0 && found.since > 0);
        assert!(processes().iter().any(|proc| proc.pid == me));
        assert!(args(me).is_some_and(|args| !args.is_empty()));
        assert!(alive(me));
        assert!(own_usage().is_some_and(|(_, rss)| rss > 0));
        assert!(cpu().is_some_and(|cpu| cpu.total > 0 && cpu.cores > 0));
        assert!(memory().is_some_and(|(total, available)| total >= available && total > 0));
        assert!(ephemeral_port_range().is_some_and(|(low, high)| low >= 1 && low <= high));
        #[cfg(target_os = "linux")]
        {
            assert!(memory_guard_supported());
            assert!(matches!(memory_watermark(), MemoryGuardRead::Ok((t, a)) if t >= a && t > 0));
            assert!(memory_pressure().is_supported());
            assert!(boottime().is_some());
            assert!(boot_id().is_some_and(|id| !id.is_empty()));
        }
        #[cfg(target_os = "macos")]
        {
            assert!(!memory_guard_supported());
            assert_eq!(memory_watermark(), MemoryGuardRead::Unsupported);
            assert_eq!(memory_pressure(), MemoryGuardRead::Unsupported);
            assert_eq!(boottime(), None);
            assert_eq!(boot_id(), None);
        }
    }

    #[test]
    fn ephemeral_port_range_normalizes_order_and_rejects_out_of_bounds() {
        assert_eq!(
            normalize_ephemeral_port_range(32768, 60999),
            Some((32768, 60999))
        );
        assert_eq!(
            normalize_ephemeral_port_range(65535, 49152),
            Some((49152, 65535))
        );
        assert_eq!(normalize_ephemeral_port_range(0, 60999), None);
        assert_eq!(normalize_ephemeral_port_range(-1, 60999), None);
        assert_eq!(normalize_ephemeral_port_range(32768, 65536), None);
    }

    #[test]
    fn physical_interface_name_and_address_filters_reject_virtual_and_non_unicast() {
        assert!(!is_virtual_or_tunnel_name("eth0"));
        assert!(!is_virtual_or_tunnel_name("en0"));
        assert!(!is_virtual_or_tunnel_name("enp3s0"));
        assert!(!is_virtual_or_tunnel_name("wlan0"));
        assert!(is_virtual_or_tunnel_name("lo"));
        assert!(is_virtual_or_tunnel_name("lo0"));
        assert!(is_virtual_or_tunnel_name("docker0"));
        assert!(is_virtual_or_tunnel_name("br-123456"));
        assert!(is_virtual_or_tunnel_name("utun4"));
        assert!(is_virtual_or_tunnel_name("tailscale0"));
        assert!(is_virtual_or_tunnel_name("wg0"));
        assert!(is_virtual_or_tunnel_name("awdl0"));
        assert!(is_virtual_or_tunnel_name("bridge100"));

        assert!(is_valid_hardware_id(&[0x02, 0x11, 0x22, 0x33, 0x44, 0x55]));
        assert!(!is_valid_hardware_id(&[0; 6]));
        assert!(!is_valid_hardware_id(&[0xff; 6]));
        assert!(!is_valid_hardware_id(&[0x01, 0x02, 0x03]));

        assert!(is_usable_unicast("192.168.1.10".parse().unwrap()));
        assert!(is_usable_unicast("fe80::1".parse().unwrap()));
        assert!(!is_usable_unicast("127.0.0.1".parse().unwrap()));
        assert!(!is_usable_unicast("0.0.0.0".parse().unwrap()));
        assert!(!is_usable_unicast("224.0.0.251".parse().unwrap()));
        assert!(!is_usable_unicast("::1".parse().unwrap()));
        assert!(!is_usable_unicast("::".parse().unwrap()));
        assert!(!is_usable_unicast("ff02::fb".parse().unwrap()));
    }

    #[test]
    fn lan_ipv4_filter_ranks_physical_before_tailnet_and_excludes_bridges_and_link_local() {
        use std::net::Ipv4Addr;
        let ranked = filter_and_rank_lan_ipv4([
            ("docker0".to_string(), Ipv4Addr::new(172, 17, 0, 1)),
            ("br-9f12a".to_string(), Ipv4Addr::new(172, 18, 0, 1)),
            ("lo".to_string(), Ipv4Addr::new(127, 0, 0, 1)),
            ("en0".to_string(), Ipv4Addr::new(169, 254, 12, 34)),
            ("tailscale0".to_string(), Ipv4Addr::new(100, 84, 12, 9)),
            ("tailscale0".to_string(), Ipv4Addr::new(100, 100, 100, 100)),
            ("en0".to_string(), Ipv4Addr::new(192, 168, 31, 18)),
            ("eth0".to_string(), Ipv4Addr::new(10, 0, 1, 5)),
            ("en0".to_string(), Ipv4Addr::new(192, 168, 31, 18)),
        ]);
        assert_eq!(ranked, vec!["192.168.31.18", "10.0.1.5", "100.84.12.9"]);
    }

    #[test]
    fn windows_env_expansion_handles_case_nested_unknown_and_stray_percent() {
        let lookup = |name: &str| match name.to_ascii_uppercase().as_str() {
            "SYSTEMROOT" => Some(r"C:\Windows".to_string()),
            "APPDATA" => Some(r"C:\Users\Demo\AppData\Roaming".to_string()),
            "NVM_HOME" => Some(r"%AppData%\nvm".to_string()),
            "LOOP_A" => Some("%LOOP_B%".to_string()),
            "LOOP_B" => Some("%LOOP_A%".to_string()),
            _ => None,
        };
        assert_eq!(
            expand_windows_env_vars(
                r"%systemroot%\System32;%NVM_HOME%;%UNSET%\bin;100%;%%SystemRoot%%",
                lookup,
            ),
            r"C:\Windows\System32;C:\Users\Demo\AppData\Roaming\nvm;%UNSET%\bin;100%;%C:\Windows%",
        );
        // 自我／循環參照最多展開有限層數即停下，不會無限迴圈。
        assert_eq!(expand_windows_env_vars("%LOOP_A%", lookup), "%LOOP_A%");
    }
}
