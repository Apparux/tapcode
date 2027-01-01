//! 每個會話一個 Job Object（Windows）：CLI 一開好就放進去，它開的程序跟著在裡面。結束會話時先關掉 ConPTY
//! 讓 CLI 自己收尾，逾時才結束整個 Job（只有這個會話的程序，見 `holder::Hangup`）；「本机」頁照 Job 認哪些程序
//! 是哪個會話開的、哪些是已結束的會話留下的（resources.rs；Windows 不讀別的程序的父程序與環境變數）。團隊驗證與
//! 檢查 CLI 版本時開的整組命令用不具名的 Job（`process::Group`）。
//!
//! 名稱是 `Local\tap-code-<會話>-<隨機>`：別人猜不到、不能先建好同名的（建的時候已經有了就不用）。保管程序建好後
//! 把名稱交給後端（`holder::Welcome::job`），後端照名稱打開（OpenJobObjectW），後端重啟後接回保管程序時也一樣。
//! 建立時只給目前使用者（`access::OnlyMine`）。沒設 KILL_ON_JOB_CLOSE：拿著它的程序都結束了，裡面的程序照樣跑
//! （跟 Unix 一樣不自動結束），只是名稱跟著不見。後端記著各會話的 Job（`keep`），會話結束後留下的程式照它收；
//! 後端重啟時保管程序也已經結束的會話留下的程式，Windows 上認不出來。
//!
//! 只結束 Job 裡的程序：整個結束（`terminate`，Job 裡有自己時不做），或結束其中一個（`end`，先以程序代碼確認它
//! 還在這個 Job 裡、啟動時間沒變）。不照程序名稱或 PID 去找別的程序。
//!
//! Unix 沒有 Job：照程序群組、工作階段與環境變數（resources.rs），這裡一律回「不支援」，記著的清單是空的。

use super::Proc;
use std::{
    collections::HashMap,
    io,
    sync::{Arc, Mutex, OnceLock},
};

/// 一個 Job Object。
pub struct Job(imp::Job);

impl Job {
    /// 替這個會話建一個新的（名稱帶隨機的一段）。會話 ID 只能有英數字與 `-`。
    pub fn create(session: &str) -> io::Result<Self> {
        imp::Job::create(session).map(Self)
    }

    /// 不具名的：整組命令（`process::Group`）用，結束時整個結束。
    pub fn anonymous() -> io::Result<Self> {
        imp::Job::anonymous().map(Self)
    }

    /// 照名稱打開保管程序建的那一個（`create` 的名稱，不是的不開）。
    pub fn open(name: &str) -> io::Result<Self> {
        imp::Job::open(name).map(Self)
    }

    /// 建立時的名稱（不具名的是 `None`）。
    pub fn name(&self) -> Option<&str> {
        self.0.name()
    }

    /// 把自己開的子程序放進來（照它的程序代碼）。
    pub fn assign(&self, child: &super::process::Child) -> io::Result<()> {
        self.0.assign(child)
    }

    /// 把已開啟的子程序代碼放進來（例如 `tokio::process::Child::raw_handle()`）。
    #[cfg(windows)]
    pub fn assign_raw(&self, process: std::os::windows::io::RawHandle) -> io::Result<()> {
        self.0.assign_raw(process)
    }

    /// 取得底層 Job handle（供 `PROC_THREAD_ATTRIBUTE_JOB_LIST` 原子建程用）。
    #[cfg(windows)]
    pub fn raw_handle(&self) -> std::os::windows::io::RawHandle {
        self.0.raw()
    }

    /// 設定不允許 breakaway 的 Job 限制（選擇性加上 `KILL_ON_JOB_CLOSE`）。
    #[cfg(windows)]
    pub fn set_limits(&self, kill_on_close: bool) -> io::Result<()> {
        self.0.set_limits(kill_on_close)
    }

    /// 這個 PID 目前在不在這個 Job 裡（只用 `PROCESS_QUERY_LIMITED_INFORMATION` 開代碼再查 `IsProcessInJob`）。
    #[cfg(windows)]
    pub fn contains_pid(&self, pid: u32) -> bool {
        self.0.contains_pid(pid)
    }

