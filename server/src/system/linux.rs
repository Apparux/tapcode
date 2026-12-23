//! Linux：讀 /proc。CPU 的單位是時脈刻度（`sysconf(_SC_CLK_TCK)`），啟動時間是開機後第幾個刻度。

use super::{
    is_usable_unicast, is_valid_hardware_id, is_virtual_or_tunnel_name, Cpu, MemoryGuardRead,
    MemoryPressure, NetworkAddr, PhysicalInterface, Proc, UnavailableReason,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    ffi::{CStr, CString},
    fs::{self, File},
    io::{self, Read},
    mem,
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd},
    path::{Path, PathBuf},
    ptr,
    sync::OnceLock,
    time::Duration,
};

/// 讀取 `/proc/meminfo` 的最大位元組上限（正常約 1.5–4 KiB，設 64 KiB 防止異常讀入大檔）。
const MEMINFO_READ_LIMIT: usize = 64 * 1024;
/// 讀取 `/proc/pressure/memory` 的最大位元組上限（正常約 110 位元組，設 4 KiB 防止異常讀入大檔）。
const PRESSURE_READ_LIMIT: usize = 4 * 1024;
/// 讀取 `/proc/sys/kernel/random/boot_id` 的最大位元組上限（標準 UUID 約 37 位元組）。
const BOOT_ID_READ_LIMIT: usize = 256;

/// /proc/<pid>/stat 裡用得到的幾欄（原始的單位：時脈刻度、頁數）。
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Stat {
    pub pid: u32,
    pub state: char,
    pub ppid: u32,
    pub sid: u32,
    /// 控制終端的前景行程群組（沒有控制終端時是 -1）。
    pub tpgid: i32,
    pub ticks: u64,
    pub start: u64,
    pub pages: u64,
}

/// 解析 /proc/<pid>/stat：名稱在括號裡、可能有空白與括號，從最後一個 `)` 之後數欄位（狀態、父程序、
/// 程序群組、工作階段、終端、前景群組…）。
pub(super) fn parse_stat(pid: u32, stat: &str) -> Option<Stat> {
    let fields: Vec<&str> = stat.rsplit_once(')')?.1.split_whitespace().collect();
    let number = |index: usize| fields.get(index)?.parse::<u64>().ok();
    Some(Stat {
        pid,
        state: fields.first()?.chars().next()?,
        ppid: u32::try_from(number(1)?).ok()?,
        sid: u32::try_from(number(3)?).ok()?,
        tpgid: fields.get(5)?.parse().ok()?,
        ticks: number(11)? + number(12)?,
        start: number(19)?,
        pages: number(21)?,
    })
}

fn read_stat(pid: u32) -> Option<Stat> {
    parse_stat(pid, &fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
}

/// 每秒幾個時脈刻度、一頁幾個位元組（`sysconf`）。
fn sysconf(name: libc::c_int, fallback: u64) -> u64 {
    // SAFETY: sysconf 只讀系統設定、不寫入呼叫端的記憶體。
    let value = unsafe { libc::sysconf(name) };
    if value > 0 {
        value as u64
    } else {
        fallback
    }
}

fn page_size() -> u64 {
    static PAGE: OnceLock<u64> = OnceLock::new();
    *PAGE.get_or_init(|| sysconf(libc::_SC_PAGESIZE, 4096))
}

fn clock_ticks() -> u64 {
    static TICKS: OnceLock<u64> = OnceLock::new();
    *TICKS.get_or_init(|| sysconf(libc::_SC_CLK_TCK, 100))
}

/// 開機的時間（秒，/proc/stat 的 btime）：開機後不會變，讀一次。
fn boot_time() -> u64 {
    static BOOT: OnceLock<u64> = OnceLock::new();
    *BOOT.get_or_init(|| {
        fs::read_to_string("/proc/stat")
            .ok()
            .and_then(|text| parse_machine(&text))
            .map(|machine| machine.boot)
            .unwrap_or(0)
    })
}

fn proc_of(stat: Stat) -> Proc {
    Proc {
        pid: stat.pid,
        ppid: stat.ppid,
        sid: stat.sid,
        zombie: stat.state == 'Z',
        cpu: stat.ticks,
        start: stat.start,
        since: boot_time() * 1000 + stat.start * 1000 / clock_ticks(),
        memory: stat.pages * page_size(),
    }
}

fn pids() -> impl Iterator<Item = u32> {
    fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok())
}

pub fn processes() -> Vec<Proc> {
    pids().filter_map(read_stat).map(proc_of).collect()
}

pub fn process(pid: u32) -> Option<Proc> {
    read_stat(pid).map(proc_of)
}

/// /proc/stat：一共的與閒著的時脈刻度、開機的時間（秒）、幾個核心。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Machine {
    pub total: u64,
    pub idle: u64,
    pub boot: u64,
    pub cores: u32,
}

pub(super) fn parse_machine(text: &str) -> Option<Machine> {
    let mut machine = Machine::default();
    for line in text.lines() {
        let mut parts = line.split_whitespace();
        match parts.next() {
            Some("cpu") => {
                // user nice system idle iowait irq softirq steal（guest 已經算在 user 裡）。
                let values: Vec<u64> = parts.filter_map(|value| value.parse().ok()).collect();
                machine.total = values.iter().take(8).sum();
                machine.idle =
                    values.get(3).copied().unwrap_or(0) + values.get(4).copied().unwrap_or(0);
            }
            Some(name) if name.starts_with("cpu") => machine.cores += 1,
            Some("btime") => machine.boot = parts.next()?.parse().ok()?,
            _ => {}
        }
    }
    (machine.total > 0).then_some(Machine {
        cores: machine.cores.max(1),
        ..machine
    })
}

