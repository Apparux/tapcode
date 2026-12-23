//! 程序控制：結束 CLI、讓子程序脫離後端的程序群組、結束整組程序。保管程序（holder.rs）、「本机」頁結束
//! 會話留下的程式（resources.rs）、團隊驗證（teams/verify/runner.rs）、檢查 CLI 的版本（agents/checks.rs）與
//! 套用更新（update.rs）都照這裡做，不直接呼叫系統。
//!
//! Unix（Linux、macOS）送訊號（kill(2)），程序群組照 setpgid。Windows 沒有訊號：照 PID 送一律回「不支援」
//! （PID 很快會被重用，照 PID 結束可能結束到別人的程序）；自己開的 CLI 照 `Child` 拿著的程序代碼
//! （HANDLE）等它結束、以 `TerminateProcess` 結束，程序代碼沒關之前 PID 不會被重用。脫離群組照
//! `CREATE_NEW_PROCESS_GROUP`；結束整組（`Group`）照 Job Object（job.rs）。保管程序另外不帶主控台、脫離後端所在的
//! Job（`detach_holder`）。

use std::{io, process::Command};

/// 要送的結束訊號。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Signal {
    /// 終端掛斷（SIGHUP）：CLI 會把對話紀錄寫好再結束。
    Hangup,
    /// 請它自己結束（SIGTERM）。
    Terminate,
    /// 強制結束（SIGKILL）。
    Kill,
}

/// 送給一個程序。PID 0、1 與超出範圍的不送（回 `InvalidInput`）：kill(0) 會送給自己這一整組。
pub fn signal(pid: u32, signal: Signal) -> io::Result<()> {
    imp::signal(pid, signal)
}

/// 送給一整個程序群組（群組 ID 是用 `detach_group` 開的那一個程序的 PID）。
pub fn signal_group(group: u32, signal: Signal) -> io::Result<()> {
    imp::signal_group(group, signal)
}

/// 子程序自己一個程序群組：後端收到的 Ctrl+C、對後端整組送的訊號不會傳給它，結束時也能照群組一起結束。
pub fn detach_group(command: &mut Command) -> &mut Command {
    imp::detach_group(command)
}

/// 保管程序：跟 `detach_group` 一樣自己一個程序群組。Windows 另外不帶主控台（`DETACHED_PROCESS`：後端的主控台
/// 關掉時不跟著收到關閉事件），並脫離後端所在的 Job（`CREATE_BREAKAWAY_FROM_JOB`：工作排程器、服務管理員結束
/// 後端那一個 Job 時不跟著結束）。那個 Job 不讓子程序脫離時開不起來（`breakaway_denied`）。
pub fn detach_holder(command: &mut Command) -> &mut Command {
    imp::detach_holder(command)
}

/// 這個程序開的子程序能不能脫離它所在的 Job（Windows）：不在 Job 裡，或 Job 允許脫離（`BREAKAWAY_OK`、
/// `SILENT_BREAKAWAY_OK`）時是 true；問不到時也當成可以（真的開不起來時照 `breakaway_denied` 退回）。Unix 沒有
/// Job，一律 true。
pub fn breakaway_allowed() -> bool {
    imp::breakaway_allowed()
}

/// `detach_holder` 開子程序的錯誤是不是「所在的 Job 不讓子程序脫離」（Windows 的 ERROR_ACCESS_DENIED）。
pub fn breakaway_denied(error: &io::Error) -> bool {
    imp::breakaway_denied(error)
}

/// 查詢子程序的結束狀態時的錯誤是「沒有這個子程序」（已經被收走）：Unix 的 ECHILD。
pub fn no_such_child(error: &io::Error) -> bool {
    imp::no_such_child(error)
}

/// 父程序的 PID（Unix 的 getppid）。父程序結束後會變成收養它的程序（init 或 subreaper），照這個變化判斷父程序
/// 已不在；Windows 沒有可靠的父程序關係，回 `None`。
pub fn parent_id() -> Option<u32> {
    imp::parent_id()
}

/// 父程序結束時自己收到 SIGTERM（Linux 的 `PR_SET_PDEATHSIG`）。其他系統不支援、回 false，呼叫端照
/// `parent_id` 輪詢。
pub fn terminate_with_parent() -> bool {
    imp::terminate_with_parent()
}

/// 向指定 PID 的主控台群組發送 Ctrl+C 中斷事件。
/// Unix 直接送 `SIGINT`；Windows 啟動無視窗短命輔助子程序（`tap-code-server console-ctrl <pid>`）附加到目標
/// 主控台送出 `CTRL_C_EVENT`，避免主程序或保管程序汙染自身主控台關聯。
pub fn send_console_ctrl_c(pid: u32) -> io::Result<()> {
    imp::send_console_ctrl_c(pid)
}

