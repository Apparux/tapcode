//! Linux 記憶體保護的身分與 pidfd。只在核對過的祖先邊讀有限的啟動前綴，不讀環境、不保存命令。
use crate::harness::cli::GuardArgv;
use crate::memory_guard::targets::{Identity, NoTarget, Process, Processes, Signal, MAX_PROCESSES};
use std::{
    fs,
    io::{self, Read},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::fs::MetadataExt,
    },
    path::Path,
    time::{Duration, Instant},
};

const NS: [&str; 7] = ["pid", "user", "mnt", "cgroup", "net", "ipc", "uts"];

fn small(path: impl AsRef<Path>, limit: usize) -> Option<String> {
    let mut text = String::new();
    fs::File::open(path)
        .ok()?
        .take((limit + 1) as u64)
        .read_to_string(&mut text)
        .ok()?;
    (text.len() <= limit).then_some(text)
}

pub(crate) fn file_image(path: &Path) -> Option<(u64, u64)> {
    let meta = fs::metadata(path).ok()?;
    Some((meta.dev(), meta.ino()))
}

fn namespaces(base: &Path) -> Option<[(u64, u64); 7]> {
    let mut out = [(0, 0); 7];
    for (entry, name) in out.iter_mut().zip(NS) {
        let meta = fs::metadata(base.join("ns").join(name)).ok()?;
        *entry = (meta.dev(), meta.ino());
    }
    Some(out)
}

fn uids(text: &str) -> Option<[u32; 4]> {
    let mut words = text
        .lines()
        .find_map(|line| line.strip_prefix("Uid:"))?
        .split_whitespace();
    Some([
        words.next()?.parse().ok()?,
        words.next()?.parse().ok()?,
        words.next()?.parse().ok()?,
        words.next()?.parse().ok()?,
    ])
}

#[derive(PartialEq, Eq)]
struct Stat {
    ppid: u32,
    start: u64,
    layout: (u64, u64),
}

fn stat(base: &Path) -> Option<(Stat, u64)> {
    let text = small(base.join("stat"), 2048)?;
    parse_stat(&text)
}

fn parse_stat(text: &str) -> Option<(Stat, u64)> {
    let mut fields = text.rsplit_once(')')?.1.split_whitespace();
    let state = fields.next()?;
    if matches!(state, "Z" | "X" | "x") {
        return None;
    }
    let ppid = fields.next()?.parse().ok()?;
    let start = fields.nth(17)?.parse().ok()?;
    let rss: u64 = fields.nth(1)?.parse().ok()?;
    // RSS 後是 rsslim、startcode、endcode、startstack；不讀必為 0 的舊核心指標欄位。
    let code = fields.nth(1)?.parse().ok()?;
    let stack = fields.nth(1)?.parse().ok()?;
    if code <= 1 || stack <= 1 {
        return None;
    }
    // SAFETY: sysconf 只讀頁大小。
    let page = u64::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) })
        .ok()?
        .max(1);
    Some((
        Stat {
            ppid,
            start,
            layout: (code, stack),
        },
        rss.saturating_mul(page),
    ))
}

/// 任一身分資訊不可讀、程序變動或退場時不產生可用樣本。
pub fn process(pid: u32) -> Option<Process> {
    if pid <= 1 {
        return None;
    }
    let dir = format!("/proc/{pid}");
    let base = Path::new(&dir);
    let (before, _) = stat(base)?;
    let exe_path = base.join("exe");
    let exe_link = fs::read_link(&exe_path).ok()?;
    let name = exe_link.file_name()?.to_str()?;
    let path = exe_link.to_str()?;
    if path.len() > 512
        || !exe_link.is_absolute()
        || path.chars().any(char::is_control)
        || name.len() > 128
        || name.contains(" (deleted)")
    {
        return None;
    }
    let meta = fs::metadata(&exe_path).ok()?;
    let identity = Identity {
        pid,
        ppid: before.ppid,
        start_ticks: before.start,
        exec_layout: before.layout,
        exe: name.into(),
        exe_path: Some(path.into()),
        image: (meta.dev(), meta.ino()),
        uids: uids(&small(base.join("status"), 8192)?)?,
        namespaces: namespaces(base)?,
        cgroup: small(base.join("cgroup"), 1024)?.trim_end().to_owned(),
    };
    let (after, rss) = stat(base)?;
    let meta = fs::metadata(exe_path).ok()?;
    (before == after && identity.image == (meta.dev(), meta.ino()) && !identity.cgroup.is_empty())
        .then_some(Process { identity, rss })
}