pub fn cpu() -> Option<Cpu> {
    let machine = parse_machine(&fs::read_to_string("/proc/stat").ok()?)?;
    Some(Cpu {
        total: machine.total,
        idle: machine.idle,
        cores: machine.cores,
    })
}

/// 有大小上限地讀取小型系統文字檔；區分「檔案不存在」與「其他讀取／超長／編碼異常」。
fn read_bounded_text(path: &Path, limit: usize) -> Result<String, UnavailableReason> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            return Err(UnavailableReason::Missing)
        }
        Err(_) => return Err(UnavailableReason::Invalid),
    };
    let mut bytes = Vec::with_capacity(limit.min(4096));
    let read = file
        .take((limit + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| UnavailableReason::Invalid)?;
    if read > limit {
        return Err(UnavailableReason::Invalid);
    }
    String::from_utf8(bytes).map_err(|_| UnavailableReason::Invalid)
}

/// 解析 `/proc/meminfo` 給「本机」頁使用：保留原本寬鬆語意（避免虛擬化 meminfo 如 LXCFS 異常時整欄消失），
/// 並比照 macOS 將可用量夾在總量之內。
pub(super) fn parse_memory(text: &str) -> Option<(u64, u64)> {
    let field = |name: &str| {
        text.lines()
            .find_map(|line| line.strip_prefix(name))
            .and_then(|value| {
                value
                    .trim()
                    .trim_end_matches("kB")
                    .trim()
                    .parse::<u64>()
                    .ok()
            })
    };
    let total = field("MemTotal:")?.checked_mul(1024)?;
    let available = field("MemAvailable:")?.checked_mul(1024)?;
    Some((total, available.min(total)))
}

/// 嚴格解析 `/proc/meminfo` 的單一 kB 欄位（專供記憶體保護使用），拒絕缺值、亂碼、未知單位或行尾多餘欄位。
fn parse_meminfo_kb_strict(text: &str, prefix: &str) -> Option<u64> {
    let raw = text
        .lines()
        .find_map(|line| line.strip_prefix(prefix))?
        .trim();
    let mut parts = raw.split_whitespace();
    let value: u64 = parts.next()?.parse().ok()?;
    match parts.next() {
        Some("kB") | None => {}
        Some(_) => return None,
    }
    if parts.next().is_some() {
        return None;
    }
    Some(value)
}

/// 嚴格解析 `/proc/meminfo` 供記憶體保護使用：
/// 要求同時存在有效的 `MemTotal`（須 > 0）與 `MemAvailable`（不得以 `MemFree` 或 0 替代），且 `available <= total`。
pub(super) fn parse_memory_strict(text: &str) -> Option<(u64, u64)> {
    let total_kb = parse_meminfo_kb_strict(text, "MemTotal:")?;
    let available_kb = parse_meminfo_kb_strict(text, "MemAvailable:")?;
    let total = total_kb.checked_mul(1024)?;
    let available = available_kb.checked_mul(1024)?;
    if total == 0 || available > total {
        return None;
    }
    Some((total, available))
}

pub fn memory() -> Option<(u64, u64)> {
    let text = read_bounded_text(Path::new("/proc/meminfo"), MEMINFO_READ_LIMIT).ok()?;
    parse_memory(&text)
}

pub fn memory_guard_supported() -> bool {
    true
}

pub fn memory_watermark() -> MemoryGuardRead<(u64, u64)> {
    let text = match read_bounded_text(Path::new("/proc/meminfo"), MEMINFO_READ_LIMIT) {
        Ok(text) => text,
        Err(reason) => return MemoryGuardRead::Unavailable(reason),
    };
    match parse_memory_strict(&text) {
        Some(pair) => MemoryGuardRead::Ok(pair),
        None => MemoryGuardRead::Unavailable(UnavailableReason::Invalid),
    }
}

/// 解析 `/proc/pressure/memory` 中的 `some` 與 `full` 行之 `avg10` 百分比（`0.0..=100.0`）。
/// 僅解析記憶體壓力；缺行、重複行、缺 `avg10` 或非有限／越界數值一律回傳 `None`。
pub(super) fn parse_memory_pressure(text: &str) -> Option<MemoryPressure> {
    let mut some_avg10: Option<f64> = None;
    let mut full_avg10: Option<f64> = None;

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split_whitespace();
        let kind = parts.next()?;
        let slot = match kind {
            "some" => &mut some_avg10,
            "full" => &mut full_avg10,
            _ => return None,
        };
        if slot.is_some() {
            return None;
        }
        let mut avg10: Option<f64> = None;
        for token in parts {
            if let Some(raw_value) = token.strip_prefix("avg10=") {
                if avg10.is_some() {
                    return None;
                }
                let parsed: f64 = raw_value.parse().ok()?;
                if !parsed.is_finite() || !(0.0..=100.0).contains(&parsed) {
                    return None;
                }
                avg10 = Some(parsed);
            }
        }
        *slot = Some(avg10?);
    }

    Some(MemoryPressure {
        some_avg10: some_avg10?,
        full_avg10: full_avg10?,
    })
}

pub fn memory_pressure() -> MemoryGuardRead<MemoryPressure> {
    let text = match read_bounded_text(Path::new("/proc/pressure/memory"), PRESSURE_READ_LIMIT) {
        Ok(text) => text,
        Err(reason) => return MemoryGuardRead::Unavailable(reason),
    };
    match parse_memory_pressure(&text) {
        Some(pressure) => MemoryGuardRead::Ok(pressure),
        None => MemoryGuardRead::Unavailable(UnavailableReason::Invalid),
    }
}

