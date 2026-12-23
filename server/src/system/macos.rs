//! macOS：問 libproc（proc_pidinfo、proc_pidfdinfo）、sysctl 與 Mach（host_statistics）。看得到同一個使用者
//! 的程序（Tap-Code 開的都是）。CPU 的單位是奈秒：程序的 CPU 時間照 mach_timebase_info 換算（Apple 晶片上
//! proc_taskinfo 給的是 Mach 刻度，不是奈秒），整台的照時脈刻度換算；啟動時間是微秒。資料格式在 darwin.rs。

// libc 把 Mach 的函式標成已棄用（建議改用 mach2 套件），這裡只用到幾個，不另外加套件。
#![allow(deprecated)]

use super::{
    darwin::{
        c_path, env_value, is_unstable_darwin_ipv6_flags, normalize_bsd_ipv6, parse_procargs,
        SocketFdinfo, VnodeFdinfoWithPath, FWRITE, IFT_ETHER, IPV6_BOUND_IF, IP_BOUND_IF,
        PROC_PIDFDSOCKETINFO, PROC_PIDFDVNODEPATHINFO, SIOCGIFAFLAG_IN6, SZOMB,
    },
    is_usable_unicast, is_valid_hardware_id, is_virtual_or_tunnel_name, Cpu, MemoryGuardRead,
    MemoryPressure, NetworkAddr, PhysicalInterface, Proc,
};
use libc::{c_int, c_void};
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::CStr,
    io, mem,
    net::{IpAddr, Ipv4Addr},
    os::fd::RawFd,
    path::{Path, PathBuf},
    ptr,
    sync::{
        atomic::{AtomicU64, Ordering},
        OnceLock,
    },
    time::Duration,
};

extern "C" {
    fn mach_continuous_time() -> u64;
    fn mach_absolute_time() -> u64;
}

/// 系統的一個結構（全是數字，全零是合法的值）。
fn zeroed<T: Copy>() -> T {
    // SAFETY：只用在 libc 與 darwin.rs 裡全由數字（與數字的陣列、聯集）組成的結構。
    unsafe { mem::zeroed() }
}

fn sysconf(name: c_int, fallback: u64) -> u64 {
    // SAFETY：sysconf 只讀系統設定。
    let value = unsafe { libc::sysconf(name) };
    if value > 0 {
        value as u64
    } else {
        fallback
    }
}

/// sysctlbyname 讀一個數字（`hw.memsize` 是 8 個位元組，`hw.logicalcpu` 是 4 個）。
fn sysctl_number(name: &str) -> Option<u64> {
    let name = std::ffi::CString::new(name).ok()?;
    let mut value = [0u8; 8];
    let mut size = value.len();
    // SAFETY：給足 8 個位元組，系統寫入的長度記在 size。
    let result = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            value.as_mut_ptr() as *mut c_void,
            &mut size,
            ptr::null_mut(),
            0,
        )
    };
    match (result, size) {
        (0, 8) => Some(u64::from_ne_bytes(value)),
        (0, 4) => Some(u64::from(u32::from_ne_bytes(value[..4].try_into().ok()?))),
        _ => None,
    }
}

/// Mach 刻度換成奈秒（Intel 上是 1/1，Apple 晶片上是 125/3）。
fn nanos(ticks: u64) -> u64 {
    static BASE: OnceLock<(u64, u64)> = OnceLock::new();
    let (numer, denom) = *BASE.get_or_init(|| {
        let mut info = libc::mach_timebase_info { numer: 0, denom: 0 };
        // SAFETY：寫入這個結構。
        unsafe { libc::mach_timebase_info(&mut info) };
        if info.denom == 0 {
            (1, 1)
        } else {
            (u64::from(info.numer), u64::from(info.denom))
        }
    });
    (u128::from(ticks) * u128::from(numer) / u128::from(denom)) as u64
}

