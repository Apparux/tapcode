//! Windows 的平台層。還沒接上 Win32 的部分讀不到（跟 other.rs 一樣：清單是空的、問不到的回 `None`），用到它的
//! 功能照有就顯示、沒有就不顯示；終端、對話與審批照常。
//!
//! 已接上的：
//! - 程序在不在（`alive`）與執行檔名稱（`name`）：以最低的查詢權限（`PROCESS_QUERY_LIMITED_INFORMATION`）開啟那個
//!   PID，只看結束碼與執行檔的路徑，不讀它的記憶體、命令列或環境變數。
//! - 整台的 CPU 與記憶體（`cpu`、`memory`）：`GetSystemTimes`、`GlobalMemoryStatusEx`，不碰別的程序。
//! - 執行內核自己的 CPU、記憶體與啟動時間（`process` 只回自己）：`GetProcessTimes`、`K32GetProcessMemoryInfo`。
//!   會話開的程序（每個會話的 Job Object 裡的）由 job.rs 照同樣的方式讀，「本机」頁照它列；不在 Tap-Code 的 Job
//!   裡的程序不讀這些。
//! - 在聽的連接埠（`Listening`）：`GetExtendedTcpTable(TCP_TABLE_OWNER_PID_LISTENER)`（IPv4 與 IPv6）。
//!
//! 還沒接上、刻意不做的：整台的程序清單、父程序與命令列、環境變數（要讀別的程序的 PEB），所以 `processes`
//! 是空的、`args` 與 `env_var` 回 `None`。之後照下列 API 補上，呼叫端不用改：
//! - 開機時間：`GetTickCount64`。
//! - 開著的檔案：Restart Manager。
//! - 網路介面：`GetAdaptersAddresses`。

use super::{Cpu, MemoryGuardRead, MemoryPressure, PhysicalInterface, Proc};
use std::{
    collections::HashMap,
    ffi::OsString,
    io,
    mem::{offset_of, size_of},
    os::windows::ffi::OsStringExt,
    path::{Path, PathBuf},
    ptr::null_mut,
    time::Duration,
};
use windows_sys::Win32::{
    Foundation::{
        CloseHandle, GetLastError, ERROR_ACCESS_DENIED, ERROR_INSUFFICIENT_BUFFER, ERROR_MORE_DATA,
        ERROR_SUCCESS, FILETIME, HANDLE, STILL_ACTIVE,
    },
    NetworkManagement::IpHelper::{
        GetExtendedTcpTable, MIB_TCP6ROW_OWNER_PID, MIB_TCP6TABLE_OWNER_PID, MIB_TCPROW_OWNER_PID,
        MIB_TCPTABLE_OWNER_PID, TCP_TABLE_OWNER_PID_LISTENER,
    },
    Networking::WinSock::{AF_INET, AF_INET6},
    System::{
        ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS},
        Registry::{
            RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER,
            HKEY_LOCAL_MACHINE, KEY_READ, REG_EXPAND_SZ, REG_SZ,
        },
        SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX},
        Threading::{
            GetExitCodeProcess, GetProcessTimes, GetSystemTimes, OpenProcess,
            QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
        },
    },
};

/// FILETIME（100 奈秒為單位）換成一個數。
fn ticks(time: FILETIME) -> u64 {
    u64::from(time.dwHighDateTime) << 32 | u64::from(time.dwLowDateTime)
}

/// FILETIME 的起點（1601-01-01）到 Unix 紀元的毫秒數。
const EPOCH_MS: u64 = 11_644_473_600_000;

/// 以最低的查詢權限開著的程序（用完就關）。
pub(super) struct Queried(HANDLE);

impl Queried {
    /// 開不了時傳回 `Err(是不是因為沒有權限)`：沒有這個程序、PID 不對時是 `false`。
    pub(super) fn open(pid: u32) -> Result<Self, bool> {
        // SAFETY：只要查詢的權限、不繼承；傳回的程序代碼由 `Drop` 關掉。
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle.is_null() {
            // SAFETY：讀這條執行緒上一個 Win32 錯誤碼。
            return Err(unsafe { GetLastError() } == ERROR_ACCESS_DENIED);
        }
        Ok(Self(handle))
    }

    pub(super) fn handle(&self) -> HANDLE {
        self.0
    }