/// 讀取 Linux `CLOCK_BOOTTIME`（含休眠時間的開機後單調時間戳）。
pub fn boottime() -> Option<Duration> {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: `ts` 為有效的可寫結構體指標，`CLOCK_BOOTTIME` 為唯讀系統時鐘查詢。
    let rc = unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, &mut ts) };
    if rc != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0 {
        return None;
    }
    Some(Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32))
}

/// 讀取本次開機識別碼（`/proc/sys/kernel/random/boot_id`）。
pub fn boot_id() -> Option<String> {
    let raw = read_bounded_text(
        Path::new("/proc/sys/kernel/random/boot_id"),
        BOOT_ID_READ_LIMIT,
    )
    .ok()?;
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

pub fn load() -> Vec<f64> {
    fs::read_to_string("/proc/loadavg")
        .ok()
        .map(|text| {
            text.split_whitespace()
                .take(3)
                .filter_map(|value| value.parse().ok())
                .collect()
        })
        .unwrap_or_default()
}

pub fn args(pid: u32) -> Option<Vec<String>> {
    let bytes = fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    Some(
        bytes
            .split(|&byte| byte == 0)
            .filter(|arg| !arg.is_empty())
            .map(|arg| String::from_utf8_lossy(arg).into_owned())
            .collect(),
    )
}

pub fn name(pid: u32) -> Option<String> {
    fs::read_to_string(format!("/proc/{pid}/comm"))
        .ok()
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty())
}

pub fn env_var(pid: u32, key: &str) -> Option<String> {
    let bytes = fs::read(format!("/proc/{pid}/environ")).ok()?;
    let prefix = format!("{key}=");
    bytes
        .split(|&byte| byte == 0)
        .find_map(|item| item.strip_prefix(prefix.as_bytes()))
        .map(|value| String::from_utf8_lossy(value).into_owned())
}

/// 檔案描述元以寫入模式開啟（`/proc/<pid>/fdinfo/<fd>` 的 flags 為八進位）。
fn writable(pid: u32, fd: &std::ffi::OsStr) -> bool {
    let Ok(info) = fs::read_to_string(Path::new(&format!("/proc/{pid}/fdinfo")).join(fd)) else {
        return false;
    };
    info.lines()
        .find_map(|line| line.strip_prefix("flags:"))
        .and_then(|flags| u32::from_str_radix(flags.trim(), 8).ok())
        .is_some_and(|flags| flags & 0o3 != 0)
}

pub fn open_files(pid: u32, keep: &dyn Fn(&Path) -> bool) -> Vec<(PathBuf, bool)> {
    let Ok(entries) = fs::read_dir(format!("/proc/{pid}/fd")) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter_map(|entry| {
            let target = fs::read_link(entry.path()).ok()?;
            // socket:[…]、pipe:[…]、anon_inode:… 不是檔案；寫入模式只看留下的（每個都讀 fdinfo 太多）。
            (target.is_absolute() && keep(&target)).then(|| {
                let write = writable(pid, &entry.file_name());
                (target, write)
            })
        })
        .collect()
}

pub fn foreground_group(pid: u32) -> Option<u32> {
    u32::try_from(read_stat(pid)?.tpgid)
        .ok()
        .filter(|group| *group > 0)
}

pub fn hostname() -> Option<String> {
    fs::read_to_string("/proc/sys/kernel/hostname")
        .or_else(|_| fs::read_to_string("/etc/hostname"))
        .ok()
        .or_else(|| std::env::var("HOSTNAME").ok())
}

pub fn alive(pid: u32) -> bool {
    Path::new(&format!("/proc/{pid}")).exists()
}

pub fn own_usage() -> Option<(Duration, u64)> {
    let stat = parse_stat(0, &fs::read_to_string("/proc/self/stat").ok()?)?;
    let status = fs::read_to_string("/proc/self/status").ok()?;
    let rss = status
        .lines()
        .find_map(|line| line.strip_prefix("VmRSS:"))
        .and_then(|value| {
            value
                .trim()
                .trim_end_matches("kB")
                .trim()
                .parse::<u64>()
                .ok()
        })?;
    let cpu = Duration::from_secs_f64(stat.ticks as f64 / clock_ticks() as f64);
    Some((cpu, rss * 1024))
}

/// 這台在聽的 TCP socket（/proc/net/tcp、tcp6 裡狀態是 LISTEN 的：inode → 連接埠）。一次讀好，
/// 比對有沒有變（`fingerprint`）、找某些程序在聽哪些埠（`ports`）都用這一份。
pub struct Listening {
    sockets: HashMap<u64, u16>,
}

impl Listening {
    pub fn now() -> Self {
        let mut sockets = HashMap::new();
        for file in ["/proc/net/tcp", "/proc/net/tcp6"] {
            let Ok(text) = fs::read_to_string(file) else {
                continue;
            };
            for line in text.lines().skip(1) {
                let fields: Vec<&str> = line.split_whitespace().collect();
                if fields.len() < 10 || fields[3] != "0A" {
                    continue;
                }
                let Some(port) = fields[1]
                    .rsplit_once(':')
                    .and_then(|(_, port)| u16::from_str_radix(port, 16).ok())
                else {
                    continue;
                };
                if let Ok(inode) = fields[9].parse::<u64>() {
                    sockets.insert(inode, port);
                }
            }
        }
        Listening { sockets }
    }

    pub fn empty() -> Self {
        Listening {
            sockets: HashMap::new(),
        }
    }