/// 這台機器（Mach 的 host port 只取一次：每取一次就多佔一個 port）。
fn host() -> libc::mach_port_t {
    static HOST: OnceLock<libc::mach_port_t> = OnceLock::new();
    // SAFETY：沒有參數。
    *HOST.get_or_init(|| unsafe { libc::mach_host_self() })
}

fn task_all(pid: u32) -> Option<libc::proc_taskallinfo> {
    let mut info: libc::proc_taskallinfo = zeroed();
    let size = mem::size_of::<libc::proc_taskallinfo>() as c_int;
    // SAFETY：緩衝區就是這個結構，大小照實給。
    let got = unsafe {
        libc::proc_pidinfo(
            pid as c_int,
            libc::PROC_PIDTASKALLINFO,
            0,
            &mut info as *mut _ as *mut c_void,
            size,
        )
    };
    (got == size).then_some(info)
}

fn bsd_info(pid: u32) -> Option<libc::proc_bsdinfo> {
    let mut info: libc::proc_bsdinfo = zeroed();
    let size = mem::size_of::<libc::proc_bsdinfo>() as c_int;
    // SAFETY：同上。
    let got = unsafe {
        libc::proc_pidinfo(
            pid as c_int,
            libc::PROC_PIDTBSDINFO,
            0,
            &mut info as *mut _ as *mut c_void,
            size,
        )
    };
    (got == size).then_some(info)
}

fn session(pid: u32) -> u32 {
    // SAFETY：只問這個程序的工作階段。
    let sid = unsafe { libc::getsid(pid as libc::pid_t) };
    u32::try_from(sid).unwrap_or(0)
}

fn proc_from(pid: u32, bsd: &libc::proc_bsdinfo, cpu: u64, memory: u64) -> Proc {
    let start = bsd.pbi_start_tvsec * 1_000_000 + bsd.pbi_start_tvusec;
    Proc {
        pid,
        ppid: bsd.pbi_ppid,
        sid: session(pid),
        zombie: bsd.pbi_status == SZOMB,
        cpu,
        start,
        since: start / 1000,
        memory,
    }
}

pub fn process(pid: u32) -> Option<Proc> {
    if let Some(all) = task_all(pid) {
        let task = all.ptinfo;
        let cpu = nanos(task.pti_total_user + task.pti_total_system);
        return Some(proc_from(pid, &all.pbsd, cpu, task.pti_resident_size));
    }
    // 殭屍（與看不到 task 的）只有 BSD 那一份。
    bsd_info(pid).map(|bsd| proc_from(pid, &bsd, 0, 0))
}

fn pids() -> Vec<u32> {
    // SAFETY：不給緩衝區時傳回大約有幾個。
    let count = unsafe { libc::proc_listallpids(ptr::null_mut(), 0) };
    if count <= 0 {
        return Vec::new();
    }
    let mut buffer: Vec<c_int> = vec![0; count as usize + 64];
    // SAFETY：緩衝區的大小照實給（位元組）。
    let got = unsafe {
        libc::proc_listallpids(
            buffer.as_mut_ptr() as *mut c_void,
            (buffer.len() * mem::size_of::<c_int>()) as c_int,
        )
    };
    buffer.truncate(usize::try_from(got).unwrap_or(0));
    buffer
        .into_iter()
        .filter_map(|pid| u32::try_from(pid).ok())
        .filter(|pid| *pid > 0)
        .collect()
}

pub fn processes() -> Vec<Proc> {
    pids().into_iter().filter_map(process).collect()
}