fn argv(identity: &Identity) -> Option<GuardArgv> {
    let mut bytes = Vec::new();
    fs::File::open(format!("/proc/{}/cmdline", identity.pid))
        .ok()?
        .take((GuardArgv::LIMIT + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.is_empty() || process(identity.pid)?.identity != *identity {
        return None;
    }
    Some(GuardArgv::prefix(bytes))
}

fn is_child_pid_namespace(parent: &Identity, child: &Identity) -> bool {
    const NS_GET_PARENT: libc::c_ulong = 0xb702; // nsfs: _IO(0xb7, 0x02)
    let check = || -> Option<bool> {
        if child.ppid != parent.pid || child.namespaces[0] == parent.namespaces[0] {
            return Some(false);
        }
        let namespace = fs::File::open(format!("/proc/{}/ns/pid", child.pid)).ok()?;
        let meta = namespace.metadata().ok()?;
        if (meta.dev(), meta.ino()) != child.namespaces[0] {
            return Some(false);
        }
        // SAFETY: namespace 是開啟的 nsfs FD；NS_GET_PARENT 不收指標，成功後回傳新 FD。
        let fd = unsafe { libc::ioctl(namespace.as_raw_fd(), NS_GET_PARENT) };
        if fd < 0 {
            return None;
        }
        // SAFETY: 上面的成功回傳值是本端擁有的父命名空間 FD。
        let ancestor = unsafe { OwnedFd::from_raw_fd(fd) };
        let meta = fs::File::from(ancestor).metadata().ok()?;
        Some(
            (meta.dev(), meta.ino()) == parent.namespaces[0]
                && process(child.pid)?.identity == *child
                && process(parent.pid)?.identity == *parent,
        )
    };
    check().unwrap_or(false)
}

/// Rust 型別適用於所有受 guard 信任的 pidfd，不對裸 PID 送訊號。
pub struct PidFd(OwnedFd);

impl PidFd {
    /// 以本程序的 pidfd 檢查核心與執行環境是否允許這兩個系統呼叫。訊號 0 不投遞訊號。
    pub fn probe() -> bool {
        Self::open(std::process::id()).is_ok_and(|fd| fd.send_signal(0).is_ok())
    }

    pub fn open(pid: u32) -> io::Result<Self> {
        if pid <= 1 || pid > i32::MAX as u32 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // SAFETY: pidfd_open 只接數字；成功回傳由本端擁有的 FD。
        let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid as libc::pid_t, 0u32) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: 上述 syscall 的成功回傳值是新開的 FD。
        Ok(Self(unsafe { OwnedFd::from_raw_fd(fd as i32) }))
    }

    pub fn signal(&self, signal: Signal) -> io::Result<()> {
        let signal = match signal {
            Signal::Term => libc::SIGTERM,
            Signal::Kill => libc::SIGKILL,
        };
        self.send_signal(signal)
    }

    fn send_signal(&self, signal: libc::c_int) -> io::Result<()> {
        // SAFETY: fd 持續由 self 持有；siginfo=NULL、flags=0 是一般發訊號介面。
        let result = unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                self.0.as_raw_fd(),
                signal,
                std::ptr::null::<libc::siginfo_t>(),
                0u32,
            )
        };
        if result == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    pub fn wait(&self, timeout: Duration) -> io::Result<bool> {
        let start = Instant::now();
        let mut fd = libc::pollfd {
            fd: self.0.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        loop {
            let time = timeout.saturating_sub(start.elapsed());
            let millis = time.as_nanos().div_ceil(1_000_000).min(i32::MAX as u128) as i32;
            // SAFETY: fd 指向單一已初始化、可寫的 pollfd。
            let n = unsafe { libc::poll(&mut fd, 1, millis) };
            if n == 0 {
                return Ok(false);
            }
            if n > 0 {
                if fd.revents & (libc::POLLIN | libc::POLLHUP) != 0 {
                    return Ok(true);
                }
                return Err(io::Error::other("pidfd poll failed"));
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
            if start.elapsed() >= timeout {
                return Err(error);
            }
        }
    }
}

pub struct Linux;
impl Processes for Linux {
    type Handle = PidFd;
    fn boot_id(&self) -> Option<uuid::Uuid> {
        crate::system::boot_id().and_then(|raw| uuid::Uuid::parse_str(raw.trim()).ok())
    }
    fn owner_uid(&self) -> u32 {
        // SAFETY: geteuid 無參數也不改變程序。
        unsafe { libc::geteuid() }
    }
    fn own_namespaces(&self) -> Option<[(u64, u64); 7]> {
        // 在容器內看到的 cgroup 可能只剩 `/`，不能因此把容器內的根當成本機根。
        if [
            "/.dockerenv",
            "/run/.containerenv",
            "/run/systemd/container",
        ]
        .iter()
        .any(|path| Path::new(path).exists())
        {
            return None;
        }
        namespaces(Path::new("/proc/self"))
    }
    fn process(&mut self, pid: u32) -> Option<Process> {
        process(pid)
    }
    fn argv(&mut self, identity: &Identity) -> Option<GuardArgv> {
        argv(identity)
    }
    fn is_child_pid_namespace(&mut self, parent: &Identity, child: &Identity) -> bool {
        is_child_pid_namespace(parent, child)
    }
    fn snapshot(&mut self) -> Result<Vec<Process>, NoTarget> {
        let dir = fs::read_dir("/proc").map_err(|_| NoTarget::IdentityUnavailable)?;
        let mut count = 0;
        let mut snapshot = Vec::new();
        for entry in dir {
            let entry = entry.map_err(|_| NoTarget::IdentityUnavailable)?;
            let Some(pid) = entry
                .file_name()
                .to_str()
                .and_then(|name| name.parse::<u32>().ok())
            else {
                continue;
            };
            count += 1;
            if count > MAX_PROCESSES {
                return Err(NoTarget::ScanBudget);
            }
            if let Some(p) = process(pid) {
                snapshot.push(p);
            }
        }
        Ok(snapshot)
    }
    fn open(&mut self, pid: u32) -> io::Result<PidFd> {
        PidFd::open(pid)
    }
    fn wait(&mut self, fd: &PidFd, timeout: Duration) -> io::Result<bool> {
        fd.wait(timeout)
    }
    fn signal(&mut self, fd: &PidFd, signal: Signal) -> io::Result<()> {
        fd.signal(signal)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn process_stat_requires_the_current_exec_layout_and_a_live_process() {
        let mut suffix = ["0"; 27];
        suffix[0] = "S";
        suffix[1] = "23";
        suffix[19] = "34";
        suffix[21] = "16";
        suffix[23] = "5000";
        suffix[24] = "6000";
        suffix[25] = "7000";
        let line = |suffix: &[&str]| format!("42 (name ) with spaces) {}", suffix.join(" "));
        let (parsed, rss) = parse_stat(&line(&suffix)).unwrap();
        assert_eq!(
            (parsed.ppid, parsed.start, parsed.layout),
            (23, 34, (5000, 7000))
        );
        assert!(rss > 0);
        suffix[25] = "0";
        assert!(parse_stat(&line(&suffix)).is_none());
        suffix[0] = "Z";
        suffix[25] = "7000";
        assert!(parse_stat(&line(&suffix)).is_none());
    }
}