    /// 還沒結束：結束碼還是 STILL_ACTIVE。自己用 259 當結束碼結束的程序也會被當成還在（Windows 的限制；
    /// 要分得出來得多要 SYNCHRONIZE 權限。自己開的 CLI 照拿著的程序代碼等，不受影響，見 `process::Child`）。
    pub(super) fn running(&self) -> bool {
        let mut code = 0u32;
        // SAFETY：程序代碼是開著的，結束碼只寫進 `code`。
        let ok = unsafe { GetExitCodeProcess(self.0, &mut code) } != 0;
        ok && code == STILL_ACTIVE as u32
    }

    /// 執行檔的完整路徑。
    fn image(&self) -> Option<PathBuf> {
        let mut buffer = vec![0u16; 32 * 1024];
        let mut length = buffer.len() as u32;
        // SAFETY：緩衝區有 `length` 個 u16，成功時 `length` 改成實際寫入的長度（不含結尾的 0）。
        let ok = unsafe {
            QueryFullProcessImageNameW(self.0, PROCESS_NAME_WIN32, buffer.as_mut_ptr(), &mut length)
        } != 0;
        ok.then(|| PathBuf::from(OsString::from_wide(&buffer[..length as usize])))
    }

    /// 啟動的時間點（FILETIME）與用掉的 CPU（核心＋使用者，100 奈秒）。只要查詢的權限。
    pub(super) fn times(&self) -> Option<(u64, u64)> {
        let zero = FILETIME {
            dwLowDateTime: 0,
            dwHighDateTime: 0,
        };
        let (mut created, mut exited, mut kernel, mut user) = (zero, zero, zero, zero);
        // SAFETY：程序代碼是開著的，結果只寫進這四個欄位。
        let ok =
            unsafe { GetProcessTimes(self.0, &mut created, &mut exited, &mut kernel, &mut user) }
                != 0;
        ok.then(|| (ticks(created), ticks(kernel) + ticks(user)))
    }

    /// 常駐記憶體（工作集，位元組）；讀不到時是 0。
    fn resident(&self) -> u64 {
        // SAFETY：純資料的結構，全為 0 是合法的值。
        let mut counters: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
        counters.cb = size;
        // SAFETY：程序代碼是開著的，結果只寫進 `counters`。
        if unsafe { K32GetProcessMemoryInfo(self.0, &mut counters, size) } == 0 {
            return 0;
        }
        counters.WorkingSetSize as u64
    }

    /// 這個程序的讀數（Windows 沒有工作階段與殭屍程序；父程序不讀，`ppid`、`sid` 是 0）。已經結束的不算。
    pub(super) fn proc(&self, pid: u32) -> Option<Proc> {
        if !self.running() {
            return None;
        }
        let (start, cpu) = self.times()?;
        Some(Proc {
            pid,
            ppid: 0,
            sid: 0,
            zombie: false,
            cpu,
            start,
            since: (start / 10_000).saturating_sub(EPOCH_MS),
            memory: self.resident(),
        })
    }
}

impl Drop for Queried {
    fn drop(&mut self) {
        // SAFETY：關掉 `open` 開的程序代碼，只關一次。
        unsafe { CloseHandle(self.0) };
    }
}

pub fn processes() -> Vec<Proc> {
    Vec::new()
}

/// 只回執行內核自己（「本机」頁的執行內核那一列）；別的程序不讀（會話開的照各自的 Job 讀，見 job.rs）。
pub fn process(pid: u32) -> Option<Proc> {
    if pid != std::process::id() {
        return None;
    }
    Queried::open(pid).ok()?.proc(pid)
}

/// 整台的 CPU：所有核心加起來的閒著、核心、使用者時間（核心時間裡含閒著的）；單位跟 `Proc::cpu` 一樣是 100 奈秒。
pub fn cpu() -> Option<Cpu> {
    let zero = FILETIME {
        dwLowDateTime: 0,
        dwHighDateTime: 0,
    };
    let (mut idle, mut kernel, mut user) = (zero, zero, zero);
    // SAFETY：結果只寫進這三個欄位。
    if unsafe { GetSystemTimes(&mut idle, &mut kernel, &mut user) } == 0 {
        return None;
    }
    Some(Cpu {
        total: ticks(kernel) + ticks(user),
        idle: ticks(idle),
        cores: std::thread::available_parallelism().map_or(1, |count| count.get() as u32),
    })
}