pub fn cpu() -> Option<Cpu> {
    let mut info: libc::host_cpu_load_info = zeroed();
    let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
    // SAFETY：緩衝區就是這個結構，count 是它的大小（integer_t 個數）。
    let result = unsafe {
        libc::host_statistics(
            host(),
            libc::HOST_CPU_LOAD_INFO,
            &mut info as *mut _ as libc::host_info_t,
            &mut count,
        )
    };
    if result != libc::KERN_SUCCESS {
        return None;
    }
    // 時脈刻度換成奈秒，跟程序的 CPU 時間一樣的單位。
    let tick = 1_000_000_000 / sysconf(libc::_SC_CLK_TCK, 100);
    let total: u64 = info.cpu_ticks.iter().map(|ticks| u64::from(*ticks)).sum();
    let idle = u64::from(info.cpu_ticks[libc::CPU_STATE_IDLE as usize]);
    let cores = sysctl_number("hw.logicalcpu")
        .and_then(|cores| u32::try_from(cores).ok())
        .unwrap_or(1)
        .max(1);
    (total > 0).then_some(Cpu {
        total: total * tick,
        idle: idle * tick,
        cores,
    })
}

pub fn memory() -> Option<(u64, u64)> {
    let total = sysctl_number("hw.memsize")?;
    let mut vm: libc::vm_statistics64 = zeroed();
    let mut count = libc::HOST_VM_INFO64_COUNT;
    // SAFETY：同上。
    let result = unsafe {
        libc::host_statistics64(
            host(),
            libc::HOST_VM_INFO64,
            &mut vm as *mut _ as libc::host_info64_t,
            &mut count,
        )
    };
    if result != libc::KERN_SUCCESS {
        return None;
    }
    // 還能用的：閒著的與不活躍的頁（跟活動監視器、psutil 的算法差不多）。
    let page = sysconf(libc::_SC_PAGESIZE, 16384);
    let available = (u64::from(vm.free_count) + u64::from(vm.inactive_count)) * page;
    Some((total, available.min(total)))
}

/// macOS 暫不支援內建記憶體保護觀測與自動介入。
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
    let mut values = [0f64; 3];
    // SAFETY：給三格。
    let count = unsafe { libc::getloadavg(values.as_mut_ptr(), 3) };
    values[..usize::try_from(count).unwrap_or(0).min(3)].to_vec()
}

/// 程序的命令列與環境變數（`KERN_PROCARGS2`，只看得到同一個使用者的）。新版 macOS 不再給環境變數（實測
/// 27.0：只有執行檔路徑與參數，連自己開的子程序也一樣），`env_var` 讀不到：「本机」頁認「已結束的會話留下
/// 的程式」只能照程序樹與終端工作階段（resources.rs 的 attribute），自己另開工作階段、父程序又結束的認不出來。
fn procargs(pid: u32) -> Option<Vec<u8>> {
    static ARGMAX: OnceLock<usize> = OnceLock::new();
    let argmax = *ARGMAX.get_or_init(|| {
        let mut mib = [libc::CTL_KERN, libc::KERN_ARGMAX];
        let mut value: c_int = 0;
        let mut size = mem::size_of::<c_int>();
        // SAFETY：讀一個整數。
        let result = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                2,
                &mut value as *mut _ as *mut c_void,
                &mut size,
                ptr::null_mut(),
                0,
            )
        };
        if result == 0 && value > 0 {
            value as usize
        } else {
            1 << 20
        }
    });
    let mut buffer = vec![0u8; argmax];
    let mut size = buffer.len();
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as c_int];
    // SAFETY：緩衝區的大小照實給，系統寫入的長度記在 size。
    let result = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            3,
            buffer.as_mut_ptr() as *mut c_void,
            &mut size,
            ptr::null_mut(),
            0,
        )
    };
    if result != 0 {
        return None;
    }
    buffer.truncate(size);
    Some(buffer)
}

pub fn args(pid: u32) -> Option<Vec<String>> {
    let bytes = procargs(pid)?;
    parse_procargs(&bytes).map(|(args, _)| args)
}

pub fn name(pid: u32) -> Option<String> {
    let mut buffer = [0u8; 256];
    // SAFETY：緩衝區的大小照實給。
    let length = unsafe {
        libc::proc_name(
            pid as c_int,
            buffer.as_mut_ptr() as *mut c_void,
            buffer.len() as u32,
        )
    };
    let length = usize::try_from(length).ok().filter(|length| *length > 0)?;
    let text = String::from_utf8_lossy(&buffer[..length.min(buffer.len())]).into_owned();
    Some(text)
}

