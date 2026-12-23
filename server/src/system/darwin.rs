//! macOS 的資料格式（不呼叫系統，Linux 上也測得到）：libc 沒有的兩種 `proc_pidfdinfo` 結構（照
//! sys/proc_info.h：開著的檔案連同路徑、socket），與 `KERN_PROCARGS2` 的內容（命令列與環境變數）。
//! 結構只要大小、位置跟系統的一樣（大小在下面以常數檢查；放錯了系統只會回錯誤，不會寫壞記憶體）。

#![allow(dead_code)]

/// 檔案以寫入模式開著（sys/fcntl.h 的 FWRITE）。
pub const FWRITE: u32 = 0x0002;
/// `proc_pidfdinfo` 的兩種內容。
pub const PROC_PIDFDVNODEPATHINFO: i32 = 2;
pub const PROC_PIDFDSOCKETINFO: i32 = 3;
/// socket 的種類是 TCP、狀態是在聽（`soi_kind`、`tcpsi_state`）。
pub const SOCKINFO_TCP: i32 = 2;
pub const TSI_S_LISTEN: i32 = 1;
/// `in_sockinfo.insi_vflag` 的位址族旗標（`<sys/proc_info.h>`）。
pub const INI_IPV4: u8 = 0x1;
pub const INI_IPV6: u8 = 0x2;
/// macOS 單介面 socket 綁定選項（`<netinet/in.h>`、`IP_BOUND_IF` 與 `<netinet6/in6.h>`、`IPV6_BOUND_IF`）。
pub const IP_BOUND_IF: i32 = 25;
pub const IPV6_BOUND_IF: i32 = 125;
/// 乙太網路介面類型（`<net/if_types.h>` `IFT_ETHER`）。
pub const IFT_ETHER: u8 = 0x06;
/// BSD 的 `_IOWR(group, num, type)`：`IOC_INOUT`（0xc000_0000）、參數大小（`IOCPARM_MASK` 0x1fff 以內）、組別與
/// 編號。ioctl 編號內含參數的大小，大小錯了核心不認得這個命令（`sys/ioccom.h`）。
pub const fn iowr(group: u8, num: u8, len: usize) -> u64 {
    0xc000_0000 | (((len as u64) & 0x1fff) << 16) | ((group as u64) << 8) | num as u64
}

/// macOS 的 `struct in6_ifreq`：16 位元組介面名稱，加上含 `in6_ifstat`、`icmp6_ifstat`（34 個 `u_quad_t`）的
/// union，共 288 位元組（libc 的 Apple 定義、SDK 的 `<netinet6/in6_var.h>`）。macOS 上另有編譯期斷言核對
/// `size_of::<libc::in6_ifreq>()`（macos.rs）。
pub const IN6_IFREQ_SIZE: usize = 288;
/// macOS IPv6 位址旗標查詢 ioctl（`_IOWR('i', 73, struct in6_ifreq)`）。若誤寫成 128 位元組的 0xc080_6949，
/// 核心不認得，每一次查詢都失敗、暫時性位址全部沒排除。
pub const SIOCGIFAFLAG_IN6: u64 = iowr(b'i', 73, IN6_IFREQ_SIZE);
const _: () = assert!(SIOCGIFAFLAG_IN6 == 0xc120_6949);
/// macOS IPv6 位址旗標（`<netinet6/in6_var.h>`）。
pub const IN6_IFF_ANYCAST: i32 = 0x0001;
pub const IN6_IFF_TENTATIVE: i32 = 0x0002;
pub const IN6_IFF_DUPLICATED: i32 = 0x0004;
pub const IN6_IFF_DETACHED: i32 = 0x0008;
pub const IN6_IFF_DEPRECATED: i32 = 0x0010;
pub const IN6_IFF_TEMPORARY: i32 = 0x0080;