/// 實體記憶體：一共的與還能用的。
pub fn memory() -> Option<(u64, u64)> {
    // SAFETY：純資料的結構，全為 0 是合法的值；`dwLength` 照規定先填好。
    let mut status: MEMORYSTATUSEX = unsafe { std::mem::zeroed() };
    status.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
    // SAFETY：結果只寫進 `status`。
    if unsafe { GlobalMemoryStatusEx(&mut status) } == 0 {
        return None;
    }
    Some((status.ullTotalPhys, status.ullAvailPhys))
}

pub fn memory_guard_supported() -> bool {
    false
}

pub fn memory_watermark() -> MemoryGuardRead<(u64, u64)> {
    MemoryGuardRead::Unsupported
}

pub fn memory_pressure() -> MemoryGuardRead<MemoryPressure> {
    MemoryGuardRead::Unsupported
}

pub fn boottime() -> Option<Duration> {
    None
}

pub fn boot_id() -> Option<String> {
    None
}

pub fn load() -> Vec<f64> {
    Vec::new()
}

pub fn args(_pid: u32) -> Option<Vec<String>> {
    None
}

/// 執行檔的名稱，不含 `.exe`（跟 Linux 的 comm 一樣比對，例如 `claude`）；已經結束的不算。
pub fn name(pid: u32) -> Option<String> {
    let process = Queried::open(pid).ok()?;
    if !process.running() {
        return None;
    }
    let image = process.image()?;
    let stem = image.file_stem()?.to_string_lossy().into_owned();
    Some(stem)
}

pub fn env_var(_pid: u32, _key: &str) -> Option<String> {
    None
}

pub fn open_files(_pid: u32, _keep: &dyn Fn(&Path) -> bool) -> Vec<(PathBuf, bool)> {
    Vec::new()
}

pub fn foreground_group(_pid: u32) -> Option<u32> {
    None
}

pub fn hostname() -> Option<String> {
    std::env::var("COMPUTERNAME").ok()
}

/// 程序還在不在：開得了而且還沒結束。沒有權限開的（別的使用者、受保護的程序）一定還在（跟 macOS 的
/// `kill(pid, 0)` 回 EPERM 一樣算還在）；沒有這個 PID 的不在。
pub fn alive(pid: u32) -> bool {
    match Queried::open(pid) {
        Ok(process) => process.running(),
        Err(denied) => denied,
    }
}

pub fn own_usage() -> Option<(Duration, u64)> {
    None
}

pub fn ephemeral_port_range() -> Option<(u16, u16)> {
    None
}

pub fn physical_lan_interfaces() -> Vec<PhysicalInterface> {
    Vec::new()
}

pub fn active_ipv4_interfaces() -> Vec<(String, std::net::Ipv4Addr)> {
    use std::net::{IpAddr, Ipv4Addr, SocketAddrV4, UdpSocket};
    const PROBES: &[(&str, [u8; 4])] = &[
        ("lan", [192, 0, 2, 1]),
        ("lan", [192, 168, 1, 1]),
        ("lan", [10, 0, 0, 1]),
        ("lan", [172, 16, 0, 1]),
        ("tailscale", [100, 100, 100, 100]),
    ];
    let mut out = Vec::new();
    for &(label, octets) in PROBES {
        let Ok(sock) = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)) else {
            continue;
        };
        let target = SocketAddrV4::new(Ipv4Addr::from(octets), 80);
        if sock.connect(target).is_ok() {
            if let Ok(local) = sock.local_addr() {
                if let IpAddr::V4(v4) = local.ip() {
                    out.push((label.to_string(), v4));
                }
            }
        }
    }
    out
}

pub fn same_uid_wildcard_listening(_port: u16, _is_ipv6: bool) -> io::Result<bool> {
    Ok(false)
}

/// 路徑的 8.3 短名稱（只問檔案系統自己的路徑，不碰別的程序）；檔案系統沒有短名稱、問不到時是 `None`。
pub fn short_path(path: &Path) -> Option<PathBuf> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::GetShortPathNameW;
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut buffer = vec![0u16; 1024];
    // SAFETY：名稱結尾有 0；結果只寫進 `buffer`，長度照它的大小。
    let length =
        unsafe { GetShortPathNameW(wide.as_ptr(), buffer.as_mut_ptr(), buffer.len() as u32) };
    if length == 0 || length as usize >= buffer.len() {
        return None;
    }
    Some(PathBuf::from(OsString::from_wide(
        &buffer[..length as usize],
    )))
}