/// `tap-code-server console-ctrl <pid>` 輔助子程序入口（僅 Windows 支援）：核對目標程序屬於目前使用者且仍在執行，
/// 脫離自身主控台後附加到目標主控台並送出 `CTRL_C_EVENT`。
pub fn run_console_ctrl_helper(pid: u32) -> io::Result<()> {
    imp::run_console_ctrl_helper(pid)
}

/// Windows：叫起自己的父程序（核心池的 helper 由 git 叫起）。Windows 沒有 Unix 的 `getppid` 語意：程序快照裡的
/// 建立者 PID 在建立者結束後可能被別的程序重用。所以起來時只取一次父 PID，立刻以
/// `SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION` 打開，再從同一個代碼核對：使用者 SID 跟自己相同、仍在執行、
/// 建立時間早於自己；任何一項不能證實就不用（`open` 回錯誤，呼叫的一方照「父程序已不在」處理）。之後只等這一個
/// 代碼變成有訊號，不再照 PID 重開，也不結束它。
#[cfg(windows)]
pub struct Parent(imp::Parent);

#[cfg(windows)]
impl Parent {
    /// 打開並核對自己的父程序。
    pub fn open() -> io::Result<Self> {
        imp::Parent::open().map(Self)
    }

    /// 打開並核對指定的程序，當成建立時間為 `created`（FILETIME 的 100 奈秒單位）的程序的父程序。測試用來注入
    /// PID 已重用或晚於自己建立的程序。
    pub fn open_as_parent(pid: u32, created: u64) -> io::Result<Self> {
        imp::Parent::open_as_parent(pid, created).map(Self)
    }

    /// 自己的建立時間（FILETIME 的 100 奈秒單位）。
    pub fn own_creation() -> io::Result<u64> {
        imp::own_creation()
    }

    /// 等父程序結束，最多 `timeout`：已結束（或等不了）回 true。
    pub fn exited_within(&self, timeout: std::time::Duration) -> bool {
        self.0.exited_within(timeout)
    }
}

/// 自己開的子程序（終端裡的 CLI）。只在沒有訊號的系統（Windows）拿得到：留一份它的程序代碼，結束、等它
/// 結束都照這一份，不照 PID。Unix 照 PID 送訊號（`signal`），拿不到（`of` 是 `None`）。
#[derive(Debug)]
pub struct Child(imp::Child);

impl Child {
    /// 拿一份 portable-pty 開的子程序的程序代碼。Unix 是 `None`。
    pub fn of(child: &(dyn portable_pty::Child + Send + Sync)) -> Option<Self> {
        imp::Child::of(child).map(Self)
    }

    /// 拿一份 std 開的子程序的程序代碼。Unix 是 `None`。
    pub fn of_std(child: &std::process::Child) -> Option<Self> {
        imp::Child::of_std(child).map(Self)
    }

    /// 強制結束它（結束碼 1）：只結束這一個程序。已經結束了也算成功。
    pub fn terminate(&self) -> io::Result<()> {
        self.0.terminate()
    }

    /// 等到它結束。
    pub fn wait(&self) {
        self.0.wait()
    }

    /// 已經結束了：傳回結束碼；還在跑是 `None`。照程序代碼有沒有變成已結束判斷，不照結束碼：結束碼是 259
    /// （STILL_ACTIVE）的也分得出來。
    pub fn try_exit(&self) -> Option<u32> {
        self.0.try_exit()
    }

    #[cfg(windows)]
    pub(in crate::system) fn raw(&self) -> windows_sys::Win32::Foundation::HANDLE {
        self.0.raw()
    }
}

/// 一整組子程序：`detach_group` 開的子程序與它開的程序，結束時一起結束（團隊驗證、檢查 CLI 版本逾時）。Unix 是
/// 程序群組（群組 ID 就是子程序的 PID）；Windows 是一個不具名的 Job Object，子程序一開好就放進去（它在那之前
/// 開的程序不在裡面，實際上來不及開），放不進去時只結束子程序本身。
pub struct Group(imp::Group);

impl Group {
    pub fn of(child: &std::process::Child) -> Self {
        Self(imp::Group::of(child))
    }

    /// 強制結束整組（Unix 對整個群組送 SIGKILL；Windows 結束 Job 裡所有的程序）。
    pub fn kill(&self) {
        self.0.kill()
    }
}

#[cfg(unix)]
mod imp {
    use super::Signal;
    use std::{io, os::unix::process::CommandExt, process::Command};

    fn number(signal: Signal) -> libc::c_int {
        match signal {
            Signal::Hangup => libc::SIGHUP,
            Signal::Terminate => libc::SIGTERM,
            Signal::Kill => libc::SIGKILL,
        }
    }