/// 判斷 macOS `SIOCGIFAFLAG_IN6` 回傳的 `ifru_flags6` 是否屬於暫時性、已棄用、試探中、重複或已分離位址。
pub fn is_unstable_darwin_ipv6_flags(flags: i32) -> bool {
    const MASK: i32 = IN6_IFF_ANYCAST
        | IN6_IFF_TENTATIVE
        | IN6_IFF_DUPLICATED
        | IN6_IFF_DETACHED
        | IN6_IFF_DEPRECATED
        | IN6_IFF_TEMPORARY;
    (flags & MASK) != 0
}

/// 殭屍程序（`pbi_status`）。
pub const SZOMB: u32 = 5;
const MAXPATHLEN: usize = 1024;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ProcFileinfo {
    pub fi_openflags: u32,
    pub fi_status: u32,
    pub fi_offset: i64,
    pub fi_type: i32,
    pub fi_guardflags: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VinfoStat {
    pub vst_dev: u32,
    pub vst_mode: u16,
    pub vst_nlink: u16,
    pub vst_ino: u64,
    pub vst_uid: u32,
    pub vst_gid: u32,
    pub vst_atime: i64,
    pub vst_atimensec: i64,
    pub vst_mtime: i64,
    pub vst_mtimensec: i64,
    pub vst_ctime: i64,
    pub vst_ctimensec: i64,
    pub vst_birthtime: i64,
    pub vst_birthtimensec: i64,
    pub vst_size: i64,
    pub vst_blocks: i64,
    pub vst_blksize: i32,
    pub vst_flags: u32,
    pub vst_gen: u32,
    pub vst_rdev: u32,
    pub vst_qspare: [i64; 2],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VnodeInfo {
    pub vi_stat: VinfoStat,
    pub vi_type: i32,
    pub vi_pad: i32,
    pub vi_fsid: [i32; 2],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VnodeInfoPath {
    pub vip_vi: VnodeInfo,
    pub vip_path: [u8; MAXPATHLEN],
}

/// `PROC_PIDFDVNODEPATHINFO`：開著的檔案（開啟的模式與路徑）。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct VnodeFdinfoWithPath {
    pub pfi: ProcFileinfo,
    pub pvip: VnodeInfoPath,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SockbufInfo {
    pub sbi_cc: u32,
    pub sbi_hiwat: u32,
    pub sbi_mbcnt: u32,
    pub sbi_mbmax: u32,
    pub sbi_lowat: u32,
    pub sbi_flags: i16,
    pub sbi_timeo: i16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct InV6 {
    pub in6_hlim: u8,
    pub in6_cksum: i32,
    pub in6_ifindex: u16,
    pub in6_hops: i16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct InSockinfo {
    pub insi_fport: i32,
    /// 本機這一端的連接埠（網路位元組序）。
    pub insi_lport: i32,
    pub insi_gencnt: u64,
    pub insi_flags: u32,
    pub insi_flow: u32,
    pub insi_vflag: u8,
    pub insi_ip_ttl: u8,
    pub rfu_1: u32,
    pub insi_faddr: [u32; 4],
    pub insi_laddr: [u32; 4],
    pub insi_v4: u8,
    pub insi_v6: InV6,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct TcpSockinfo {
    pub tcpsi_ini: InSockinfo,
    pub tcpsi_state: i32,
    pub tcpsi_timer: [i32; 4],
    pub tcpsi_mss: i32,
    pub tcpsi_flags: u32,
    pub rfu_1: u32,
    pub tcpsi_tp: u64,
}

/// `soi_proto`：照 `soi_kind` 是哪一種；最大的一種（Unix socket 的兩段位址）有 528 個位元組。
#[repr(C)]
#[derive(Clone, Copy)]
pub union SocketProto {
    pub pri_in: InSockinfo,
    pub pri_tcp: TcpSockinfo,
    pub largest: [u64; 66],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SocketInfo {
    pub soi_stat: VinfoStat,
    pub soi_so: u64,
    pub soi_pcb: u64,
    pub soi_type: i32,
    pub soi_protocol: i32,
    pub soi_family: i32,
    pub soi_options: i16,
    pub soi_linger: i16,
    pub soi_state: i16,
    pub soi_qlen: i16,
    pub soi_incqlen: i16,
    pub soi_qlimit: i16,
    pub soi_timeo: i16,
    pub soi_error: u16,
    pub soi_oobmark: u32,
    pub soi_rcv: SockbufInfo,
    pub soi_snd: SockbufInfo,
    pub soi_kind: i32,
    pub rfu_1: u32,
    pub soi_proto: SocketProto,
}

/// `PROC_PIDFDSOCKETINFO`：一個 socket。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct SocketFdinfo {
    pub pfi: ProcFileinfo,
    pub psi: SocketInfo,
}

// 大小跟 sys/proc_info.h 的一樣（PROC_PIDFDVNODEPATHINFO_SIZE、PROC_PIDFDSOCKETINFO_SIZE）。
const _: () = assert!(std::mem::size_of::<VinfoStat>() == 136);
const _: () = assert!(std::mem::size_of::<VnodeFdinfoWithPath>() == 1200);
const _: () = assert!(std::mem::size_of::<InSockinfo>() == 80);
const _: () = assert!(std::mem::size_of::<TcpSockinfo>() == 120);
const _: () = assert!(std::mem::size_of::<SocketFdinfo>() == 792);
const _: () = assert!(std::mem::offset_of!(SocketInfo, soi_kind) == 232);
const _: () = assert!(std::mem::offset_of!(SocketInfo, soi_proto) == 240);

impl SocketFdinfo {
    /// 在聽的 TCP socket 的連接埠；不是的話是 None。
    pub fn listening_port(&self) -> Option<u16> {
        if self.psi.soi_kind != SOCKINFO_TCP {
            return None;
        }
        // SAFETY：soi_kind 是 TCP 時 soi_proto 裝的是 tcp_sockinfo。
        let tcp = unsafe { self.psi.soi_proto.pri_tcp };
        (tcp.tcpsi_state == TSI_S_LISTEN).then(|| u16::from_be(tcp.tcpsi_ini.insi_lport as u16))
    }

    /// 判斷該 socket 是否正以萬用位址（`0.0.0.0:port` 或 `[::]:port`，含未開 v6-only 的雙棧萬用監聽）
    /// 監聽目標 `port` 與位址族 `want_ipv6`，供 macOS 在設 `SO_REUSEADDR` 前防止覆蓋同 UID 萬用監聽。
    pub fn listening_wildcard_conflicts(&self, port: u16, want_ipv6: bool) -> bool {
        if self.psi.soi_kind != SOCKINFO_TCP {
            return false;
        }
        // SAFETY：soi_kind 是 TCP 時 soi_proto 裝的是 tcp_sockinfo。
        let tcp = unsafe { self.psi.soi_proto.pri_tcp };
        if tcp.tcpsi_state != TSI_S_LISTEN {
            return false;
        }
        if u16::from_be(tcp.tcpsi_ini.insi_lport as u16) != port {
            return false;
        }
        let vflag = tcp.tcpsi_ini.insi_vflag;
        let is_v6 = vflag & INI_IPV6 != 0;
        let is_v4 = vflag & INI_IPV4 != 0;
        if is_v6 {
            let v6_wild = tcp.tcpsi_ini.insi_laddr == [0, 0, 0, 0];
            if !v6_wild {
                return false;
            }
            // 純 IPv6 或雙棧 `[::]` 都會與 IPv6 衝突；雙棧（同時帶 INI_IPV4 與 INI_IPV6）亦與 IPv4 衝突。
            want_ipv6 || is_v4
        } else if is_v4 {
            // Darwin `in4in6_addr` 將 `in_addr` 放在第 4 個 u32（索引 3）。
            !want_ipv6 && tcp.tcpsi_ini.insi_laddr[3] == 0
        } else {
            false
        }
    }
}

/// 去除 BSD／macOS `getifaddrs` 在 IPv6 link-local 位址中嵌入的第 2–3 位元組介面索引（KAME scope），
/// 並回傳正規化後的 `Ipv6Addr` 與 `scope_id`。
pub fn normalize_bsd_ipv6(mut octets: [u8; 16], sin6_scope_id: u32) -> (std::net::Ipv6Addr, u32) {
    let is_link_local = octets[0] == 0xfe && (octets[1] & 0xc0) == 0x80;
    let mut scope_id = sin6_scope_id;
    if is_link_local {
        let embedded = u32::from(u16::from_be_bytes([octets[2], octets[3]]));
        if embedded != 0 {
            if scope_id == 0 {
                scope_id = embedded;
            }
            octets[2] = 0;
            octets[3] = 0;
        }
    }
    (std::net::Ipv6Addr::from(octets), scope_id)
}

/// `KERN_PROCARGS2` 的內容：argc（4 個位元組、本機位元組序）、執行檔的路徑、補齊用的 NUL，接著 argc 段
/// 參數，再來是環境變數（一段一個，空的一段或資料結束為止）。傳回參數與環境變數。
pub fn parse_procargs(bytes: &[u8]) -> Option<(Vec<String>, Vec<&[u8]>)> {
    let argc = i32::from_ne_bytes(bytes.get(..4)?.try_into().ok()?);
    let argc = usize::try_from(argc).ok()?;
    let mut rest = &bytes[4..];
    // 執行檔的路徑，與後面補齊的 NUL。
    let end = rest.iter().position(|&byte| byte == 0)?;
    rest = &rest[end..];
    let start = rest
        .iter()
        .position(|&byte| byte != 0)
        .unwrap_or(rest.len());
    rest = &rest[start..];
    let mut parts = rest.split(|&byte| byte == 0);
    let args: Vec<String> = parts
        .by_ref()
        .take(argc)
        .map(|arg| String::from_utf8_lossy(arg).into_owned())
        .collect();
    let env: Vec<&[u8]> = parts.take_while(|item| !item.is_empty()).collect();
    Some((args, env))
}

/// 環境變數裡的 `key`。
pub fn env_value(env: &[&[u8]], key: &str) -> Option<String> {
    let prefix = format!("{key}=");
    env.iter()
        .find_map(|item| item.strip_prefix(prefix.as_bytes()))
        .map(|value| String::from_utf8_lossy(value).into_owned())
}

/// 以 NUL 結尾的路徑（`vip_path`）。
pub fn c_path(bytes: &[u8]) -> Option<std::path::PathBuf> {
    let end = bytes.iter().position(|&byte| byte == 0)?;
    let text = std::str::from_utf8(&bytes[..end]).ok()?;
    (!text.is_empty()).then(|| std::path::PathBuf::from(text))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn procargs_give_the_command_line_and_the_environment() {
        let mut bytes = 3i32.to_ne_bytes().to_vec();
        bytes.extend_from_slice(b"/usr/local/bin/node\0\0\0\0");
        bytes.extend_from_slice(b"node\0vite.js\0--port\0");
        bytes.extend_from_slice(b"HOME=/Users/x\0TAP_CODE_SESSION=abc\0\0garbage");
        let (args, env) = parse_procargs(&bytes).unwrap();
        assert_eq!(args, ["node", "vite.js", "--port"]);
        assert_eq!(env_value(&env, "TAP_CODE_SESSION").as_deref(), Some("abc"));
        assert_eq!(env_value(&env, "HOME").as_deref(), Some("/Users/x"));
        assert_eq!(env_value(&env, "PATH"), None);
        // 太短、壞掉的不算。
        assert!(parse_procargs(b"\x01\0").is_none());
        let empty = 0i32.to_ne_bytes();
        assert!(parse_procargs(&empty).is_none(), "沒有執行檔路徑");
    }

    #[test]
    fn a_listening_tcp_socket_gives_its_port() {
        // SAFETY：全是數字的結構，全零是合法的值。
        let mut info: SocketFdinfo = unsafe { std::mem::zeroed() };
        info.psi.soi_kind = SOCKINFO_TCP;
        // 寫入聯集的欄位不必 unsafe（讀才要）。
        info.psi.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN;
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = i32::from(5173u16.to_be());
        assert_eq!(info.listening_port(), Some(5173));
        info.psi.soi_proto.pri_tcp.tcpsi_state = 4;
        assert_eq!(info.listening_port(), None, "連上的不算");
        info.psi.soi_kind = 3;
        assert_eq!(info.listening_port(), None, "Unix socket 不算");
    }

    #[test]
    fn paths_end_at_the_first_nul() {
        let mut bytes = [0u8; 32];
        bytes[..12].copy_from_slice(b"/tmp/a b.log");
        assert_eq!(
            c_path(&bytes),
            Some(std::path::PathBuf::from("/tmp/a b.log"))
        );
        assert_eq!(c_path(&[0u8; 4]), None);
    }

    #[test]
    fn wildcard_listening_conflict_detects_v4_v6_and_dual_stack_only() {
        // SAFETY：全是數字的結構，全零是合法的值。
        let mut info: SocketFdinfo = unsafe { std::mem::zeroed() };
        info.psi.soi_kind = SOCKINFO_TCP;
        info.psi.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN;
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = i32::from(18443u16.to_be());

        // 0.0.0.0:18443
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_vflag = INI_IPV4;
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr = [0, 0, 0, 0];
        assert!(info.listening_wildcard_conflicts(18443, false));
        assert!(!info.listening_wildcard_conflicts(18443, true));
        assert!(!info.listening_wildcard_conflicts(18444, false));

        // 127.0.0.1:18443（具體位址，不屬萬用監聽）
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr = [0, 0, 0, u32::from_be(0x7f00_0001)];
        assert!(!info.listening_wildcard_conflicts(18443, false));

        // 純 [::]:18443
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_vflag = INI_IPV6;
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr = [0, 0, 0, 0];
        assert!(info.listening_wildcard_conflicts(18443, true));
        assert!(!info.listening_wildcard_conflicts(18443, false));

        // 雙棧 [::]:18443（未開 v6-only）
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_vflag = INI_IPV6 | INI_IPV4;
        assert!(info.listening_wildcard_conflicts(18443, true));
        assert!(info.listening_wildcard_conflicts(18443, false));

        // [::1]:18443（具體位址，不衝突）
        info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr = [0, 0, 0, 1u32.to_be()];
        assert!(!info.listening_wildcard_conflicts(18443, true));
        assert!(!info.listening_wildcard_conflicts(18443, false));
    }

    #[test]
    fn normalize_bsd_ipv6_clears_embedded_kame_scope() {
        let mut raw = [0u8; 16];
        raw[0] = 0xfe;
        raw[1] = 0x80;
        raw[2] = 0x00;
        raw[3] = 0x05; // 嵌入介面索引 5
        raw[15] = 0x01;
        let (addr, scope) = normalize_bsd_ipv6(raw, 0);
        assert_eq!(addr, "fe80::1".parse::<std::net::Ipv6Addr>().unwrap());
        assert_eq!(scope, 5);
    }

    #[test]
    fn darwin_ipv6_flag_filter_excludes_temporary_and_deprecated_addresses() {
        // ioctl 編號照結構大小算：in6_ifreq 是 288 位元組；跟已知的 SIOCGIFFLAGS（_IOWR('i', 17, struct ifreq)）核對算法。
        assert_eq!(SIOCGIFAFLAG_IN6, 0xc120_6949);
        assert_eq!(iowr(b'i', 73, 288), 0xc120_6949);
        assert_eq!(iowr(b'i', 17, 32), 0xc020_6911);
        assert!(!is_unstable_darwin_ipv6_flags(0));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_TEMPORARY));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_DEPRECATED));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_TENTATIVE));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_DUPLICATED));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_DETACHED));
        assert!(is_unstable_darwin_ipv6_flags(IN6_IFF_ANYCAST));
    }
}