    /// 現在在裡面的程序（PID；不含自己）。
    pub fn members(&self) -> io::Result<Vec<u32>> {
        self.0.members()
    }

    /// 現在在裡面的程序的讀數（CPU、記憶體、啟動時間；只讀這些在 Job 裡的程序）。
    pub fn processes(&self) -> Vec<Proc> {
        self.0.processes()
    }

    /// 結束裡面所有的程序（結束碼 1）。自己也在裡面時不做（Tap-Code 自己的程序不碰）。
    pub fn terminate(&self) -> io::Result<()> {
        self.0.terminate()
    }

    /// 結束裡面的一個程序：還在這個 Job 裡、啟動時間還是 `start`（PID 沒被別的程序重用）才結束。傳回有沒有結束。
    pub fn end(&self, pid: u32, start: u64) -> io::Result<bool> {
        self.0.end(pid, start)
    }
}

fn kept_jobs() -> &'static Mutex<HashMap<String, Arc<Job>>> {
    static KEPT: OnceLock<Mutex<HashMap<String, Arc<Job>>>> = OnceLock::new();
    KEPT.get_or_init(Default::default)
}

/// 記著這個會話的 Job（後端開的終端，或保管程序交來的名稱打開的）：拿著它，名稱就不會不見，會話結束後留下的
/// 程式照它認、照它收。
pub fn keep(session: &str, job: Arc<Job>) {
    kept_jobs().lock().unwrap().insert(session.to_string(), job);
}

/// 記著的各會話的 Job。
pub fn kept() -> Vec<(String, Arc<Job>)> {
    kept_jobs()
        .lock()
        .unwrap()
        .iter()
        .map(|(session, job)| (session.clone(), Arc::clone(job)))
        .collect()
}

/// 取得某個會話記著的 Job。
pub fn get(session: &str) -> Option<Arc<Job>> {
    kept_jobs().lock().unwrap().get(session).cloned()
}

/// 不再記著（會話已結束、裡面也沒有程序了）。
pub fn forget(session: &str) {
    kept_jobs().lock().unwrap().remove(session);
}

/// 記著的各會話的 Job 裡現在有哪些程序（「本机」頁的歸屬）。
pub fn kept_members() -> Vec<(String, Vec<u32>)> {
    kept()
        .into_iter()
        .map(|(session, job)| (session, job.members().unwrap_or_default()))
        .collect()
}

/// 記著的各會話的 Job 裡所有程序的讀數（同一個程序只算一次）。
pub fn kept_processes() -> Vec<Proc> {
    let mut seen = std::collections::HashSet::new();
    kept()
        .into_iter()
        .flat_map(|(_, job)| job.processes())
        .filter(|proc| seen.insert(proc.pid))
        .collect()
}

/// 這個程序在哪個會話的 Job 裡（Windows 認出團隊命令是哪個會話在問：沒有父程序可以往上找）。只看 Job 的成員清單，
/// 不讀那個程序的任何資訊；在兩個以上記著的 Job 裡（不該發生）時當成認不出來。
pub fn session_of(pid: u32) -> Option<String> {
    let mut found = kept_members()
        .into_iter()
        .filter(|(_, members)| members.contains(&pid))
        .map(|(session, _)| session);
    let session = found.next()?;
    found.next().is_none().then_some(session)
}

/// 結束某個會話的 Job 裡的這個程序（見 `Job::end`）：不在任何記著的 Job 裡的不結束。
pub fn end_kept(pid: u32, start: u64) -> bool {
    kept()
        .into_iter()
        .any(|(_, job)| job.end(pid, start).unwrap_or(false))
}

#[cfg(unix)]
mod imp {
    use super::Proc;
    use std::io;

    fn unsupported() -> io::Error {
        io::Error::new(io::ErrorKind::Unsupported, "只有 Windows 有 Job Object")
    }