    /// 有沒有變：在聽的（1024 以上）socket。這台什麼都沒在聽時是空的。
    pub fn fingerprint(&self) -> Option<Vec<u64>> {
        let mut inodes: Vec<u64> = self
            .sockets
            .iter()
            .filter(|(_, port)| **port >= 1024)
            .map(|(inode, _)| *inode)
            .collect();
        inodes.sort_unstable();
        Some(inodes)
    }

    /// 這個程序在聽的連接埠（照開著的 socket，全部都列，由呼叫端篩）。
    pub fn ports(&self, pid: u32) -> Vec<u16> {
        if self.sockets.is_empty() {
            return Vec::new();
        }
        let Ok(entries) = fs::read_dir(format!("/proc/{pid}/fd")) else {
            return Vec::new();
        };
        let mut found: Vec<u16> = entries
            .flatten()
            .filter_map(|entry| {
                let target = fs::read_link(entry.path()).ok()?;
                let inode = target
                    .to_str()?
                    .strip_prefix("socket:[")?
                    .strip_suffix(']')?
                    .parse::<u64>()
                    .ok()?;
                self.sockets.get(&inode).copied()
            })
            .collect();
        found.sort_unstable();
        found.dedup();
        found
    }
}

/// 解析 Linux `/proc/sys/net/ipv4/ip_local_port_range`（兩個以空白分隔的正整數，端點自動排序）。
pub(super) fn parse_ephemeral_port_range(text: &str) -> Option<(u16, u16)> {
    let mut parts = text.split_whitespace();
    let first: i64 = parts.next()?.parse().ok()?;
    let second: i64 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    super::normalize_ephemeral_port_range(first, second)
}

pub fn ephemeral_port_range() -> Option<(u16, u16)> {
    let text = read_bounded_text(Path::new("/proc/sys/net/ipv4/ip_local_port_range"), 256).ok()?;
    parse_ephemeral_port_range(&text)
}

fn parse_mac_address(text: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(6);
    for part in text.trim().split(':') {
        if part.len() != 2 {
            return None;
        }
        out.push(u8::from_str_radix(part, 16).ok()?);
    }
    is_valid_hardware_id(&out).then_some(out)
}

/// 透過 `/sys/class/net/<name>` 核對該介面為真實乙太硬體（非橋接、非純軟體虛擬裝置）並讀出硬體識別。
fn linux_physical_hardware_id(name: &str) -> Option<Vec<u8>> {
    let base = Path::new("/sys/class/net").join(name);
    // 排除橋接介面。
    if base.join("bridge").exists() {
        return None;
    }
    // 須具實體硬體裝置 symlink，排除純軟體虛擬／容器介面。
    if fs::symlink_metadata(base.join("device")).is_err() {
        return None;
    }
    // ARPHRD_ETHER = 1。
    let ty = read_bounded_text(&base.join("type"), 32).ok()?;
    if ty.trim() != "1" {
        return None;
    }
    let mac = read_bounded_text(&base.join("address"), 64).ok()?;
    parse_mac_address(&mac)
}

/// Linux `/proc/net/if_inet6` 位址旗標（`<linux/if_addr.h>`）：排除暫時性（privacy）、已棄用、DAD 失敗與試探中位址。
const IFA_F_TEMPORARY: u32 = 0x01;
const IFA_F_DADFAILED: u32 = 0x08;
const IFA_F_DEPRECATED: u32 = 0x20;
const IFA_F_TENTATIVE: u32 = 0x40;
const LINUX_UNSTABLE_IPV6_FLAGS: u32 =
    IFA_F_TEMPORARY | IFA_F_DADFAILED | IFA_F_DEPRECATED | IFA_F_TENTATIVE;

/// 解析 `/proc/net/if_inet6` 內容，回傳所有不穩定（暫時性／已棄用／試探中／DAD 失敗）的 `(介面名稱, IPv6)` 集合。
fn parse_proc_if_inet6_unstable(content: &str) -> BTreeSet<(String, Ipv6Addr)> {
    let mut unstable = BTreeSet::new();
    for line in content.lines() {
        let mut cols = line.split_whitespace();
        let (Some(hex_ip), Some(_idx), Some(_plen), Some(_scope), Some(hex_flags), Some(ifname)) = (
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
            cols.next(),
        ) else {
            continue;
        };
        if hex_ip.len() != 32 {
            continue;
        }
        let Ok(flags) = u32::from_str_radix(hex_flags, 16) else {
            continue;
        };
        if (flags & LINUX_UNSTABLE_IPV6_FLAGS) == 0 {
            continue;
        }
        let mut octets = [0u8; 16];
        let mut ok = true;
        for (i, slot) in octets.iter_mut().enumerate() {
            match u8::from_str_radix(&hex_ip[i * 2..i * 2 + 2], 16) {
                Ok(b) => *slot = b,
                Err(_) => {
                    ok = false;
                    break;
                }
            }
        }
        if ok {
            unstable.insert((ifname.to_string(), Ipv6Addr::from(octets)));
        }
    }
    unstable
}

fn read_linux_unstable_ipv6_addrs() -> BTreeSet<(String, Ipv6Addr)> {
    match read_bounded_text(Path::new("/proc/net/if_inet6"), 256 * 1024) {
        Ok(text) => parse_proc_if_inet6_unstable(&text),
        Err(_) => BTreeSet::new(),
    }
}