pub fn drives() -> Vec<PathBuf> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{GetDriveTypeW, GetLogicalDrives};
    // winbase.h：0 是看不出類型、1 是代號不存在；5 是光碟機，多半沒放光碟，點進去只會讀不到。只看代號與類型，
    // 不碰磁碟本身，避免喚醒睡著的外接碟或等網路磁碟。
    const DRIVE_UNKNOWN: u32 = 0;
    const DRIVE_NO_ROOT_DIR: u32 = 1;
    const DRIVE_CDROM: u32 = 5;
    // SAFETY：沒有參數，只回代號的位元遮罩。
    let mask = unsafe { GetLogicalDrives() };
    (0..26u8)
        .filter(|index| mask & (1 << index) != 0)
        .filter_map(|index| {
            let root = format!("{}:\\", (b'A' + index) as char);
            let wide: Vec<u16> = std::ffi::OsStr::new(&root)
                .encode_wide()
                .chain(Some(0))
                .collect();
            // SAFETY：名稱結尾有 0。
            let kind = unsafe { GetDriveTypeW(wide.as_ptr()) };
            (!matches!(kind, DRIVE_UNKNOWN | DRIVE_NO_ROOT_DIR | DRIVE_CDROM))
                .then(|| PathBuf::from(root))
        })
        .collect()
}

pub fn sleep_clock_delta() -> Option<Duration> {
    None
}

const MACHINE_ENV_SUBKEY: &str = r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment";
const USER_ENV_SUBKEY: &str = "Environment";

struct RegKey(HKEY);

impl Drop for RegKey {
    fn drop(&mut self) {
        // SAFETY：關掉 `RegOpenKeyExW` 成功開啟的登錄機碼，只關一次。
        let _ = unsafe { RegCloseKey(self.0) };
    }
}

fn read_reg_string(root: HKEY, subkey: &str, name: &str) -> Option<String> {
    use std::os::windows::ffi::OsStrExt;
    const MAX_REG_BYTES: u32 = 256 * 1024;

    let subkey_wide: Vec<u16> = std::ffi::OsStr::new(subkey)
        .encode_wide()
        .chain(Some(0))
        .collect();
    let name_wide: Vec<u16> = std::ffi::OsStr::new(name)
        .encode_wide()
        .chain(Some(0))
        .collect();
    let mut raw_key: HKEY = std::ptr::null_mut();
    // SAFETY：subkey_wide 結尾有 0，唯讀開啟，成功時由 `RegKey` 的 `Drop` 關閉。
    let status = unsafe { RegOpenKeyExW(root, subkey_wide.as_ptr(), 0, KEY_READ, &mut raw_key) };
    if status != ERROR_SUCCESS || raw_key.is_null() {
        return None;
    }
    let key = RegKey(raw_key);

    let mut kind: u32 = 0;
    let mut byte_len: u32 = 0;
    // SAFETY：先以空緩衝區詢問位元組長度與型別。
    let status = unsafe {
        RegQueryValueExW(
            key.0,
            name_wide.as_ptr(),
            std::ptr::null(),
            &mut kind,
            std::ptr::null_mut(),
            &mut byte_len,
        )
    };
    if status != ERROR_SUCCESS
        || !matches!(kind, REG_SZ | REG_EXPAND_SZ)
        || byte_len == 0
        || byte_len > MAX_REG_BYTES
    {
        return None;
    }

    for _ in 0..3 {
        let words = (byte_len as usize).div_ceil(2) + 1;
        let mut buf = vec![0u16; words];
        let mut cap = (buf.len() * 2) as u32;
        // SAFETY：`buf` 具有 `cap` 個位元組的可寫空間。
        let status = unsafe {
            RegQueryValueExW(
                key.0,
                name_wide.as_ptr(),
                std::ptr::null(),
                &mut kind,
                buf.as_mut_ptr().cast::<u8>(),
                &mut cap,
            )
        };
        if status == ERROR_MORE_DATA && cap <= MAX_REG_BYTES {
            byte_len = cap;
            continue;
        }
        if status != ERROR_SUCCESS || !matches!(kind, REG_SZ | REG_EXPAND_SZ) {
            return None;
        }
        let used = (cap as usize / 2).min(buf.len());
        let slice = &buf[..used];
        let end = slice.iter().position(|&ch| ch == 0).unwrap_or(slice.len());
        return Some(String::from_utf16_lossy(&slice[..end]));
    }
    None
}

