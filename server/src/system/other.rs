//! 還沒接上的系統：什麼都讀不到。程序清單是空的，「本机」頁、開發伺服器預覽、背景命令與 Codex 對話的
//! 對應這些照有就顯示、沒有就不顯示；終端、對話與審批照常。

use super::{Cpu, MemoryGuardRead, MemoryPressure, PhysicalInterface, Proc};
#[cfg(unix)]
use std::os::fd::RawFd;
use std::{
    io,
    path::{Path, PathBuf},
    time::Duration,
};

pub fn processes() -> Vec<Proc> {
    Vec::new()
}

pub fn process(_pid: u32) -> Option<Proc> {
    None
}

pub fn cpu() -> Option<Cpu> {
    None
}

pub fn memory() -> Option<(u64, u64)> {
    None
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

pub fn name(_pid: u32) -> Option<String> {
    None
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
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .ok()
}

pub fn alive(_pid: u32) -> bool {
    false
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
    Vec::new()
}

#[cfg(unix)]
pub fn bind_socket_to_interface(
    _fd: RawFd,
    _is_ipv6: bool,
    _if_name: &str,
    _if_index: u32,
) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "interface socket binding is not supported on this platform",
    ))
}

pub fn same_uid_wildcard_listening(_port: u16, _is_ipv6: bool) -> io::Result<bool> {
    Ok(false)
}

pub fn sleep_clock_delta() -> Option<Duration> {
    None
}

/// 看不出誰在聽哪個埠。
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

    pub fn ports(&self, _pid: u32) -> Vec<u16> {
        Vec::new()
    }
}