    fn target(pid: u32) -> io::Result<libc::pid_t> {
        libc::pid_t::try_from(pid)
            .ok()
            .filter(|&pid| pid > 1)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "pid out of range"))
    }

    fn send(pid: libc::pid_t, signal: Signal) -> io::Result<()> {
        // SAFETY: kill 只送訊號給指定的程序或群組，不碰這個程序的記憶體。
        if unsafe { libc::kill(pid, number(signal)) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn signal(pid: u32, signal: Signal) -> io::Result<()> {
        send(target(pid)?, signal)
    }

    pub fn signal_group(group: u32, signal: Signal) -> io::Result<()> {
        send(-target(group)?, signal)
    }

    pub fn detach_group(command: &mut Command) -> &mut Command {
        command.process_group(0)
    }

    pub fn detach_holder(command: &mut Command) -> &mut Command {
        detach_group(command)
    }

    pub fn breakaway_allowed() -> bool {
        true
    }

    pub fn breakaway_denied(_error: &io::Error) -> bool {
        false
    }

    pub fn no_such_child(error: &io::Error) -> bool {
        error.raw_os_error() == Some(libc::ECHILD)
    }

    pub fn parent_id() -> Option<u32> {
        Some(std::os::unix::process::parent_id())
    }

    #[cfg(target_os = "linux")]
    pub fn terminate_with_parent() -> bool {
        // SAFETY: PR_SET_PDEATHSIG 只設定自己這個程序在父程序結束時收到的訊號。prctl 是可變參數，核心把第二個
        // 參數當 unsigned long 讀，要明確轉型。
        unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM as libc::c_ulong) == 0 }
    }

    #[cfg(not(target_os = "linux"))]
    pub fn terminate_with_parent() -> bool {
        false
    }

    pub fn send_console_ctrl_c(pid: u32) -> io::Result<()> {
        // SAFETY: kill 只對經過範圍檢查的單一目標 PID 送出 SIGINT。
        if unsafe { libc::kill(target(pid)?, libc::SIGINT) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn run_console_ctrl_helper(_pid: u32) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "仅 Windows 使用 console-ctrl 辅助子进程",
        ))
    }

    /// Unix 照 PID 送訊號，不另外拿程序代碼：沒有值。
    #[derive(Debug)]
    pub enum Child {}

    impl Child {
        pub fn of(_child: &(dyn portable_pty::Child + Send + Sync)) -> Option<Self> {
            None
        }

        pub fn of_std(_child: &std::process::Child) -> Option<Self> {
            None
        }

        pub fn terminate(&self) -> io::Result<()> {
            match *self {}
        }

        pub fn wait(&self) {
            match *self {}
        }

        pub fn try_exit(&self) -> Option<u32> {
            match *self {}
        }
    }

    /// 程序群組：群組 ID 是 `detach_group` 開的子程序的 PID。
    pub struct Group(u32);

    impl Group {
        pub fn of(child: &std::process::Child) -> Self {
            Self(child.id())
        }

        pub fn kill(&self) {
            let _ = signal_group(self.0, Signal::Kill);
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::Signal;
    use std::{
        io,
        os::windows::{
            io::{AsRawHandle, BorrowedHandle, OwnedHandle},
            process::CommandExt,
        },
        process::Command,
    };
    use windows_sys::Win32::{
        Foundation::{ERROR_ACCESS_DENIED, HANDLE, WAIT_FAILED, WAIT_OBJECT_0},
        System::{
            JobObjects::{
                IsProcessInJob, JobObjectExtendedLimitInformation, QueryInformationJobObject,
                JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_BREAKAWAY_OK,
                JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK,
            },
            Threading::{
                GetCurrentProcess, GetExitCodeProcess, TerminateProcess, WaitForSingleObject,
                CREATE_BREAKAWAY_FROM_JOB, CREATE_NEW_PROCESS_GROUP, DETACHED_PROCESS, INFINITE,
            },
        },
    };

    fn unsupported() -> io::Error {
        io::Error::new(
            io::ErrorKind::Unsupported,
            "Windows 尚未支持向进程发送结束信号",
        )
    }

    /// 程序代碼的建立時間（FILETIME 的 100 奈秒單位）。
    fn creation(process: HANDLE) -> io::Result<u64> {
        use windows_sys::Win32::{Foundation::FILETIME, System::Threading::GetProcessTimes};
        let zero = FILETIME {
            dwLowDateTime: 0,
            dwHighDateTime: 0,
        };
        let (mut created, mut exited, mut kernel, mut user) = (zero, zero, zero, zero);
        // SAFETY：代碼至少有 PROCESS_QUERY_LIMITED_INFORMATION；結果只寫進這四個 FILETIME。
        if unsafe { GetProcessTimes(process, &mut created, &mut exited, &mut kernel, &mut user) }
            == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(u64::from(created.dwHighDateTime) << 32 | u64::from(created.dwLowDateTime))
    }

    pub fn own_creation() -> io::Result<u64> {
        // SAFETY：GetCurrentProcess 是不用關的虛擬代碼。
        creation(unsafe { GetCurrentProcess() })
    }

    /// 程序快照裡自己的建立者 PID（只讀一次，不當成可靠的父程序關係）。
    fn creator_pid() -> io::Result<u32> {
        use windows_sys::Win32::{
            Foundation::INVALID_HANDLE_VALUE,
            System::{
                Diagnostics::ToolHelp::{
                    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
                    TH32CS_SNAPPROCESS,
                },
                Threading::GetCurrentProcessId,
            },
        };
        // SAFETY：只要程序清單；成功時的代碼交給 OwnedHandle 關。
        let raw = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
        if raw == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：CreateToolhelp32Snapshot 剛給的代碼。
        let snapshot =
            unsafe { <OwnedHandle as std::os::windows::io::FromRawHandle>::from_raw_handle(raw) };
        // SAFETY：純資料的結構，全為 0 是合法的值；照文件先填 dwSize。
        let mut entry: PROCESSENTRY32W = unsafe { std::mem::zeroed() };
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
        // SAFETY：GetCurrentProcessId 沒有前提。
        let me = unsafe { GetCurrentProcessId() };
        // SAFETY：快照代碼有效，結果只寫進 `entry`。
        let mut more = unsafe { Process32FirstW(snapshot.as_raw_handle(), &mut entry) } != 0;
        while more {
            if entry.th32ProcessID == me {
                return Ok(entry.th32ParentProcessID);
            }
            // SAFETY：同上。
            more = unsafe { Process32NextW(snapshot.as_raw_handle(), &mut entry) } != 0;
        }
        Err(io::Error::new(io::ErrorKind::NotFound, "找不到父进程"))
    }

    pub struct Parent(OwnedHandle);

    impl Parent {
        pub fn open() -> io::Result<Self> {
            Self::open_as_parent(creator_pid()?, own_creation()?)
        }

        pub fn open_as_parent(pid: u32, created: u64) -> io::Result<Self> {
            use windows_sys::Win32::System::Threading::{
                OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
            };
            let refuse =
                |text: &str| io::Error::new(io::ErrorKind::PermissionDenied, text.to_owned());
            // SAFETY：只要等待與最低的查詢權限、不繼承；成功時的代碼交給 OwnedHandle 關。
            let raw = unsafe {
                OpenProcess(
                    PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
                    0,
                    pid,
                )
            };
            if raw.is_null() {
                return Err(io::Error::last_os_error());
            }
            // SAFETY：OpenProcess 剛給的代碼。
            let handle = unsafe {
                <OwnedHandle as std::os::windows::io::FromRawHandle>::from_raw_handle(raw)
            };
            let process = handle.as_raw_handle();
            let user = crate::system::access::User::of_handle(process)?;
            if !user.same(&crate::system::access::User::current()?) {
                return Err(refuse("父进程不是当前用户的程序"));
            }
            // SAFETY：代碼有 SYNCHRONIZE；0 毫秒只看現在的狀態。
            if unsafe { WaitForSingleObject(process, 0) } == WAIT_OBJECT_0 {
                return Err(refuse("父进程已结束"));
            }
            // 從同一個代碼讀建立時間：晚於自己的不是叫起自己的程序（PID 已被重用）。
            if creation(process)? >= created {
                return Err(refuse("父进程晚于本进程启动，不是调用本进程的程序"));
            }
            Ok(Self(handle))
        }

        pub fn exited_within(&self, timeout: std::time::Duration) -> bool {
            let wait = timeout.as_millis().min(u128::from(INFINITE - 1)) as u32;
            // SAFETY：代碼有 SYNCHRONIZE，等到有訊號或逾時。
            matches!(
                unsafe { WaitForSingleObject(self.0.as_raw_handle(), wait) },
                WAIT_OBJECT_0 | WAIT_FAILED
            )
        }
    }

    pub fn signal(_pid: u32, _signal: Signal) -> io::Result<()> {
        Err(unsupported())
    }

    pub fn signal_group(_group: u32, _signal: Signal) -> io::Result<()> {
        Err(unsupported())
    }

    pub fn detach_group(command: &mut Command) -> &mut Command {
        command.creation_flags(CREATE_NEW_PROCESS_GROUP)
    }

    pub fn detach_holder(command: &mut Command) -> &mut Command {
        command
            .creation_flags(CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS | CREATE_BREAKAWAY_FROM_JOB)
    }

    pub fn breakaway_allowed() -> bool {
        let mut inside = 0;
        // SAFETY：查自己（虛擬代碼）在不在任何 Job 裡，結果只寫進 `inside`。
        let asked =
            unsafe { IsProcessInJob(GetCurrentProcess(), std::ptr::null_mut(), &mut inside) } != 0;
        if !asked || inside == 0 {
            return true;
        }
        // SAFETY：純資料的結構，全為 0 是合法的值。
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
        // SAFETY：Job 代碼給空的是「自己所在的那一個」；結果只寫進 `limits`。
        let ok = unsafe {
            QueryInformationJobObject(
                std::ptr::null_mut(),
                JobObjectExtendedLimitInformation,
                (&mut limits as *mut JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                std::ptr::null_mut(),
            )
        } != 0;
        !ok || limits.BasicLimitInformation.LimitFlags
            & (JOB_OBJECT_LIMIT_BREAKAWAY_OK | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK)
            != 0
    }

    pub fn breakaway_denied(error: &io::Error) -> bool {
        error.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32)
    }

    pub fn no_such_child(_error: &io::Error) -> bool {
        false
    }

    pub fn parent_id() -> Option<u32> {
        None
    }

    pub fn terminate_with_parent() -> bool {
        false
    }

    pub fn send_console_ctrl_c(pid: u32) -> io::Result<()> {
        use std::time::{Duration, Instant};
        use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

        if pid <= 1 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "目标进程编号超出范围",
            ));
        }
        let exe = std::env::current_exe()?;
        let mut child = Command::new(exe)
            .arg("console-ctrl")
            .arg(pid.to_string())
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()?;
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(status) = child.try_wait()? {
                return if status.success() {
                    Ok(())
                } else {
                    Err(io::Error::other("console-ctrl 辅助子进程未成功送出中断"))
                };
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "console-ctrl 辅助子进程逾时",
                ));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn run_console_ctrl_helper(pid: u32) -> io::Result<()> {
        use windows_sys::Win32::System::{
            Console::{
                AttachConsole, FreeConsole, GenerateConsoleCtrlEvent, SetConsoleCtrlHandler,
                CTRL_C_EVENT,
            },
            Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE},
        };

        if pid <= 1 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "目标进程编号超出范围",
            ));
        }
        // SAFETY：以最低查詢與同步權限打開目標程序，核對屬於同一使用者 SID 且尚未結束，避免誤送給他人程序。
        let raw = unsafe {
            OpenProcess(
                PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
                0,
                pid,
            )
        };
        if raw.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：OpenProcess 剛回傳的控制代碼交由 OwnedHandle 管理。
        let handle =
            unsafe { <OwnedHandle as std::os::windows::io::FromRawHandle>::from_raw_handle(raw) };
        let process = handle.as_raw_handle();
        let target_user = crate::system::access::User::of_handle(process)?;
        if !target_user.same(&crate::system::access::User::current()?) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "目标进程不属于当前用户",
            ));
        }
        // SAFETY：逾時 0 檢查是否仍存活。
        if unsafe { WaitForSingleObject(process, 0) } == WAIT_OBJECT_0 {
            return Err(io::Error::new(io::ErrorKind::NotFound, "目标进程已结束"));
        }
        // SAFETY：先脫離輔助程序可能繼承的主控台，再附加到目標主控台並忽略自身 Ctrl+C 後廣播 CTRL_C_EVENT。
        unsafe {
            let _ = FreeConsole();
            if AttachConsole(pid) == 0 {
                return Err(io::Error::last_os_error());
            }
            let _ = SetConsoleCtrlHandler(None, 1);
            let ok = GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0) != 0;
            let err = io::Error::last_os_error();
            let _ = FreeConsole();
            if !ok {
                return Err(err);
            }
        }
        Ok(())
    }

    /// 子程序的程序代碼（portable-pty 或 std 那一份的副本，DuplicateHandle）：拿著它，程序結束後 PID 也不會被重用。
    #[derive(Debug)]
    pub struct Child(OwnedHandle);

    impl Child {
        fn copy(raw: std::os::windows::io::RawHandle) -> Option<Self> {
            // SAFETY：呼叫的一方還拿著這個程序代碼（借用期間不會關掉），這裡只複製一份自己的。
            let handle = unsafe { BorrowedHandle::borrow_raw(raw) };
            handle.try_clone_to_owned().ok().map(Self)
        }

        pub fn of(child: &(dyn portable_pty::Child + Send + Sync)) -> Option<Self> {
            Self::copy(child.as_raw_handle()?)
        }

        pub fn of_std(child: &std::process::Child) -> Option<Self> {
            Self::copy(child.as_raw_handle())
        }

        pub fn raw(&self) -> HANDLE {
            self.0.as_raw_handle()
        }

        /// 程序代碼已經變成已結束（不等）。
        fn exited(&self) -> bool {
            // SAFETY：等自己拿著的程序代碼，逾時 0（只看一下）。
            let waited = unsafe { WaitForSingleObject(self.raw(), 0) };
            waited == WAIT_OBJECT_0
        }

        pub fn try_exit(&self) -> Option<u32> {
            if !self.exited() {
                return None;
            }
            let mut code = 0u32;
            // SAFETY：程序代碼是自己拿著的，查結束碼只寫進 `code`。
            let ok = unsafe { GetExitCodeProcess(self.raw(), &mut code) } != 0;
            // 已經結束卻問不到結束碼（不該發生）：當成 1。
            Some(if ok { code } else { 1 })
        }

        pub fn terminate(&self) -> io::Result<()> {
            // SAFETY：只結束自己開的這一個子程序（程序代碼是自己拿著的副本）。
            if unsafe { TerminateProcess(self.raw(), 1) } != 0 {
                return Ok(());
            }
            let error = io::Error::last_os_error();
            // 已經結束的程序再結束一次回 ERROR_ACCESS_DENIED：算成功。
            if error.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32) && self.exited() {
                return Ok(());
            }
            Err(error)
        }

        pub fn wait(&self) {
            // SAFETY：等自己拿著的程序代碼變成已結束，不碰別的。
            if unsafe { WaitForSingleObject(self.raw(), INFINITE) } == WAIT_FAILED {
                // 等不了（不該發生）：退回每 100 毫秒看一次。
                while !self.exited() {
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
            }
        }
    }

    /// 不具名的 Job 與子程序的程序代碼（Job 建不了、放不進去時只結束子程序本身）。
    pub struct Group {
        job: Option<crate::system::job::Job>,
        child: Option<super::Child>,
    }

    impl Group {
        pub fn of(child: &std::process::Child) -> Self {
            let handle = super::Child::of_std(child);
            let job = handle.as_ref().and_then(|handle| {
                let job = crate::system::job::Job::anonymous().ok()?;
                job.assign(handle).ok()?;
                Some(job)
            });
            Self { job, child: handle }
        }

        pub fn kill(&self) {
            if self.job.as_ref().is_some_and(|job| job.terminate().is_ok()) {
                return;
            }
            if let Some(child) = &self.child {
                let _ = child.terminate();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    /// Windows：helper 核對父程序。晚於自己建立的（PID 被重用、或注入的別的程序）不認；認得的，結束時等得到。
    #[cfg(windows)]
    #[test]
    fn windows_pool_parent_is_verified_by_its_handle() {
        // 叫起這個測試程序的父程序：同一個使用者、還在、早於自己建立。
        assert!(Parent::open().is_ok());
        let mut child = std::process::Command::new("cmd")
            .args(["/c", "ping", "-n", "30", "127.0.0.1"])
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        // 子程序晚於自己建立：當成自己的父程序時不認（等同 PID 已被重用）。
        let own = Parent::own_creation().unwrap();
        assert!(Parent::open_as_parent(child.id(), own).is_err());
        // 當成更晚才建立的程序的父程序：認得；還沒結束時等不到，結束後 5 秒內等得到。
        let parent = Parent::open_as_parent(child.id(), u64::MAX).unwrap();
        assert!(!parent.exited_within(std::time::Duration::ZERO));
        child.kill().unwrap();
        let _ = child.wait();
        assert!(parent.exited_within(std::time::Duration::from_secs(5)));
        // 已結束的程序：不認。
        assert!(Parent::open_as_parent(child.id(), u64::MAX).is_err());
    }

    use super::*;

    #[cfg(unix)]
    #[test]
    fn signals_go_to_one_process_or_its_whole_group() {
        use std::process::Stdio;
        // 自己一個群組的 sh 開一個背景的 sleep：送給整組時兩個都結束。
        let mut command = Command::new("sh");
        command
            .args(["-c", "sleep 30 & echo $!; wait"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped());
        detach_group(&mut command);
        let mut shell = command.spawn().unwrap();
        let mut line = String::new();
        std::io::BufRead::read_line(
            &mut std::io::BufReader::new(shell.stdout.take().unwrap()),
            &mut line,
        )
        .unwrap();
        let sleeper: u32 = line.trim().parse().unwrap();
        assert!(crate::system::alive(sleeper));
        signal_group(shell.id(), Signal::Kill).unwrap();
        assert!(!shell.wait().unwrap().success());
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
        while crate::system::process(sleeper).is_some_and(|proc| !proc.zombie) {
            assert!(
                std::time::Instant::now() < deadline,
                "背景的 sleep 沒有結束"
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        // 不送給 PID 0、1：kill(0) 會送給呼叫者自己這一整組。
        for pid in [0, 1] {
            assert_eq!(
                signal(pid, Signal::Terminate).unwrap_err().kind(),
                io::ErrorKind::InvalidInput
            );
            assert_eq!(
                signal_group(pid, Signal::Terminate).unwrap_err().kind(),
                io::ErrorKind::InvalidInput
            );
        }
    }

    #[cfg(unix)]
    #[test]
    fn parent_id_is_the_real_parent() {
        let parent = parent_id().expect("Unix 一定有父程序");
        assert_ne!(parent, std::process::id());
        assert!(crate::system::alive(parent));
    }

    #[cfg(windows)]
    #[test]
    fn windows_reports_signals_as_unsupported() {
        assert_eq!(
            signal(1234, Signal::Kill).unwrap_err().kind(),
            io::ErrorKind::Unsupported
        );
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：經 ConPTY 開無害的命令。
    #[cfg(windows)]
    mod windows_smoke {
        use super::super::*;
        use portable_pty::{native_pty_system, CommandBuilder, MasterPty, PtySize};
        use std::{
            io::{Read, Write},
            sync::mpsc,
            time::{Duration, Instant},
        };

        const WAIT: Duration = Duration::from_secs(30);

        /// 一個 ConPTY 與在裡面跑的命令；輸出由另一條執行緒讀進 `output`。
        struct Pty {
            master: Option<Box<dyn MasterPty + Send>>,
            writer: Box<dyn Write + Send>,
            child: Box<dyn portable_pty::Child + Send + Sync>,
            output: mpsc::Receiver<Vec<u8>>,
            seen: Vec<u8>,
        }

        fn open(args: &[&str]) -> Pty {
            let pair = native_pty_system()
                .openpty(PtySize {
                    rows: 24,
                    cols: 80,
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .unwrap();
            let mut command = CommandBuilder::new(args[0]);
            command.args(&args[1..]);
            let mut reader = pair.master.try_clone_reader().unwrap();
            let writer = pair.master.take_writer().unwrap();
            let child = pair.slave.spawn_command(command).unwrap();
            drop(pair.slave);
            let (sender, output) = mpsc::channel();
            std::thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                loop {
                    match reader.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(length) => {
                            if sender.send(buffer[..length].to_vec()).is_err() {
                                break;
                            }
                        }
                    }
                }
            });
            Pty {
                master: Some(pair.master),
                writer,
                child,
                output,
                seen: Vec::new(),
            }
        }

        /// 去掉控制序列與空白：ConPTY 會重繪畫面，空白可能換成游標移動。
        fn plain(bytes: &[u8]) -> String {
            let text = String::from_utf8_lossy(bytes);
            let mut out = String::new();
            let mut chars = text.chars().peekable();
            while let Some(c) = chars.next() {
                match c {
                    '\u{1b}' => match chars.next() {
                        // CSI：到 @–~ 的結尾字元。
                        Some('[') => {
                            for c in chars.by_ref() {
                                if ('@'..='~').contains(&c) {
                                    break;
                                }
                            }
                        }
                        // OSC：到 BEL 或 ESC \。
                        Some(']') => {
                            while let Some(c) = chars.next() {
                                if c == '\u{7}'
                                    || (c == '\u{1b}' && chars.next_if_eq(&'\\').is_some())
                                {
                                    break;
                                }
                            }
                        }
                        _ => {}
                    },
                    c if c.is_whitespace() || c.is_control() => {}
                    c => out.push(c),
                }
            }
            out
        }

        impl Pty {
            /// 等到輸出（去掉控制序列與空白）裡出現這段字。
            fn expect(&mut self, text: &str) {
                let deadline = Instant::now() + WAIT;
                while !plain(&self.seen).contains(text) {
                    let left = deadline.saturating_duration_since(Instant::now());
                    match self.output.recv_timeout(left) {
                        Ok(chunk) => self.seen.extend(chunk),
                        Err(_) => panic!(
                            "{WAIT:?} 內沒有讀到 {text:?}，讀到的是 {:?}",
                            String::from_utf8_lossy(&self.seen)
                        ),
                    }
                }
            }

            /// 等命令結束，傳回結束碼。
            fn wait(&mut self) -> u32 {
                let deadline = Instant::now() + WAIT;
                loop {
                    if let Some(status) = self.child.try_wait().unwrap() {
                        return status.exit_code();
                    }
                    assert!(Instant::now() < deadline, "{WAIT:?} 內命令沒有結束");
                    std::thread::sleep(Duration::from_millis(20));
                }
            }

            /// 關掉終端：ConPTY 要關掉，讀輸出的一方才讀到結束（EOF）。
            fn close(mut self) {
                drop(self.master.take());
                let deadline = Instant::now() + WAIT;
                loop {
                    let left = deadline.saturating_duration_since(Instant::now());
                    match self.output.recv_timeout(left) {
                        Ok(chunk) => self.seen.extend(chunk),
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            panic!("關掉 ConPTY 之後 {WAIT:?} 內沒有讀到結束")
                        }
                    }
                }
            }
        }

        #[test]
        fn windows_smoke_conpty_runs_a_command_and_reads_its_output() {
            let mut pty = open(&["cmd.exe", "/d", "/c", "echo", "tap-code-smoke"]);
            let pid = pty.child.process_id().unwrap();
            pty.expect("tap-code-smoke");
            assert_eq!(pty.wait(), 0);
            // 結束了：`alive` 是 false（程序代碼還開著、PID 不會被重用，結束碼已經不是 STILL_ACTIVE）。
            assert!(!crate::system::alive(pid));
            pty.close();
        }

        #[test]
        fn windows_smoke_conpty_takes_input_and_resizes() {
            let mut pty = open(&["cmd.exe", "/d", "/q"]);
            pty.master
                .as_ref()
                .unwrap()
                .resize(PtySize {
                    rows: 40,
                    cols: 132,
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .unwrap();
            pty.writer.write_all(b"mode con\r").unwrap();
            pty.expect("Columns:132");
            // 打進去的字會照樣顯示；`%COMSPEC:~0,0%` 展開成空字串，連在一起的這段只有真的執行了才看得到。
            pty.writer
                .write_all(b"echo tap-code-%COMSPEC:~0,0%input\r")
                .unwrap();
            pty.expect("tap-code-input");
            pty.writer.write_all(b"exit 7\r").unwrap();
            assert_eq!(pty.wait(), 7);
            pty.close();
        }

        #[test]
        fn windows_smoke_hangup_ends_only_its_own_child_and_alive_follows() {
            use crate::holder::{Hangup, Sent};
            let mut pty = open(&["cmd.exe", "/d", "/c", "ping", "-n", "30", "127.0.0.1"]);
            let pid = pty.child.process_id().unwrap();
            pty.expect("127.0.0.1");
            assert!(crate::system::alive(pid));
            assert!(crate::system::alive(std::process::id()));
            assert!(!crate::system::alive(0));
            // 只有 PID、沒有程序代碼的不結束（不照 PID 結束程序：PID 可能已被別的程序重用）。
            assert_eq!(
                Hangup::new(Some(pid)).hang_up().unwrap_err().kind(),
                io::ErrorKind::Unsupported
            );
            assert!(crate::system::alive(pid));
            let hangup = Hangup::of(&*pty.child);
            assert!(hangup.process().is_some());
            let started = Instant::now();
            assert_eq!(hangup.hang_up().unwrap(), Sent::Sent);
            assert_eq!(hangup.reap(&mut pty.child), Some(1));
            assert!(
                started.elapsed() < Duration::from_secs(20),
                "沒有等 ping 跑完就結束"
            );
            assert!(!crate::system::alive(pid));
            // 收屍之後不再送；已經結束的再結束一次也算成功。
            assert_eq!(hangup.hang_up().unwrap(), Sent::Gone);
            Child::of(&*pty.child).unwrap().terminate().unwrap();
            pty.close();
        }

        /// 結束碼 259 剛好是 STILL_ACTIVE：portable-pty 的 `try_wait` 只看結束碼，會一直當成還在跑（會話停在
        /// 執行中）。照程序代碼判斷的收屍（`Hangup::try_reap`、`Child::try_exit`）分得出來。
        #[test]
        fn windows_smoke_exit_code_259_is_not_taken_for_still_running() {
            use crate::holder::Hangup;
            let mut pty = open(&["cmd.exe", "/d", "/c", "exit", "259"]);
            let hangup = Hangup::of(&*pty.child);
            let process = hangup.process().unwrap();
            process.wait();
            assert_eq!(process.try_exit(), Some(259));
            let deadline = Instant::now() + WAIT;
            let code = loop {
                if let Some(code) = hangup.try_reap(&mut pty.child) {
                    break code;
                }
                assert!(Instant::now() < deadline, "{WAIT:?} 內沒有收屍");
                std::thread::sleep(Duration::from_millis(20));
            };
            assert_eq!(code, Some(259));
            pty.close();
        }
    }
}