pub fn env_var(pid: u32, key: &str) -> Option<String> {
    let bytes = procargs(pid)?;
    let (_, env) = parse_procargs(&bytes)?;
    env_value(&env, key)
}

/// 程序開著的檔案描述元。
fn fds(pid: u32) -> Vec<libc::proc_fdinfo> {
    // SAFETY：不給緩衝區時傳回大約要多少位元組。
    let size =
        unsafe { libc::proc_pidinfo(pid as c_int, libc::PROC_PIDLISTFDS, 0, ptr::null_mut(), 0) };
    let Ok(size) = usize::try_from(size) else {
        return Vec::new();
    };
    let each = mem::size_of::<libc::proc_fdinfo>();
    let mut buffer: Vec<libc::proc_fdinfo> = vec![zeroed(); size / each + 16];
    // SAFETY：緩衝區的大小照實給，系統寫入的位元組數是回傳值。
    let got = unsafe {
        libc::proc_pidinfo(
            pid as c_int,
            libc::PROC_PIDLISTFDS,
            0,
            buffer.as_mut_ptr() as *mut c_void,
            (buffer.len() * each) as c_int,
        )
    };
    buffer.truncate(usize::try_from(got).unwrap_or(0) / each);
    buffer
}

/// 一個檔案描述元的內容（`flavor` 照 darwin.rs 的結構）。
fn fd_info<T: Copy>(pid: u32, fd: i32, flavor: c_int) -> Option<T> {
    let mut info: T = zeroed();
    let size = mem::size_of::<T>() as c_int;
    // SAFETY：緩衝區是這個結構，大小照實給；系統寫入不超過 size。
    let got = unsafe {
        libc::proc_pidfdinfo(
            pid as c_int,
            fd,
            flavor,
            &mut info as *mut T as *mut c_void,
            size,
        )
    };
    (got > 0).then_some(info)
}

pub fn open_files(pid: u32, keep: &dyn Fn(&Path) -> bool) -> Vec<(PathBuf, bool)> {
    fds(pid)
        .into_iter()
        .filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_VNODE as u32)
        .filter_map(|fd| {
            let info: VnodeFdinfoWithPath = fd_info(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO)?;
            let path = c_path(&info.pvip.vip_path)?;
            let writing = info.pfi.fi_openflags & FWRITE != 0;
            keep(&path).then_some((path, writing))
        })
        .collect()
}

pub fn foreground_group(pid: u32) -> Option<u32> {
    let group = bsd_info(pid)?.e_tpgid;
    (group > 0).then_some(group)
}

pub fn hostname() -> Option<String> {
    let mut buffer = [0u8; 256];
    // SAFETY：緩衝區的大小照實給。
    let result =
        unsafe { libc::gethostname(buffer.as_mut_ptr() as *mut libc::c_char, buffer.len()) };
    if result != 0 {
        return None;
    }
    let end = buffer
        .iter()
        .position(|&byte| byte == 0)
        .unwrap_or(buffer.len());
    Some(String::from_utf8_lossy(&buffer[..end]).into_owned())
}

pub fn alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else {
        return false;
    };
    // SAFETY：訊號 0 只檢查程序在不在、能不能送，不會真的送。
    unsafe { libc::kill(pid, 0) == 0 || *libc::__error() == libc::EPERM }
}

pub fn own_usage() -> Option<(Duration, u64)> {
    let me = process(std::process::id())?;
    Some((Duration::from_nanos(me.cpu), me.memory))
}

fn sysctl_port_bound(name: &[u8]) -> Option<i64> {
    let mut value: c_int = 0;
    let mut size = mem::size_of::<c_int>();
    // SAFETY：`name` 以 NUL 結尾，`value` 與 `size` 為有效的可寫指標，系統寫入長度不超過 `size`。
    let rc = unsafe {
        libc::sysctlbyname(
            name.as_ptr() as *const libc::c_char,
            &mut value as *mut c_int as *mut c_void,
            &mut size,
            ptr::null_mut(),
            0,
        )
    };
    if rc != 0 || size != mem::size_of::<c_int>() {
        return None;
    }
    Some(i64::from(value))
}