/// 枚舉 Linux 上啟用中、可多播的實體 LAN 介面（排除回環、VPN、隧道、橋接、虛擬介面與不穩定 IPv6 位址）。
pub fn physical_lan_interfaces() -> Vec<PhysicalInterface> {
    struct Accum {
        index: u32,
        hardware_id: Vec<u8>,
        addrs: BTreeSet<NetworkAddr>,
    }

    let unstable_v6 = read_linux_unstable_ipv6_addrs();
    let mut head: *mut libc::ifaddrs = ptr::null_mut();
    // SAFETY：`head` 為有效指標，成功後必呼叫 `freeifaddrs` 釋放。
    if unsafe { libc::getifaddrs(&mut head) } != 0 || head.is_null() {
        return Vec::new();
    }

    let mut map: BTreeMap<String, Accum> = BTreeMap::new();
    let mut rejected: BTreeSet<String> = BTreeSet::new();
    let mut cur = head;
    while !cur.is_null() {
        // SAFETY：`cur` 位於 `getifaddrs` 回傳的合法鏈結串列內。
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;

        if ifa.ifa_name.is_null() || ifa.ifa_addr.is_null() {
            continue;
        }
        // SAFETY：`ifa_name` 為系統保證的 NUL 結尾字串。
        let Ok(name) = unsafe { CStr::from_ptr(ifa.ifa_name) }.to_str() else {
            continue;
        };
        if rejected.contains(name) {
            continue;
        }
        if is_virtual_or_tunnel_name(name) {
            rejected.insert(name.to_string());
            continue;
        }
        let flags = ifa.ifa_flags as i32;
        let required = libc::IFF_UP | libc::IFF_RUNNING | libc::IFF_MULTICAST;
        let forbidden = libc::IFF_LOOPBACK | libc::IFF_POINTOPOINT;
        if (flags & required) != required || (flags & forbidden) != 0 {
            continue;
        }

        if !map.contains_key(name) {
            // SAFETY：`ifa_name` 以 NUL 結尾。
            let if_index = unsafe { libc::if_nametoindex(ifa.ifa_name) };
            let Some(hardware_id) = (if_index > 0)
                .then(|| linux_physical_hardware_id(name))
                .flatten()
            else {
                rejected.insert(name.to_string());
                continue;
            };
            map.insert(
                name.to_string(),
                Accum {
                    index: if_index,
                    hardware_id,
                    addrs: BTreeSet::new(),
                },
            );
        }

        let Some(entry) = map.get_mut(name) else {
            continue;
        };
        // SAFETY：`ifa_addr` 非空。
        let family = unsafe { i32::from((*ifa.ifa_addr).sa_family) };
        match family {
            libc::AF_INET => {
                // SAFETY：`sa_family == AF_INET` 時 `ifa_addr` 指向 `sockaddr_in`。
                let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                let ip = IpAddr::V4(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)));
                if is_usable_unicast(ip) {
                    entry.addrs.insert(NetworkAddr { ip, scope_id: 0 });
                }
            }
            libc::AF_INET6 => {
                // SAFETY：`sa_family == AF_INET6` 時 `ifa_addr` 指向 `sockaddr_in6`。
                let sin6 = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in6) };
                let v6 = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
                if unstable_v6.contains(&(name.to_string(), v6)) {
                    continue;
                }
                let ip = IpAddr::V6(v6);
                if is_usable_unicast(ip) {
                    let scope_id = if sin6.sin6_scope_id != 0 {
                        sin6.sin6_scope_id
                    } else if v6.is_unicast_link_local() {
                        entry.index
                    } else {
                        0
                    };
                    entry.addrs.insert(NetworkAddr { ip, scope_id });
                }
            }
            _ => {}
        }
    }

    // SAFETY：成對釋放 `getifaddrs` 配置的鏈結串列。
    unsafe { libc::freeifaddrs(head) };

    let mut out: Vec<PhysicalInterface> = map
        .into_iter()
        .filter(|(_, accum)| !accum.addrs.is_empty())
        .map(|(name, accum)| PhysicalInterface {
            name,
            index: accum.index,
            hardware_id: accum.hardware_id,
            addrs: accum.addrs.into_iter().collect(),
        })
        .collect();
    out.sort_by(|a, b| a.index.cmp(&b.index).then_with(|| a.name.cmp(&b.name)));
    out
}

/// 枚舉 Linux 上已啟用（`IFF_UP`）且非回環介面的 IPv4 位址與介面名稱（含實體網卡與 Tailscale 等隧道介面）。
pub fn active_ipv4_interfaces() -> Vec<(String, Ipv4Addr)> {
    let mut head: *mut libc::ifaddrs = ptr::null_mut();
    // SAFETY：`head` 為有效指標，成功後必呼叫 `freeifaddrs` 釋放。
    if unsafe { libc::getifaddrs(&mut head) } != 0 || head.is_null() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut cur = head;
    while !cur.is_null() {
        // SAFETY：`cur` 位於 `getifaddrs` 回傳的合法鏈結串列內。
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;
        if ifa.ifa_name.is_null() || ifa.ifa_addr.is_null() {
            continue;
        }
        let flags = ifa.ifa_flags as i32;
        if (flags & libc::IFF_UP) == 0 || (flags & libc::IFF_LOOPBACK) != 0 {
            continue;
        }
        // SAFETY：`ifa_addr` 非空。
        if unsafe { i32::from((*ifa.ifa_addr).sa_family) } != libc::AF_INET {
            continue;
        }
        // SAFETY：`ifa_name` 為系統保證的 NUL 結尾字串。
        let Ok(name) = unsafe { CStr::from_ptr(ifa.ifa_name) }.to_str() else {
            continue;
        };
        // SAFETY：`sa_family == AF_INET` 時 `ifa_addr` 指向 `sockaddr_in`。
        let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
        out.push((name.to_string(), ip));
    }
    // SAFETY：成對釋放 `getifaddrs` 配置的鏈結串列。
    unsafe { libc::freeifaddrs(head) };
    out
}