    /// Unix 沒有 Job：沒有值。
    pub enum Job {}

    impl Job {
        pub fn create(_session: &str) -> io::Result<Self> {
            Err(unsupported())
        }

        pub fn anonymous() -> io::Result<Self> {
            Err(unsupported())
        }

        pub fn open(_name: &str) -> io::Result<Self> {
            Err(unsupported())
        }

        pub fn name(&self) -> Option<&str> {
            match *self {}
        }

        pub fn assign(&self, _child: &crate::system::process::Child) -> io::Result<()> {
            match *self {}
        }

        pub fn members(&self) -> io::Result<Vec<u32>> {
            match *self {}
        }

        pub fn processes(&self) -> Vec<Proc> {
            match *self {}
        }

        pub fn terminate(&self) -> io::Result<()> {
            match *self {}
        }

        pub fn end(&self, _pid: u32, _start: u64) -> io::Result<bool> {
            match *self {}
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::Proc;
    use crate::system::{access::OnlyMine, windows::Queried};
    use std::{
        io,
        mem::{offset_of, size_of},
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        ptr::null_mut,
    };
    use windows_sys::Win32::{
        Foundation::{GetLastError, SetLastError, ERROR_ALREADY_EXISTS, ERROR_MORE_DATA, HANDLE},
        System::{
            JobObjects::{
                AssignProcessToJobObject, CreateJobObjectW, IsProcessInJob,
                JobObjectBasicProcessIdList, JobObjectExtendedLimitInformation, OpenJobObjectW,
                QueryInformationJobObject, SetInformationJobObject, TerminateJobObject,
                JOBOBJECT_BASIC_PROCESS_ID_LIST, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
                JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
            Threading::{
                GetCurrentProcess, OpenProcess, TerminateProcess,
                PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_TERMINATE,
            },
        },
    };

    // Job 的存取權限（winnt.h；windows-sys 放在 SystemServices，不為三個常數多開一個 feature）。
    const JOB_OBJECT_ASSIGN_PROCESS: u32 = 0x0001;
    const JOB_OBJECT_QUERY: u32 = 0x0004;
    const JOB_OBJECT_TERMINATE: u32 = 0x0008;

    /// 名稱的開頭：`open` 只開這樣開頭的。
    const PREFIX: &str = "Local\\tap-code-";
    /// 列成員時一次最多問這麼多個（超過的照實際數量再問一次）。
    const LIST_START: usize = 64;
    const LIST_LIMIT: usize = 1 << 16;

    pub struct Job {
        handle: OwnedHandle,
        name: Option<String>,
    }

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(Some(0)).collect()
    }

    /// 名稱裡只放英數字與 `-`（會話 ID 是 UUID；不讓 `\` 之類的字跑到別的命名空間）。
    fn plain(text: &str) -> bool {
        !text.is_empty()
            && text.len() <= 100
            && text
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    }

    fn invalid(message: &str) -> io::Error {
        io::Error::new(io::ErrorKind::InvalidInput, message.to_string())
    }

    /// 這個程序在不在這個 Job 裡（`process` 要有查詢權限）。
    fn contains(job: HANDLE, process: HANDLE) -> io::Result<bool> {
        let mut inside = 0;
        // SAFETY：兩個代碼都開著，結果只寫進 `inside`。
        if unsafe { IsProcessInJob(process, job, &mut inside) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(inside != 0)
    }

    /// 自己（這個程序）在不在這個 Job 裡。
    fn holds_self(job: HANDLE) -> io::Result<bool> {
        // SAFETY：GetCurrentProcess 是不用關的虛擬代碼。
        contains(job, unsafe { GetCurrentProcess() })
    }

    impl Job {
        fn created(name: Option<String>) -> io::Result<Self> {
            let security = OnlyMine::new()?;
            let attributes = security.attributes();
            let wide_name = name.as_deref().map(wide);
            // SAFETY：先清掉上一個錯誤碼，下面才分得出「已經有了」。
            unsafe { SetLastError(0) };
            // SAFETY：`attributes` 與它指的描述元活到這次呼叫結束；名稱結尾有 0（不具名時是空指標）。
            let raw = unsafe {
                CreateJobObjectW(
                    &attributes,
                    wide_name
                        .as_ref()
                        .map_or(std::ptr::null(), |name| name.as_ptr()),
                )
            };
            if raw.is_null() {
                return Err(io::Error::last_os_error());
            }
            // SAFETY：讀這條執行緒上一個錯誤碼。
            let existed = unsafe { GetLastError() } == ERROR_ALREADY_EXISTS;
            // SAFETY：CreateJobObjectW 剛給的代碼，交給 OwnedHandle 關。
            let handle = unsafe { OwnedHandle::from_raw_handle(raw) };
            if existed {
                // 名稱帶隨機的一段，已經有了一定是別人先建的：不用（關掉剛拿到的代碼）。
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "会话的 Job 已经存在",
                ));
            }
            Ok(Self { handle, name })
        }

        pub fn create(session: &str) -> io::Result<Self> {
            if !plain(session) {
                return Err(invalid("会话 ID 不能用在 Job 的名称里"));
            }
            let name = format!("{PREFIX}{session}-{}", uuid::Uuid::new_v4().simple());
            Self::created(Some(name))
        }

        pub fn anonymous() -> io::Result<Self> {
            Self::created(None)
        }

        pub fn open(name: &str) -> io::Result<Self> {
            if !name.strip_prefix(PREFIX).is_some_and(plain) {
                return Err(invalid("不是 Tap-Code 会话的 Job"));
            }
            // SAFETY：名稱結尾有 0；只要查詢、結束與放程序進去的權限、不繼承。
            let raw = unsafe {
                OpenJobObjectW(
                    JOB_OBJECT_QUERY | JOB_OBJECT_TERMINATE | JOB_OBJECT_ASSIGN_PROCESS,
                    0,
                    wide(name).as_ptr(),
                )
            };
            if raw.is_null() {
                return Err(io::Error::last_os_error());
            }
            Ok(Self {
                // SAFETY：OpenJobObjectW 剛給的代碼。
                handle: unsafe { OwnedHandle::from_raw_handle(raw) },
                name: Some(name.to_string()),
            })
        }

        pub fn name(&self) -> Option<&str> {
            self.name.as_deref()
        }

        pub(super) fn raw(&self) -> HANDLE {
            self.handle.as_raw_handle()
        }

        pub fn set_limits(&self, kill_on_close: bool) -> io::Result<()> {
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
            // 不設 BREAKAWAY_OK / SILENT_BREAKAWAY_OK，禁止任何子程序脫離本 Job。
            if kill_on_close {
                info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            }
            // SAFETY: self.raw() 有效且 info 大小正確。
            if unsafe {
                SetInformationJobObject(
                    self.raw(),
                    JobObjectExtendedLimitInformation,
                    (&info as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                    size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        pub fn assign(&self, child: &crate::system::process::Child) -> io::Result<()> {
            self.assign_raw(child.raw())
        }

        pub fn assign_raw(&self, process: HANDLE) -> io::Result<()> {
            // SAFETY：Job 與子程序的代碼都是自己拿著的。
            if unsafe { AssignProcessToJobObject(self.raw(), process) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        pub fn contains_pid(&self, pid: u32) -> bool {
            // SAFETY：只要最低的查詢權限、不繼承；代碼交給 OwnedHandle 關。
            let raw = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
            if raw.is_null() {
                return false;
            }
            // SAFETY：OpenProcess 剛給的代碼。
            let process = unsafe { OwnedHandle::from_raw_handle(raw) };
            contains(self.raw(), process.as_raw_handle()).unwrap_or(false)
        }

        pub fn members(&self) -> io::Result<Vec<u32>> {
            let own = std::process::id();
            let mut capacity = LIST_START;
            loop {
                let size = offset_of!(JOBOBJECT_BASIC_PROCESS_ID_LIST, ProcessIdList)
                    + capacity * size_of::<usize>();
                // usize 對齊的緩衝區，前面是兩個 u32 的數量，接著是 PID 的陣列。
                let mut buffer = vec![0usize; size.div_ceil(size_of::<usize>())];
                // SAFETY：緩衝區至少 `size` 個位元組。
                let ok = unsafe {
                    QueryInformationJobObject(
                        self.raw(),
                        JobObjectBasicProcessIdList,
                        buffer.as_mut_ptr().cast(),
                        size as u32,
                        null_mut(),
                    )
                } != 0;
                // SAFETY：緩衝區開頭就是 JOBOBJECT_BASIC_PROCESS_ID_LIST（對齊足夠）；兩個數量欄位不論成功或
                // ERROR_MORE_DATA 都寫好了。
                let header = unsafe {
                    std::ptr::read(buffer.as_ptr().cast::<JOBOBJECT_BASIC_PROCESS_ID_LIST>())
                };
                let assigned = header.NumberOfAssignedProcesses as usize;
                if !ok {
                    let error = io::Error::last_os_error();
                    if error.raw_os_error() == Some(ERROR_MORE_DATA as i32) && capacity < LIST_LIMIT
                    {
                        capacity = (assigned + 16).max(capacity * 2).min(LIST_LIMIT);
                        continue;
                    }
                    return Err(error);
                }
                let listed = (header.NumberOfProcessIdsInList as usize).min(capacity);
                if listed < assigned && capacity < LIST_LIMIT {
                    capacity = (assigned + 16).max(capacity * 2).min(LIST_LIMIT);
                    continue;
                }
                let offset =
                    offset_of!(JOBOBJECT_BASIC_PROCESS_ID_LIST, ProcessIdList) / size_of::<usize>();
                return Ok(buffer[offset..offset + listed]
                    .iter()
                    .map(|&pid| pid as u32)
                    .filter(|&pid| pid != own)
                    .collect());
            }
        }

        pub fn processes(&self) -> Vec<Proc> {
            self.members()
                .unwrap_or_default()
                .into_iter()
                .filter_map(|pid| {
                    let process = Queried::open(pid).ok()?;
                    // 列出來到打開之間 PID 可能換了人：打開的這一個還在 Job 裡才算。
                    contains(self.raw(), process.handle())
                        .unwrap_or(false)
                        .then(|| process.proc(pid))
                        .flatten()
                })
                .collect()
        }

        pub fn terminate(&self) -> io::Result<()> {
            if holds_self(self.raw())? {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "Job 里有 Tap-Code 自己，不结束",
                ));
            }
            // SAFETY：只結束這個 Job 裡的程序。
            if unsafe { TerminateJobObject(self.raw(), 1) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        pub fn end(&self, pid: u32, start: u64) -> io::Result<bool> {
            if pid == std::process::id() {
                return Ok(false);
            }
            // SAFETY：只要結束與查詢的權限、不繼承；代碼交給 OwnedHandle 關。開著代碼時 PID 不會被重用。
            let raw = unsafe {
                OpenProcess(
                    PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION,
                    0,
                    pid,
                )
            };
            if raw.is_null() {
                return Ok(false);
            }
            // SAFETY：OpenProcess 剛給的代碼。
            let process = unsafe { OwnedHandle::from_raw_handle(raw) };
            if !contains(self.raw(), process.as_raw_handle())? {
                return Ok(false);
            }
            let Ok(queried) = Queried::open(pid) else {
                return Ok(false);
            };
            // 啟動時間要對得上：拿著代碼的這一個是當初列出來的那一個。
            if queried.times().map(|(created, _)| created) != Some(start) {
                return Ok(false);
            }
            // SAFETY：只結束這一個（已確認在這個 Job 裡、啟動時間沒變）。
            if unsafe { TerminateProcess(process.as_raw_handle(), 1) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(true)
        }
    }
}

#[cfg(test)]
mod tests {
    #[cfg(windows)]
    mod windows_smoke {
        use super::super::*;
        use std::{
            process::{Command, Stdio},
            time::{Duration, Instant},
        };

        /// 開一個無害、會跑一陣子的命令（ping 自己），放進這個 Job；傳回它的程序代碼。
        fn pinger(job: &Job) -> (std::process::Child, crate::system::process::Child) {
            let child = Command::new("ping")
                .args(["-n", "60", "127.0.0.1"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            let handle = crate::system::process::Child::of_std(&child).unwrap();
            job.assign(&handle).unwrap();
            (child, handle)
        }

        fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
            let deadline = Instant::now() + Duration::from_secs(30);
            while !done() {
                assert!(Instant::now() < deadline, "30 秒內沒有{what}");
                std::thread::sleep(Duration::from_millis(20));
            }
        }

        #[test]
        fn windows_smoke_a_session_job_holds_its_processes_and_ends_only_them() {
            let session = uuid::Uuid::new_v4().to_string();
            let job = Job::create(&session).unwrap();
            let name = job.name().unwrap().to_string();
            assert!(name.starts_with(&format!("Local\\tap-code-{session}-")));
            // 只給目前使用者。
            assert!(crate::system::access::kernel_object_only_mine(job.0.raw()).unwrap());
            // 別的名稱、帶 `\` 的不開。
            assert!(Job::open("Local\\other").is_err());
            assert!(Job::open(&format!("{name}\\x")).is_err());
            let (mut first, first_handle) = pinger(&job);
            let (mut second, _second_handle) = pinger(&job);
            // 照名稱再打開一次（後端接回保管程序拿著的會話時就是這樣）：看得到同樣的成員。
            let opened = Job::open(&name).unwrap();
            let mut members = opened.members().unwrap();
            members.sort();
            let mut expected = vec![first.id(), second.id()];
            expected.sort();
            assert_eq!(members, expected);
            // 不含自己；讀數照 Job 裡的程序讀。
            assert!(!members.contains(&std::process::id()));
            let processes = opened.processes();
            assert_eq!(processes.len(), 2);
            let start = processes
                .iter()
                .find(|proc| proc.pid == first.id())
                .unwrap()
                .start;
            // 啟動時間對不上的不結束；對得上的只結束那一個。
            assert!(!opened.end(first.id(), start + 1).unwrap());
            assert!(opened.end(first.id(), start).unwrap());
            first.wait().unwrap();
            assert_eq!(first_handle.try_exit(), Some(1));
            assert!(second.try_wait().unwrap().is_none());
            // 不在 Job 裡的（自己）不結束。
            assert!(!opened.end(std::process::id(), 0).unwrap());
            // 整個結束：剩下的那一個也結束。
            opened.terminate().unwrap();
            second.wait().unwrap();
            wait_until("清空 Job", || opened.members().unwrap().is_empty());
            // 名稱帶隨機的一段：同一個會話再建一個不會撞到。
            let again = Job::create(&session).unwrap();
            assert_ne!(again.name(), job.name());
        }

        #[test]
        fn windows_smoke_kept_jobs_are_listed_and_forgotten() {
            let session = uuid::Uuid::new_v4().to_string();
            let job = Arc::new(Job::create(&session).unwrap());
            keep(&session, Arc::clone(&job));
            let (mut child, _handle) = pinger(&job);
            let listed = kept_members();
            assert!(listed
                .iter()
                .any(|(id, members)| id == &session && members == &vec![child.id()]));
            // 認得出程序在哪個會話的 Job 裡（團隊命令與 SessionStart hook 照它認呼叫的會話）；不在 Job 裡的不認。
            assert_eq!(session_of(child.id()).as_deref(), Some(session.as_str()));
            assert_eq!(session_of(std::process::id()), None);
            let start = kept_processes()
                .into_iter()
                .find(|proc| proc.pid == child.id())
                .unwrap()
                .start;
            assert!(end_kept(child.id(), start));
            child.wait().unwrap();
            forget(&session);
            assert!(kept().iter().all(|(id, _)| id != &session));
        }
    }
}