fn lookup_raw_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .filter(|val| !val.is_empty())
        .or_else(|| {
            read_reg_string(HKEY_CURRENT_USER, USER_ENV_SUBKEY, name).filter(|val| !val.is_empty())
        })
        .or_else(|| {
            read_reg_string(HKEY_LOCAL_MACHINE, MACHINE_ENV_SUBKEY, name)
                .filter(|val| !val.is_empty())
        })
}

pub fn live_env(name: &str) -> Option<String> {
    let raw = lookup_raw_env(name)?;
    let expanded = super::expand_windows_env_vars(&raw, lookup_raw_env);
    let trimmed = expanded.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

pub fn registry_path() -> Vec<String> {
    let mut entries = Vec::new();
    for (root, subkey) in [
        (HKEY_LOCAL_MACHINE, MACHINE_ENV_SUBKEY),
        (HKEY_CURRENT_USER, USER_ENV_SUBKEY),
    ] {
        let Some(raw) = read_reg_string(root, subkey, "Path") else {
            continue;
        };
        let expanded = super::expand_windows_env_vars(&raw, lookup_raw_env);
        for part in expanded.split(';') {
            let cleaned = part.trim().trim_matches('"').trim();
            if !cleaned.is_empty() {
                entries.push(cleaned.to_owned());
            }
        }
    }
    entries
}

/// 這台在聽的 TCP 連接埠（`GetExtendedTcpTable` 的 IPv4 與 IPv6 listener 表：PID → 已排序去重的連接埠）。
pub struct Listening {
    by_pid: HashMap<u32, Vec<u16>>,
    fingerprint: Option<Vec<u64>>,
}

fn fetch_tcp_listener_table(af: u32) -> Option<(Vec<u64>, usize)> {
    let mut size: u32 = 0;
    // SAFETY：先以空緩衝區查詢所需位元組數。
    let first = unsafe {
        GetExtendedTcpTable(
            null_mut(),
            &mut size,
            0,
            af,
            TCP_TABLE_OWNER_PID_LISTENER,
            0,
        )
    };
    if first == ERROR_SUCCESS {
        return Some((Vec::new(), 0));
    }
    if first != ERROR_INSUFFICIENT_BUFFER || size == 0 {
        return None;
    }

    for _ in 0..8 {
        let words = (size as usize).div_ceil(8).max(1);
        let mut buf = vec![0u64; words];
        let mut cap = (buf.len() * 8) as u32;
        // SAFETY：`buf` 為 8 位元組對齊且至少具 `cap` 位元組的可寫空間。
        let status = unsafe {
            GetExtendedTcpTable(
                buf.as_mut_ptr().cast(),
                &mut cap,
                0,
                af,
                TCP_TABLE_OWNER_PID_LISTENER,
                0,
            )
        };
        if status == ERROR_SUCCESS {
            let used = (cap as usize).min(buf.len() * 8);
            return Some((buf, used));
        }
        if status == ERROR_INSUFFICIENT_BUFFER && cap > 0 {
            size = cap.max(size.saturating_mul(2));
            continue;
        }
        return None;
    }
    None
}

fn decode_win32_port(raw_local_port: u32) -> Option<u16> {
    let port = u16::from_be((raw_local_port & 0xFFFF) as u16);
    (port != 0).then_some(port)
}

impl Listening {
    pub fn now() -> Self {
        let mut by_pid: HashMap<u32, Vec<u16>> = HashMap::new();
        let mut any_ok = false;

        if let Some((buf, used)) = fetch_tcp_listener_table(u32::from(AF_INET)) {
            any_ok = true;
            let table_offset = offset_of!(MIB_TCPTABLE_OWNER_PID, table);
            if used >= size_of::<u32>() {
                // SAFETY：`buf` 8 位元組對齊且 `used >= 4`。
                let num_entries = unsafe { *buf.as_ptr().cast::<u32>() } as usize;
                let max_rows =
                    used.saturating_sub(table_offset) / size_of::<MIB_TCPROW_OWNER_PID>();
                let count = num_entries.min(max_rows);
                // SAFETY：`table_offset + count * size_of::<MIB_TCPROW_OWNER_PID>() <= used <= buf.len() * 8`。
                let rows_ptr = unsafe {
                    buf.as_ptr()
                        .cast::<u8>()
                        .add(table_offset)
                        .cast::<MIB_TCPROW_OWNER_PID>()
                };
                for idx in 0..count {
                    // SAFETY：`idx < count`，位於有效讀取範圍內。
                    let row = unsafe { std::ptr::read_unaligned(rows_ptr.add(idx)) };
                    if let Some(port) = decode_win32_port(row.dwLocalPort) {
                        by_pid.entry(row.dwOwningPid).or_default().push(port);
                    }
                }
            }
        }

        if let Some((buf, used)) = fetch_tcp_listener_table(u32::from(AF_INET6)) {
            any_ok = true;
            let table_offset = offset_of!(MIB_TCP6TABLE_OWNER_PID, table);
            if used >= size_of::<u32>() {
                // SAFETY：`buf` 8 位元組對齊且 `used >= 4`。
                let num_entries = unsafe { *buf.as_ptr().cast::<u32>() } as usize;
                let max_rows =
                    used.saturating_sub(table_offset) / size_of::<MIB_TCP6ROW_OWNER_PID>();
                let count = num_entries.min(max_rows);
                // SAFETY：`table_offset + count * size_of::<MIB_TCP6ROW_OWNER_PID>() <= used <= buf.len() * 8`。
                let rows_ptr = unsafe {
                    buf.as_ptr()
                        .cast::<u8>()
                        .add(table_offset)
                        .cast::<MIB_TCP6ROW_OWNER_PID>()
                };
                for idx in 0..count {
                    // SAFETY：`idx < count`，位於有效讀取範圍內。
                    let row = unsafe { std::ptr::read_unaligned(rows_ptr.add(idx)) };
                    if let Some(port) = decode_win32_port(row.dwLocalPort) {
                        by_pid.entry(row.dwOwningPid).or_default().push(port);
                    }
                }
            }
        }

        let mut pids: Vec<u32> = by_pid.keys().copied().collect();
        pids.sort_unstable();
        let mut pairs = Vec::new();
        for pid in pids {
            if let Some(ports) = by_pid.get_mut(&pid) {
                ports.sort_unstable();
                ports.dedup();
                for &port in ports.iter() {
                    if port >= 1024 {
                        pairs.push((u64::from(pid) << 16) | u64::from(port));
                    }
                }
            }
        }

        Self {
            by_pid,
            fingerprint: any_ok.then_some(pairs),
        }
    }

    pub fn empty() -> Self {
        Self {
            by_pid: HashMap::new(),
            fingerprint: Some(Vec::new()),
        }
    }

    pub fn fingerprint(&self) -> Option<Vec<u64>> {
        self.fingerprint.clone()
    }

    pub fn ports(&self, pid: u32) -> Vec<u16> {
        self.by_pid.get(&pid).cloned().unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_smoke_registry_path_and_live_env_expand_system_entries() {
        let paths = registry_path();
        assert!(!paths.is_empty(), "系統登錄檔 Path 不應為空");
        assert!(
            paths.iter().all(|entry| !entry.is_empty()),
            "拆出的項目不應有空字串"
        );
        let sys_root = live_env("SystemRoot").expect("應讀得到 SystemRoot");
        assert!(!sys_root.contains('%'), "SystemRoot 應已展開：{sys_root}");
    }

    #[test]
    fn windows_smoke_listening_detects_bound_ipv4_and_ipv6_ports_and_updates_fingerprint() {
        let me = std::process::id();
        let v4 = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port4 = v4.local_addr().unwrap().port();
        let v6 = std::net::TcpListener::bind("[::1]:0").ok();
        let port6 = v6
            .as_ref()
            .and_then(|l| l.local_addr().ok())
            .map(|a| a.port());

        let snap1 = Listening::now();
        let own_ports = snap1.ports(me);
        assert!(
            own_ports.contains(&port4),
            "Listening::now() 應包含本程序綁定的 IPv4 埠 {port4}，實際：{own_ports:?}"
        );
        if let Some(p6) = port6 {
            assert!(
                own_ports.contains(&p6),
                "Listening::now() 應包含本程序綁定的 IPv6 埠 {p6}，實際：{own_ports:?}"
            );
        }
        let fp1 = snap1.fingerprint().expect("應回傳指紋");
        assert!(fp1.contains(&((u64::from(me) << 16) | u64::from(port4))));

        drop(v4);
        drop(v6);
        let snap2 = Listening::now();
        assert!(!snap2.ports(me).contains(&port4));
        assert_ne!(snap2.fingerprint(), Some(fp1));
    }
}