pub fn ephemeral_port_range() -> Option<(u16, u16)> {
    let first = sysctl_port_bound(b"net.inet.ip.portrange.first\0")?;
    let last = sysctl_port_bound(b"net.inet.ip.portrange.last\0")?;
    super::normalize_ephemeral_port_range(first, last)
}

// ioctl 的參數用 libc 的 Apple 定義（288 位元組）：大小與編號不一致時核心會照編號寫出範圍，這裡在編譯時就擋下。
const _: () = assert!(mem::size_of::<libc::in6_ifreq>() == super::darwin::IN6_IFREQ_SIZE);

/// 查 IPv6 位址旗標失敗的次數（`ipv6_flag_query_failures`）：失敗的位址當成不穩定排除，呼叫端照它記一次警告。
static FLAG_FAILURES: AtomicU64 = AtomicU64::new(0);

pub fn ipv6_flag_query_failures() -> u64 {
    FLAG_FAILURES.load(Ordering::Relaxed)
}

/// 透過 `SIOCGIFAFLAG_IN6` 查詢 macOS 介面特定 IPv6 位址旗標，排除暫時性（privacy）與已棄用位址。
/// 查不到（socket 開不了、介面名稱過長、ioctl 失敗）時當成不穩定：不採用這個位址，計一次失敗。取捨：寧可少公告一個
/// 穩定的 IPv6（IPv4 與其他位址照常），也不要把暫時位址當成穩定的，它一輪替就換址、斷開所有連線。
fn darwin_ipv6_is_unstable(sock: libc::c_int, if_name: &str, sin6: &libc::sockaddr_in6) -> bool {
    let failed = || {
        FLAG_FAILURES.fetch_add(1, Ordering::Relaxed);
        true
    };
    if sock < 0 {
        return failed();
    }
    let name_bytes = if_name.as_bytes();
    if name_bytes.is_empty() || name_bytes.len() >= libc::IFNAMSIZ {
        return failed();
    }
    // SAFETY：`in6_ifreq` 全為整數與 union，全零是合法值。
    let mut req: libc::in6_ifreq = unsafe { mem::zeroed() };
    for (slot, byte) in req.ifr_name.iter_mut().zip(name_bytes) {
        *slot = *byte as libc::c_char;
    }
    req.ifr_ifru.ifru_addr = *sin6;
    // SAFETY：`sock` 為有效 `AF_INET6` UDP socket，`req` 是 libc 的 `in6_ifreq`，大小與 ioctl 編號一致（上面的斷言）。
    let rc = unsafe { libc::ioctl(sock, SIOCGIFAFLAG_IN6 as libc::c_ulong, &mut req) };
    if rc != 0 {
        return failed();
    }
    // SAFETY：ioctl 成功時核心寫入 `ifru_flags6`。
    is_unstable_darwin_ipv6_flags(unsafe { req.ifr_ifru.ifru_flags6 })
}