/// 透過 `SO_BINDTODEVICE` 限制 socket 僅接受來自選定介面的流量；無權限時直接回錯，絕不靜默降級。
pub fn bind_socket_to_interface(
    fd: RawFd,
    _is_ipv6: bool,
    if_name: &str,
    _if_index: u32,
) -> io::Result<()> {
    if if_name.is_empty() || if_name.len() >= libc::IFNAMSIZ {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid interface name",
        ));
    }
    let c_name = CString::new(if_name)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "interface name contains nul"))?;
    let bytes = c_name.as_bytes_with_nul();
    // SAFETY：`bytes` 為有效的 NUL 結尾介面名稱切片。
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            bytes.as_ptr() as *const libc::c_void,
            bytes.len() as libc::socklen_t,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// Linux 核心在設 `SO_REUSEADDR` 時對監聽中的萬用位址仍嚴格回報 `EADDRINUSE`，不需額外掃描。
pub fn same_uid_wildcard_listening(_port: u16, _is_ipv6: bool) -> io::Result<bool> {
    Ok(false)
}

fn clock_duration(clock_id: libc::clockid_t) -> Option<Duration> {
    let mut ts = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY：`ts` 為有效的可寫 `timespec`。
    if unsafe { libc::clock_gettime(clock_id, &mut ts) } != 0 || ts.tv_sec < 0 || ts.tv_nsec < 0 {
        return None;
    }
    Some(Duration::new(ts.tv_sec as u64, ts.tv_nsec as u32))
}

/// Linux 休眠累計時間差：`CLOCK_BOOTTIME - CLOCK_MONOTONIC`（不訂閱 logind、不增 D-Bus）。
pub fn sleep_clock_delta() -> Option<Duration> {
    let boot = clock_duration(libc::CLOCK_BOOTTIME)?;
    let mono = clock_duration(libc::CLOCK_MONOTONIC)?;
    Some(boot.saturating_sub(mono))
}

/// 非阻塞 Linux `NETLINK_ROUTE` 介面與位址變更事件監聽器（訂閱 `RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR`）。
pub struct NetlinkRouteSocket {
    fd: OwnedFd,
}

impl NetlinkRouteSocket {
    pub fn open() -> io::Result<Self> {
        // SAFETY：建立非阻塞且具 close-on-exec 的 NETLINK_ROUTE 原始套接字。
        let raw = unsafe {
            libc::socket(
                libc::AF_NETLINK,
                libc::SOCK_RAW | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                libc::NETLINK_ROUTE,
            )
        };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：`raw` 為剛由 `socket` 建立的合法擁有描述子。
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };

        // SAFETY：`sockaddr_nl` 全由整數欄位組成，全零為合法初值。
        let mut addr: libc::sockaddr_nl = unsafe { mem::zeroed() };
        addr.nl_family = libc::AF_NETLINK as libc::sa_family_t;
        addr.nl_groups =
            (libc::RTMGRP_LINK | libc::RTMGRP_IPV4_IFADDR | libc::RTMGRP_IPV6_IFADDR) as u32;

        // SAFETY：`addr` 大小與指標皆合法。
        let rc = unsafe {
            libc::bind(
                fd.as_raw_fd(),
                &addr as *const libc::sockaddr_nl as *const libc::sockaddr,
                mem::size_of::<libc::sockaddr_nl>() as libc::socklen_t,
            )
        };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { fd })
    }

    /// 非阻塞排空目前所有待讀 netlink 訊息；若包含 link 或位址異動事件回傳 `Ok(true)`。
    pub fn drain_relevant_events(&self) -> io::Result<bool> {
        let mut buf = [0u8; 8192];
        let mut relevant = false;
        loop {
            // SAFETY：`buf` 為有效可寫緩衝區，長度照實傳入。
            let n = unsafe {
                libc::recv(
                    self.fd.as_raw_fd(),
                    buf.as_mut_ptr() as *mut libc::c_void,
                    buf.len(),
                    libc::MSG_DONTWAIT,
                )
            };
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::WouldBlock {
                    return Ok(relevant);
                }
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(err);
            }
            if n == 0 {
                return Ok(relevant);
            }
            if parse_netlink_has_link_or_addr_event(&buf[..n as usize]) {
                relevant = true;
            }
        }
    }
}

impl AsRawFd for NetlinkRouteSocket {
    fn as_raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }
}

impl AsFd for NetlinkRouteSocket {
    fn as_fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}