/// 透過 `getifaddrs` 枚舉啟用中、可多播且具實體乙太硬體身分的 LAN 介面（排除暫時性與已棄用 IPv6 位址）。
pub fn physical_lan_interfaces() -> Vec<PhysicalInterface> {
    struct Accum {
        index: u32,
        hardware_id: Option<Vec<u8>>,
        addrs: BTreeSet<NetworkAddr>,
    }

    let mut head: *mut libc::ifaddrs = ptr::null_mut();
    // SAFETY：`head` 為有效指標，成功後必呼叫 `freeifaddrs` 釋放。
    if unsafe { libc::getifaddrs(&mut head) } != 0 || head.is_null() {
        return Vec::new();
    }
    // 共用單一 `AF_INET6` DGRAM socket 查詢 `SIOCGIFAFLAG_IN6`，結束時關閉；設 `FD_CLOEXEC`，枚舉期間別的
    // 執行緒 fork–exec 時子程序不會繼承它（macOS 沒有 `SOCK_CLOEXEC`）。
    let flag_sock = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_DGRAM, 0) };
    if flag_sock >= 0 {
        // SAFETY：`flag_sock` 是剛開的描述子。
        unsafe { libc::fcntl(flag_sock, libc::F_SETFD, libc::FD_CLOEXEC) };
    }

    let mut map: BTreeMap<String, Accum> = BTreeMap::new();
    let mut cur = head;
    while !cur.is_null() {
        // SAFETY：`cur` 位於 `getifaddrs` 回傳的合法鏈結串列內。
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;

        if ifa.ifa_name.is_null() || ifa.ifa_addr.is_null() {
            continue;
        }
        // SAFETY：`ifa_name` 為系統保證的 NUL 結尾介面名稱。
        let Ok(name) = unsafe { CStr::from_ptr(ifa.ifa_name) }.to_str() else {
            continue;
        };
        if is_virtual_or_tunnel_name(name) {
            continue;
        }
        let flags = ifa.ifa_flags as i32;
        let required = libc::IFF_UP | libc::IFF_RUNNING | libc::IFF_MULTICAST;
        let forbidden = libc::IFF_LOOPBACK | libc::IFF_POINTOPOINT;
        if (flags & required) != required || (flags & forbidden) != 0 {
            continue;
        }

        // SAFETY：`ifa_name` 合法且以 NUL 結尾。
        let if_index = unsafe { libc::if_nametoindex(ifa.ifa_name) };
        if if_index == 0 {
            continue;
        }

        let entry = map.entry(name.to_string()).or_insert_with(|| Accum {
            index: if_index,
            hardware_id: None,
            addrs: BTreeSet::new(),
        });

        // SAFETY：`ifa_addr` 非空。
        let family = unsafe { i32::from((*ifa.ifa_addr).sa_family) };
        match family {
            libc::AF_LINK => {
                // SAFETY：`sa_family == AF_LINK` 時 `ifa_addr` 指向 `sockaddr_dl`。
                let sdl = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_dl) };
                if sdl.sdl_type != IFT_ETHER || sdl.sdl_alen < 6 {
                    continue;
                }
                let data_offset = mem::offset_of!(libc::sockaddr_dl, sdl_data);
                let total_len = usize::from(sdl.sdl_len);
                let nlen = usize::from(sdl.sdl_nlen);
                let alen = usize::from(sdl.sdl_alen);
                if data_offset + nlen + alen <= total_len {
                    // SAFETY：已驗證 `data_offset + nlen + alen <= sdl_len`，讀取範圍完全在結構內。
                    let lladdr = unsafe {
                        let base = ptr::addr_of!(sdl.sdl_data) as *const u8;
                        std::slice::from_raw_parts(base.add(nlen), alen)
                    };
                    if is_valid_hardware_id(lladdr) {
                        entry.hardware_id = Some(lladdr.to_vec());
                    }
                }
            }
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
                if darwin_ipv6_is_unstable(flag_sock, name, sin6) {
                    continue;
                }
                let (v6, scope_id) = normalize_bsd_ipv6(sin6.sin6_addr.s6_addr, sin6.sin6_scope_id);
                let ip = IpAddr::V6(v6);
                if is_usable_unicast(ip) {
                    let final_scope = if scope_id != 0 { scope_id } else { if_index };
                    entry.addrs.insert(NetworkAddr {
                        ip,
                        scope_id: if v6.is_unicast_link_local() {
                            final_scope
                        } else {
                            scope_id
                        },
                    });
                }
            }
            _ => {}
        }
    }

    // SAFETY：成對釋放 `getifaddrs` 配置的鏈結串列與查詢用 socket。
    unsafe { libc::freeifaddrs(head) };
    if flag_sock >= 0 {
        unsafe { libc::close(flag_sock) };
    }

    let mut out: Vec<PhysicalInterface> = map
        .into_iter()
        .filter_map(|(name, accum)| {
            let hardware_id = accum.hardware_id?;
            if accum.addrs.is_empty() {
                return None;
            }
            Some(PhysicalInterface {
                name,
                index: accum.index,
                hardware_id,
                addrs: accum.addrs.into_iter().collect(),
            })
        })
        .collect();
    out.sort_by(|a, b| a.index.cmp(&b.index).then_with(|| a.name.cmp(&b.name)));
    out
}