/// 解析 netlink 封包緩衝區是否含 `RTM_NEWLINK`／`RTM_DELLINK`／`RTM_NEWADDR`／`RTM_DELADDR`。
pub(super) fn parse_netlink_has_link_or_addr_event(buf: &[u8]) -> bool {
    let hdr_size = mem::size_of::<libc::nlmsghdr>();
    let mut offset = 0usize;
    while offset + hdr_size <= buf.len() {
        // SAFETY：長度已驗證涵蓋整個 `nlmsghdr`，以 `read_unaligned` 安全讀取。
        let hdr = unsafe { ptr::read_unaligned(buf[offset..].as_ptr() as *const libc::nlmsghdr) };
        let msg_len = hdr.nlmsg_len as usize;
        if msg_len < hdr_size || offset + msg_len > buf.len() {
            break;
        }
        if matches!(
            hdr.nlmsg_type,
            libc::RTM_NEWLINK | libc::RTM_DELLINK | libc::RTM_NEWADDR | libc::RTM_DELADDR
        ) {
            return true;
        }
        // NLMSG_ALIGN(len) = (len + 3) & !3。
        let aligned = (msg_len + 3) & !3;
        if aligned == 0 {
            break;
        }
        offset = offset.saturating_add(aligned);
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stat_lines_are_read_after_the_command_name() {
        // 命令名稱裡有空白與括號，從最後一個右括號之後數。
        let stat = "4242 (node (vite) x) S 4200 4242 4200 34816 4242 4194560 1 0 0 0 120 30 0 0 20 0 7 0 98765 1000000 2560 18446744073709551615";
        assert_eq!(
            parse_stat(4242, stat),
            Some(Stat {
                pid: 4242,
                state: 'S',
                ppid: 4200,
                sid: 4200,
                tpgid: 4242,
                ticks: 150,
                start: 98765,
                pages: 2560,
            })
        );
        assert_eq!(parse_stat(1, "garbage"), None);
    }

    #[test]
    fn the_machine_line_counts_busy_and_idle_ticks() {
        let text = "cpu  100 5 50 800 20 3 2 0 0 0\ncpu0 50 2 25 400 10 1 1 0 0 0\ncpu1 50 3 25 400 10 2 1 0 0 0\nintr 1 2 3\nbtime 1700000000\n";
        assert_eq!(
            parse_machine(text),
            Some(Machine {
                total: 980,
                idle: 820,
                boot: 1_700_000_000,
                cores: 2,
            })
        );
        assert_eq!(parse_machine(""), None);
        let memory = "MemTotal:       16000000 kB\nMemFree:  100 kB\nMemAvailable:    6000000 kB\n";
        assert_eq!(
            parse_memory(memory),
            Some((16_000_000 * 1024, 6_000_000 * 1024))
        );
    }

    #[test]
    fn open_files_say_which_are_written() {
        let dir = tempfile::tempdir().unwrap();
        let read = dir.path().join("read.txt");
        let write = dir.path().join("write.log");
        fs::write(&read, "x").unwrap();
        let _reading = fs::File::open(&read).unwrap();
        let _writing = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&write)
            .unwrap();
        let files = open_files(std::process::id(), &|path| path.starts_with(dir.path()));
        assert_eq!(files.len(), 2, "只留下這個資料夾裡的");
        let mode = |path: &Path| {
            files
                .iter()
                .find(|(file, _)| file == path)
                .map(|(_, write)| *write)
        };
        assert_eq!(mode(&read), Some(false));
        assert_eq!(mode(&write), Some(true));
    }

    #[test]
    fn meminfo_parsing_separates_machine_page_clamping_from_strict_guard_validation() {
        let valid = "MemTotal:        6062092 kB\nMemFree:          146984 kB\nMemAvailable:    2764512 kB\nBuffers:           35996 kB\n";
        assert_eq!(
            parse_memory(valid),
            Some((6_062_092 * 1024, 2_764_512 * 1024))
        );
        assert_eq!(
            parse_memory_strict(valid),
            Some((6_062_092 * 1024, 2_764_512 * 1024))
        );

        // 缺少 MemAvailable 時兩者皆回傳 None，不得拿 MemFree 或 0 替代。
        let missing_available = "MemTotal:        6062092 kB\nMemFree:          146984 kB\n";
        assert_eq!(parse_memory(missing_available), None);
        assert_eq!(parse_memory_strict(missing_available), None);

        // 虛擬化 meminfo 若出現 available > total（如 LXCFS）：
        // 「本机」頁的 parse_memory 比照 macOS 夾成總量避免整欄消失；記憶體保護嚴格版回傳 None。
        let over_total = "MemTotal: 1000 kB\nMemAvailable: 2000 kB\n";
        assert_eq!(parse_memory(over_total), Some((1000 * 1024, 1000 * 1024)));
        assert_eq!(parse_memory_strict(over_total), None);

        // MemTotal 為 0 或單位異常時，嚴格版回傳 None；「本机」頁對 MemTotal: 0 仍維持原寬鬆行為。
        assert_eq!(
            parse_memory("MemTotal: 0 kB\nMemAvailable: 0 kB\n"),
            Some((0, 0))
        );
        assert_eq!(
            parse_memory_strict("MemTotal: 0 kB\nMemAvailable: 0 kB\n"),
            None
        );
        assert_eq!(
            parse_memory_strict("MemTotal: 1000 MB\nMemAvailable: 500 kB\n"),
            None
        );

        // 驗證有限大小讀取：區分檔案不存在（Missing）與超過上限（Invalid）。
        let dir = tempfile::tempdir().unwrap();
        let missing_path = dir.path().join("no-such-file");
        assert_eq!(
            read_bounded_text(&missing_path, 128),
            Err(UnavailableReason::Missing)
        );
        let path = dir.path().join("meminfo");
        fs::write(&path, "x".repeat(128)).unwrap();
        assert!(read_bounded_text(&path, 128).is_ok());
        assert_eq!(
            read_bounded_text(&path, 127),
            Err(UnavailableReason::Invalid)
        );
    }

    #[test]
    fn memory_pressure_parsing_reads_some_and_full_avg10_and_rejects_invalid_formats() {
        let valid = "some avg10=25.50 avg60=12.10 avg300=4.00 total=15659485\nfull avg10=10.25 avg60=3.00 avg300=1.00 total=13998736\n";
        assert_eq!(
            parse_memory_pressure(valid),
            Some(MemoryPressure {
                some_avg10: 25.5,
                full_avg10: 10.25,
            })
        );

        // 0% 與 100% 邊界值合法。
        assert_eq!(
            parse_memory_pressure("some avg10=0.00 total=0\nfull avg10=100.00 total=1\n"),
            Some(MemoryPressure {
                some_avg10: 0.0,
                full_avg10: 100.0,
            })
        );

        // 缺 full 行、缺 avg10、越界、NaN、重複行或未知前綴皆回傳 None。
        assert_eq!(parse_memory_pressure(""), None);
        assert_eq!(parse_memory_pressure("some avg10=10.00 total=1\n"), None);
        assert_eq!(
            parse_memory_pressure("some avg60=10.00\nfull avg10=5.00\n"),
            None
        );
        assert_eq!(
            parse_memory_pressure("some avg10=101.00\nfull avg10=5.00\n"),
            None
        );
        assert_eq!(
            parse_memory_pressure("some avg10=-0.10\nfull avg10=5.00\n"),
            None
        );
        assert_eq!(
            parse_memory_pressure("some avg10=NaN\nfull avg10=5.00\n"),
            None
        );
        assert_eq!(
            parse_memory_pressure("some avg10=1.0\nsome avg10=2.0\nfull avg10=0.0\n"),
            None
        );
        assert_eq!(
            parse_memory_pressure("other avg10=1.0\nfull avg10=0.0\n"),
            None
        );
    }

    #[test]
    fn linux_ephemeral_port_range_parsing_sorts_endpoints_and_rejects_bad_input() {
        assert_eq!(
            parse_ephemeral_port_range("32768\t60999\n"),
            Some((32768, 60999))
        );
        assert_eq!(
            parse_ephemeral_port_range(" 60999   32768 "),
            Some((32768, 60999))
        );
        assert_eq!(parse_ephemeral_port_range(""), None);
        assert_eq!(parse_ephemeral_port_range("32768"), None);
        assert_eq!(parse_ephemeral_port_range("32768 60999 61000"), None);
        assert_eq!(parse_ephemeral_port_range("0 60999"), None);
        assert_eq!(parse_ephemeral_port_range("32768 65536"), None);
        assert_eq!(parse_ephemeral_port_range("abc 60999"), None);
    }

    #[test]
    fn linux_mac_netlink_and_sleep_clock_helpers_work() {
        assert_eq!(
            parse_mac_address("aa:bb:cc:dd:ee:ff\n"),
            Some(vec![0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        );
        assert_eq!(parse_mac_address("00:00:00:00:00:00"), None);
        assert_eq!(parse_mac_address("ff:ff:ff:ff:ff:ff"), None);
        assert_eq!(parse_mac_address("bad"), None);

        // 構造合成的 RTM_NEWADDR netlink 標頭驗證解析。
        let hdr = libc::nlmsghdr {
            nlmsg_len: mem::size_of::<libc::nlmsghdr>() as u32,
            nlmsg_type: libc::RTM_NEWADDR,
            nlmsg_flags: 0,
            nlmsg_seq: 1,
            nlmsg_pid: 0,
        };
        let bytes = unsafe {
            std::slice::from_raw_parts(
                &hdr as *const libc::nlmsghdr as *const u8,
                mem::size_of::<libc::nlmsghdr>(),
            )
        };
        assert!(parse_netlink_has_link_or_addr_event(bytes));

        let noop_hdr = libc::nlmsghdr {
            nlmsg_type: libc::NLMSG_NOOP as u16,
            ..hdr
        };
        let noop_bytes = unsafe {
            std::slice::from_raw_parts(
                &noop_hdr as *const libc::nlmsghdr as *const u8,
                mem::size_of::<libc::nlmsghdr>(),
            )
        };
        assert!(!parse_netlink_has_link_or_addr_event(noop_bytes));

        assert!(sleep_clock_delta().is_some());
        let nl = NetlinkRouteSocket::open().expect("Linux 應可開啟 NETLINK_ROUTE 監聽");
        // 主機背景可能隨時產生 IPv6 RA 或容器介面事件，僅驗證非阻塞排空不會報錯。
        assert!(nl.drain_relevant_events().is_ok());
    }

    #[test]
    fn linux_ipv6_filter_excludes_temporary_deprecated_and_tentative_addresses() {
        let sample = "\
20010db8000000000000000000000001 02 40 00 80 eth0\n\
20010db8000000000000000000000002 02 40 00 01 eth0\n\
20010db8000000000000000000000003 02 40 00 20 eth0\n\
20010db8000000000000000000000004 02 40 00 40 eth0\n\
20010db8000000000000000000000005 02 40 00 08 eth0\n\
fe80000000000000021122fffe334455 02 40 20 80 eth0\n";
        let unstable = parse_proc_if_inet6_unstable(sample);
        assert!(
            !unstable.contains(&("eth0".into(), "2001:db8::1".parse().unwrap())),
            "永久穩定位址（0x80）必須保留"
        );
        assert!(
            !unstable.contains(&("eth0".into(), "fe80::211:22ff:fe33:4455".parse().unwrap())),
            "穩定 link-local 位址必須保留"
        );
        assert!(unstable.contains(&("eth0".into(), "2001:db8::2".parse().unwrap())));
        assert!(unstable.contains(&("eth0".into(), "2001:db8::3".parse().unwrap())));
        assert!(unstable.contains(&("eth0".into(), "2001:db8::4".parse().unwrap())));
        assert!(unstable.contains(&("eth0".into(), "2001:db8::5".parse().unwrap())));
    }
}