/// 枚舉 macOS 上已啟用（`IFF_UP`）且非回環介面的 IPv4 位址與介面名稱（含實體網卡與 Tailscale `utun` 等隧道介面）。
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
        // SAFETY：`ifa_name` 為系統保證的 NUL 結尾介面名稱。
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

/// 透過 `IP_BOUND_IF`／`IPV6_BOUND_IF` 將 socket 鎖定至選定網路介面索引。
pub fn bind_socket_to_interface(
    fd: RawFd,
    is_ipv6: bool,
    _if_name: &str,
    if_index: u32,
) -> io::Result<()> {
    if if_index == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid interface index",
        ));
    }
    let (level, opt) = if is_ipv6 {
        (libc::IPPROTO_IPV6, IPV6_BOUND_IF)
    } else {
        (libc::IPPROTO_IP, IP_BOUND_IF)
    };
    let idx = if_index;
    // SAFETY：`idx` 為 4 位元組有效的 u32，長度傳入 `size_of::<u32>()`。
    let rc = unsafe {
        libc::setsockopt(
            fd,
            level,
            opt,
            &idx as *const u32 as *const c_void,
            mem::size_of::<u32>() as libc::socklen_t,
        )
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// 透過 libproc 檢查是否有同 UID 程序正在以萬用位址監聽指定埠（macOS 啟用 `SO_REUSEADDR` 前防覆蓋用）。
pub fn same_uid_wildcard_listening(port: u16, is_ipv6: bool) -> io::Result<bool> {
    // SAFETY：`geteuid` 無參數，回傳目前有效使用者 UID。
    let my_uid = unsafe { libc::geteuid() };
    for pid in pids() {
        let Some(bsd) = bsd_info(pid) else {
            continue;
        };
        if bsd.pbi_uid != my_uid {
            continue;
        }
        for fd in fds(pid) {
            if fd.proc_fdtype != libc::PROX_FDTYPE_SOCKET as u32 {
                continue;
            }
            if let Some(info) = fd_info::<SocketFdinfo>(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO) {
                if info.listening_wildcard_conflicts(port, is_ipv6) {
                    return Ok(true);
                }
            }
        }
    }
    Ok(false)
}

/// macOS 休眠時間累計差：`mach_continuous_time - mach_absolute_time` 換算為奈秒。
pub fn sleep_clock_delta() -> Option<Duration> {
    // SAFETY：兩個 Mach 時鐘查詢函式皆無參數且無副作用。
    let (continuous, absolute) = unsafe { (mach_continuous_time(), mach_absolute_time()) };
    Some(Duration::from_nanos(nanos(
        continuous.saturating_sub(absolute),
    )))
}

/// 看不出整台有沒有變（沒有像 /proc/net/tcp 那樣的總表）：每次照程序找。
pub struct Listening;

impl Listening {
    pub fn now() -> Self {
        Listening
    }

    pub fn empty() -> Self {
        Listening
    }

    pub fn fingerprint(&self) -> Option<Vec<u64>> {
        None
    }

    /// 這個程序在聽的 TCP 連接埠。
    pub fn ports(&self, pid: u32) -> Vec<u16> {
        let mut found: Vec<u16> = fds(pid)
            .into_iter()
            .filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32)
            .filter_map(|fd| {
                fd_info::<SocketFdinfo>(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO)?.listening_port()
            })
            .collect();
        found.sort_unstable();
        found.dedup();
        found
    }
}
