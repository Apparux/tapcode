//! 偽終端（PTY）開啟與子程序啟動。
//!
//! Unix（Linux、macOS）沿用 `portable_pty`；Windows 直接呼叫 Win32 ConPTY：
//! - `CreatePseudoConsole` 使用 `dwFlags = 0`（標準 xterm VT 輸入模式），避開 `portable_pty 0.8.1` 硬編碼
//!   `PSEUDOCONSOLE_WIN32_INPUT_MODE` 在舊版 `conhost.exe` 造成的控制鍵與粘貼異常；當執行檔旁同時部署了
//!   `conpty.dll` 與 `OpenConsole.exe` 時，優先以 `LOAD_LIBRARY_SEARCH_APPLICATION_DIR` 安全載入同目錄的
//!   `conpty.dll`，否則退回系統 `kernel32.dll`；
//! - 子程序環境區塊只以目前程序環境（`std::env::vars_os()`）為基底套用 `env_remove`、`env` 與 `extra_env`（Windows
//!   依變數名不分大小寫去重並排序），不再讀取登錄檔 `HKLM`／`HKCU\Environment` 覆蓋或復活已清除的變數；
//! - 依子程序自身的 `PATH` 與 `PATHEXT` 解析執行檔（直接附加副檔名，不以 `with_extension` 破壞含點檔名），並以
//!   `WaitForSingleObject` 判斷程序結束、修正 `TerminateProcess` 的成功條件。

use anyhow::Result;
use portable_pty::{MasterPty, PtySize};
#[cfg(any(windows, test))]
use std::{
    collections::BTreeMap,
    ffi::{OsStr, OsString},
    path::PathBuf,
};
use std::{
    io::{Read, Write},
    path::Path,
};

/// 啟動終端子程序所需的完整參數與環境設定。
pub struct SpawnSpec<'a> {
    pub program: &'a Path,
    pub prefix_args: &'a [String],
    pub args: &'a [String],
    pub cwd: &'a Path,
    pub env: &'a [(String, String)],
    pub env_remove: &'a [String],
    pub extra_env: &'a [(String, String)],
    pub size: PtySize,
}

/// 已開啟的偽終端與啟動完成的子程序。
pub struct OpenedPty {
    pub master: Box<dyn MasterPty + Send>,
    pub reader: Box<dyn Read + Send>,
    pub writer: Box<dyn Write + Send>,
    pub child: Box<dyn portable_pty::Child + Send + Sync>,
}

/// 開啟偽終端並依 `spec` 啟動子程序。
pub fn open_and_spawn(spec: &SpawnSpec<'_>) -> Result<OpenedPty> {
    imp::open_and_spawn(spec)
}

/// 依 Windows 不分大小寫規則合併環境變數，保留最後一次指定的鍵名大小寫與隱藏磁碟變數（如 `=C:`）。
/// 跨平台編譯以便在 Linux 與 Windows 測試相同合併與排序規則。
#[cfg(any(windows, test))]
pub(crate) fn merge_windows_env(
    base: impl IntoIterator<Item = (OsString, OsString)>,
    env_remove: &[String],
    env: &[(String, String)],
    extra_env: &[(String, String)],
) -> Vec<(OsString, OsString)> {
    let mut map: BTreeMap<String, (OsString, OsString)> = BTreeMap::new();
    let key_of = |name: &OsStr| name.to_string_lossy().to_uppercase();
    for (name, value) in base {
        if name.is_empty() {
            continue;
        }
        map.insert(key_of(&name), (name, value));
    }
    for removed in env_remove {
        map.remove(&removed.to_uppercase());
    }
    for (name, value) in env.iter().chain(extra_env.iter()) {
        if name.is_empty() || name.contains('\0') || value.contains('\0') {
            continue;
        }
        let os_name = OsString::from(name);
        map.insert(key_of(&os_name), (os_name, OsString::from(value)));
    }
    map.into_values().collect()
}

/// 依 MSVCRT／`CommandLineToArgvW` 規則將單一參數跳脫並附加到命令列字串。
#[cfg(any(windows, test))]
pub(crate) fn append_windows_quoted(arg: &str, out: &mut String) {
    let needs_quotes = arg.is_empty()
        || arg
            .chars()
            .any(|c| matches!(c, ' ' | '\t' | '\n' | '\x0b' | '"'));
    if !needs_quotes {
        out.push_str(arg);
        return;
    }
    out.push('"');
    let mut backslashes = 0usize;
    for ch in arg.chars() {
        match ch {
            '\\' => backslashes += 1,
            '"' => {
                for _ in 0..(backslashes * 2 + 1) {
                    out.push('\\');
                }
                out.push('"');
                backslashes = 0;
            }
            _ => {
                for _ in 0..backslashes {
                    out.push('\\');
                }
                backslashes = 0;
                out.push(ch);
            }
        }
    }
    for _ in 0..(backslashes * 2) {
        out.push('\\');
    }
    out.push('"');
}

/// 依子程序 `PATH` 與 `PATHEXT` 在檔案系統尋找 Windows 執行檔；找不到時原樣傳回供 `CreateProcessW` 處理。
#[cfg(any(windows, test))]
pub(crate) fn resolve_windows_program(
    program: &Path,
    path_env: Option<&OsStr>,
    pathext_env: Option<&OsStr>,
) -> PathBuf {
    let raw = program.to_string_lossy();
    let exts: Vec<String> = pathext_env
        .map(|v| v.to_string_lossy().into_owned())
        .unwrap_or_else(|| ".COM;.EXE;.BAT;.CMD".to_string())
        .split(';')
        .map(str::trim)
        .filter(|ext| ext.len() > 1 && ext.starts_with('.'))
        .map(str::to_string)
        .collect();

    let try_candidates = |candidate: &Path| -> Option<PathBuf> {
        if candidate.is_file() {
            return Some(candidate.to_path_buf());
        }
        let name = candidate.file_name()?.to_string_lossy();
        for ext in &exts {
            if name.len() > ext.len() && name[name.len() - ext.len()..].eq_ignore_ascii_case(ext) {
                continue;
            }
            let with_ext = candidate.with_file_name(format!("{name}{ext}"));
            if with_ext.is_file() {
                return Some(with_ext);
            }
        }
        None
    };

    if program.is_absolute() || raw.contains(['\\', '/', ':']) {
        return try_candidates(program).unwrap_or_else(|| program.to_path_buf());
    }
    if let Some(paths) = path_env {
        for dir in std::env::split_paths(paths) {
            if dir.as_os_str().is_empty() {
                continue;
            }
            if let Some(found) = try_candidates(&dir.join(program)) {
                return found;
            }
        }
    }
    program.to_path_buf()
}

#[cfg(not(windows))]
mod imp {
    use super::{OpenedPty, SpawnSpec};
    use anyhow::Result;
    use portable_pty::{native_pty_system, CommandBuilder};

    pub fn open_and_spawn(spec: &SpawnSpec<'_>) -> Result<OpenedPty> {
        let pair = native_pty_system().openpty(spec.size)?;
        let mut command = CommandBuilder::new(spec.program);
        command.args(spec.prefix_args);
        command.args(spec.args);
        command.cwd(spec.cwd);
        for name in spec.env_remove {
            command.env_remove(name);
        }
        for (name, value) in spec.env.iter().chain(spec.extra_env.iter()) {
            command.env(name, value);
        }
        let reader = pair.master.try_clone_reader()?;
        let writer = pair.master.take_writer()?;
        let child = pair.slave.spawn_command(command)?;
        drop(pair.slave);
        Ok(OpenedPty {
            master: pair.master,
            reader,
            writer,
            child,
        })
    }
}

#[cfg(windows)]
mod imp {
    use super::{
        append_windows_quoted, merge_windows_env, resolve_windows_program, OpenedPty, SpawnSpec,
    };
    use anyhow::{bail, ensure, Context, Result};
    use portable_pty::{Child, ChildKiller, ExitStatus, MasterPty, PtySize};
    use std::{
        ffi::{OsStr, OsString},
        fs::File,
        io::{self, Read, Write},
        mem,
        os::windows::{
            ffi::OsStrExt,
            io::{AsRawHandle, FromRawHandle, OwnedHandle, RawHandle},
        },
        path::Path,
        ptr,
        sync::{Mutex, OnceLock},
    };
    use windows_sys::Win32::{
        Foundation::{
            ERROR_ACCESS_DENIED, HANDLE, HMODULE, INVALID_HANDLE_VALUE, S_OK, WAIT_FAILED,
            WAIT_OBJECT_0,
        },
        System::{
            Console::{ClosePseudoConsole, CreatePseudoConsole, ResizePseudoConsole, COORD, HPCON},
            LibraryLoader::{GetProcAddress, LoadLibraryExW, LOAD_LIBRARY_SEARCH_APPLICATION_DIR},
            Pipes::CreatePipe,
            Threading::{
                CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
                InitializeProcThreadAttributeList, TerminateProcess, UpdateProcThreadAttribute,
                WaitForSingleObject, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT,
                INFINITE, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, STARTF_USESTDHANDLES, STARTUPINFOEXW,
            },
        },
    };

    type CreatePseudoConsoleFn =
        unsafe extern "system" fn(COORD, HANDLE, HANDLE, u32, *mut HPCON) -> i32;
    type ResizePseudoConsoleFn = unsafe extern "system" fn(HPCON, COORD) -> i32;
    type ClosePseudoConsoleFn = unsafe extern "system" fn(HPCON);

    #[derive(Clone, Copy)]
    struct ConPtyApi {
        create: CreatePseudoConsoleFn,
        resize: ResizePseudoConsoleFn,
        close: ClosePseudoConsoleFn,
    }

    fn to_wide_nul(text: &OsStr) -> Vec<u16> {
        let mut wide: Vec<u16> = text.encode_wide().collect();
        wide.push(0);
        wide
    }

    fn sideloaded_conpty() -> Option<ConPtyApi> {
        let exe = std::env::current_exe().ok()?;
        let app_dir = exe.parent()?;
        if !app_dir.join("conpty.dll").is_file() || !app_dir.join("OpenConsole.exe").is_file() {
            return None;
        }
        let name = to_wide_nul(OsStr::new("conpty.dll"));
        // SAFETY：限定 LOAD_LIBRARY_SEARCH_APPLICATION_DIR 只從執行檔目錄載入，絕不搜尋工作目錄或 PATH。
        let module: HMODULE = unsafe {
            LoadLibraryExW(
                name.as_ptr(),
                ptr::null_mut(),
                LOAD_LIBRARY_SEARCH_APPLICATION_DIR,
            )
        };
        if module.is_null() {
            return None;
        }
        // SAFETY：載入的模組常駐至程序結束；三個匯出函式簽名與 Win32 ConPTY 官方定義完全一致。
        unsafe {
            let create = GetProcAddress(module, c"CreatePseudoConsole".as_ptr().cast())?;
            let resize = GetProcAddress(module, c"ResizePseudoConsole".as_ptr().cast())?;
            let close = GetProcAddress(module, c"ClosePseudoConsole".as_ptr().cast())?;
            Some(ConPtyApi {
                create: mem::transmute::<unsafe extern "system" fn() -> isize, CreatePseudoConsoleFn>(
                    create,
                ),
                resize: mem::transmute::<unsafe extern "system" fn() -> isize, ResizePseudoConsoleFn>(
                    resize,
                ),
                close: mem::transmute::<unsafe extern "system" fn() -> isize, ClosePseudoConsoleFn>(
                    close,
                ),
            })
        }
    }

    fn conpty_api() -> &'static ConPtyApi {
        static API: OnceLock<ConPtyApi> = OnceLock::new();
        API.get_or_init(|| {
            sideloaded_conpty().unwrap_or(ConPtyApi {
                create: CreatePseudoConsole,
                resize: ResizePseudoConsole,
                close: ClosePseudoConsole,
            })
        })
    }

    fn create_pipe() -> io::Result<(File, File)> {
        let mut read: HANDLE = ptr::null_mut();
        let mut write: HANDLE = ptr::null_mut();
        // SAFETY：預設安全屬性（不繼承控制代碼），成功時兩個代碼立即交由 File 管理生命週期。
        if unsafe { CreatePipe(&mut read, &mut write, ptr::null(), 0) } == 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：CreatePipe 剛建立的獨佔讀寫管線控制代碼。
        unsafe { Ok((File::from_raw_handle(read), File::from_raw_handle(write))) }
    }

    struct PseudoCon {
        hpc: HPCON,
        api: &'static ConPtyApi,
    }

    // SAFETY：HPCON 為 ConPTY 控制代碼，跨執行緒以 Mutex 同步調大小與釋放。
    unsafe impl Send for PseudoCon {}

    impl PseudoCon {
        fn new(size: PtySize, input: HANDLE, output: HANDLE) -> Result<Self> {
            let api = conpty_api();
            let coord = COORD {
                X: i16::try_from(size.cols).unwrap_or(80).max(1),
                Y: i16::try_from(size.rows).unwrap_or(24).max(1),
            };
            let mut hpc: HPCON = 0;
            // SAFETY：傳入有效讀寫管線代碼，dwFlags = 0 使用標準 xterm VT 輸入模式。
            let hr = unsafe { (api.create)(coord, input, output, 0, &mut hpc) };
            ensure!(
                hr == S_OK && hpc != 0,
                "建立 Windows ConPTY 失败（HRESULT 0x{:08X}）",
                hr as u32
            );
            Ok(Self { hpc, api })
        }

        fn resize(&self, size: PtySize) -> Result<()> {
            let coord = COORD {
                X: i16::try_from(size.cols).unwrap_or(80).max(1),
                Y: i16::try_from(size.rows).unwrap_or(24).max(1),
            };
            // SAFETY：hpc 由本結構持有且在鎖內呼叫。
            let hr = unsafe { (self.api.resize)(self.hpc, coord) };
            ensure!(
                hr == S_OK,
                "调整 Windows ConPTY 尺寸失败（HRESULT 0x{:08X}）",
                hr as u32
            );
            Ok(())
        }
    }

    impl Drop for PseudoCon {
        fn drop(&mut self) {
            // SAFETY：本結構獨佔 hpc，只在此處關閉一次。
            unsafe { (self.api.close)(self.hpc) };
        }
    }

    struct ProcThreadAttrs {
        buf: Vec<u8>,
    }

    impl ProcThreadAttrs {
        fn for_pseudoconsole(hpc: HPCON) -> Result<Self> {
            let mut size: usize = 0;
            // SAFETY：第一次傳空指標取得所需緩衝區大小。
            unsafe {
                InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut size);
            }
            ensure!(size > 0, "InitializeProcThreadAttributeList 未返回大小");
            let mut buf = vec![0u8; size];
            let list = buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
            // SAFETY：buf 長度等於查詢所得的 size。
            if unsafe { InitializeProcThreadAttributeList(list, 1, 0, &mut size) } == 0 {
                return Err(io::Error::last_os_error())
                    .context("InitializeProcThreadAttributeList 失败");
            }
            let attrs = Self { buf };
            // SAFETY：依 Win32 規範，PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE 的 lpValue 直接傳 HPCON 值本身（非指標位址）。
            let ok = unsafe {
                UpdateProcThreadAttribute(
                    attrs.as_mut_ptr(),
                    0,
                    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                    hpc as *const core::ffi::c_void,
                    mem::size_of::<HPCON>(),
                    ptr::null_mut(),
                    ptr::null(),
                )
            };
            if ok == 0 {
                return Err(io::Error::last_os_error())
                    .context("UpdateProcThreadAttribute(PSEUDOCONSOLE) 失败");
            }
            Ok(attrs)
        }

        fn as_mut_ptr(&self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
            self.buf.as_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST
        }
    }

    impl Drop for ProcThreadAttrs {
        fn drop(&mut self) {
            // SAFETY：建構成功後才建立本結構，此處釋放屬性清單。
            unsafe { DeleteProcThreadAttributeList(self.as_mut_ptr()) };
        }
    }

    struct MasterInner {
        con: PseudoCon,
        readable: File,
        writable: Option<File>,
        size: PtySize,
    }

    struct WinMasterPty {
        inner: Mutex<MasterInner>,
    }

    impl MasterPty for WinMasterPty {
        fn resize(&self, size: PtySize) -> Result<()> {
            let mut inner = self.inner.lock().unwrap();
            inner.con.resize(size)?;
            inner.size = size;
            Ok(())
        }

        fn get_size(&self) -> Result<PtySize> {
            Ok(self.inner.lock().unwrap().size)
        }

        fn try_clone_reader(&self) -> Result<Box<dyn Read + Send>> {
            let cloned = self.inner.lock().unwrap().readable.try_clone()?;
            Ok(Box::new(cloned))
        }

        fn take_writer(&self) -> Result<Box<dyn Write + Send>> {
            let writer = self
                .inner
                .lock()
                .unwrap()
                .writable
                .take()
                .context("ConPTY 写入端已被取走")?;
            Ok(Box::new(writer))
        }
    }

    #[derive(Debug)]
    struct WinChild {
        proc: Mutex<OwnedHandle>,
        pid: u32,
    }

    #[derive(Debug)]
    struct WinChildKiller {
        proc: OwnedHandle,
    }

    fn terminate_handle(raw: HANDLE) -> io::Result<()> {
        // SAFETY：raw 為呼叫方持有的子程序控制代碼。
        if unsafe { TerminateProcess(raw, 1) } != 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        // SAFETY：檢查是否已結束（已結束時 TerminateProcess 回 ERROR_ACCESS_DENIED）。
        if err.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32)
            && unsafe { WaitForSingleObject(raw, 0) } == WAIT_OBJECT_0
        {
            return Ok(());
        }
        Err(err)
    }

    impl ChildKiller for WinChildKiller {
        fn kill(&mut self) -> io::Result<()> {
            terminate_handle(self.proc.as_raw_handle())
        }

        fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
            let proc = self.proc.try_clone().expect("复制子进程控制代码失败");
            Box::new(Self { proc })
        }
    }

    impl ChildKiller for WinChild {
        fn kill(&mut self) -> io::Result<()> {
            let proc = self.proc.lock().unwrap();
            terminate_handle(proc.as_raw_handle())
        }

        fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
            let proc = self
                .proc
                .lock()
                .unwrap()
                .try_clone()
                .expect("复制子进程控制代码失败");
            Box::new(WinChildKiller { proc })
        }
    }

    impl Child for WinChild {
        fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
            let proc = self.proc.lock().unwrap();
            let raw = proc.as_raw_handle();
            // SAFETY：以 WaitForSingleObject 逾時 0 判斷是否結束，避免結束碼 259（STILL_ACTIVE）被誤判為仍在執行。
            if unsafe { WaitForSingleObject(raw, 0) } != WAIT_OBJECT_0 {
                return Ok(None);
            }
            let mut code: u32 = 1;
            // SAFETY：raw 有效，結果寫入 code。
            let ok = unsafe { GetExitCodeProcess(raw, &mut code) } != 0;
            Ok(Some(ExitStatus::with_exit_code(if ok { code } else { 1 })))
        }

        fn wait(&mut self) -> io::Result<ExitStatus> {
            if let Some(status) = self.try_wait()? {
                return Ok(status);
            }
            let cloned = self.proc.lock().unwrap().try_clone()?;
            let raw = cloned.as_raw_handle();
            // SAFETY：等待子程序控制代碼結束。
            if unsafe { WaitForSingleObject(raw, INFINITE) } == WAIT_FAILED {
                return Err(io::Error::last_os_error());
            }
            let mut code: u32 = 1;
            // SAFETY：同上。
            let ok = unsafe { GetExitCodeProcess(raw, &mut code) } != 0;
            Ok(ExitStatus::with_exit_code(if ok { code } else { 1 }))
        }

        fn process_id(&self) -> Option<u32> {
            (self.pid != 0).then_some(self.pid)
        }

        fn as_raw_handle(&self) -> Option<RawHandle> {
            Some(self.proc.lock().unwrap().as_raw_handle())
        }
    }

    fn encode_env_block(vars: &[(OsString, OsString)]) -> Vec<u16> {
        let mut block = Vec::new();
        for (name, value) in vars {
            block.extend(name.encode_wide());
            block.push(u16::from(b'='));
            block.extend(value.encode_wide());
            block.push(0);
        }
        block.push(0);
        block
    }

    pub fn open_and_spawn(spec: &SpawnSpec<'_>) -> Result<OpenedPty> {
        let (in_read, in_write) = create_pipe().context("建立 ConPTY 输入管线失败")?;
        let (out_read, out_write) = create_pipe().context("建立 ConPTY 输出管线失败")?;
        let con = PseudoCon::new(
            spec.size,
            in_read.as_raw_handle(),
            out_write.as_raw_handle(),
        )?;
        // CreatePseudoConsole 已複製這兩端給 conhost；立即關閉父程序副本，確保 ClosePseudoConsole 後讀取端能收到 EOF。
        drop(in_read);
        drop(out_write);

        let merged_env = merge_windows_env(
            std::env::vars_os(),
            spec.env_remove,
            spec.env,
            spec.extra_env,
        );
        let find_env = |target: &str| -> Option<&OsStr> {
            merged_env
                .iter()
                .find(|(k, _)| k.to_string_lossy().eq_ignore_ascii_case(target))
                .map(|(_, v)| v.as_os_str())
        };
        let resolved = resolve_windows_program(spec.program, find_env("PATH"), find_env("PATHEXT"));

        let mut cmdline = String::new();
        append_windows_quoted(&resolved.to_string_lossy(), &mut cmdline);
        for arg in spec.prefix_args.iter().chain(spec.args.iter()) {
            ensure!(!arg.contains('\0'), "命令行参数不能包含空字节");
            cmdline.push(' ');
            append_windows_quoted(arg, &mut cmdline);
        }
        let mut cmdline_wide = to_wide_nul(OsStr::new(&cmdline));
        let app_wide = resolved
            .is_file()
            .then(|| to_wide_nul(resolved.as_os_str()));
        let env_block = encode_env_block(&merged_env);

        let cwd_dir = if spec.cwd.is_dir() {
            Some(if spec.cwd.is_relative() {
                std::env::current_dir()
                    .map(|base| base.join(spec.cwd))
                    .unwrap_or_else(|_| spec.cwd.to_path_buf())
            } else {
                spec.cwd.to_path_buf()
            })
        } else {
            find_env("USERPROFILE")
                .map(Path::new)
                .filter(|p| p.is_dir())
                .map(Path::to_path_buf)
        };
        let cwd_wide = cwd_dir.as_ref().map(|d| to_wide_nul(d.as_os_str()));

        let attrs = ProcThreadAttrs::for_pseudoconsole(con.hpc)?;
        // SAFETY：STARTUPINFOEXW 為純資料結構，零初始化後填入 cb、標準控制代碼與偽終端屬性清單。
        let mut si: STARTUPINFOEXW = unsafe { mem::zeroed() };
        si.StartupInfo.cb = mem::size_of::<STARTUPINFOEXW>() as u32;
        // 避免繼承父程序被重導向到日誌檔的標準輸入／輸出代碼，強制交由 ConPTY 接管。
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdInput = INVALID_HANDLE_VALUE;
        si.StartupInfo.hStdOutput = INVALID_HANDLE_VALUE;
        si.StartupInfo.hStdError = INVALID_HANDLE_VALUE;
        si.lpAttributeList = attrs.as_mut_ptr();

        // SAFETY：純資料輸出結構。
        let mut pi: PROCESS_INFORMATION = unsafe { mem::zeroed() };
        // SAFETY：所有寬字串緩衝區與屬性清單在呼叫期間均有效且以 NUL 結尾，bInheritHandles = 0 不洩漏父程序控制代碼。
        let spawned = unsafe {
            CreateProcessW(
                app_wide.as_ref().map_or(ptr::null(), |w| w.as_ptr()),
                cmdline_wide.as_mut_ptr(),
                ptr::null(),
                ptr::null(),
                0,
                EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                env_block.as_ptr().cast(),
                cwd_wide.as_ref().map_or(ptr::null(), |w| w.as_ptr()),
                &si.StartupInfo,
                &mut pi,
            )
        };
        if spawned == 0 {
            let err = io::Error::last_os_error();
            bail!(
                "启动终端进程 `{}`（工作目录 `{}`）失败：{err}",
                resolved.display(),
                spec.cwd.display()
            );
        }
        // SAFETY：CreateProcessW 成功回傳的新程序與主執行緒控制代碼立即交由 OwnedHandle 管理。
        let _thread = unsafe { OwnedHandle::from_raw_handle(pi.hThread) };
        let proc = unsafe { OwnedHandle::from_raw_handle(pi.hProcess) };

        let master = WinMasterPty {
            inner: Mutex::new(MasterInner {
                con,
                readable: out_read,
                writable: Some(in_write),
                size: spec.size,
            }),
        };
        let reader = master.try_clone_reader()?;
        let writer = master.take_writer()?;
        let child = Box::new(WinChild {
            proc: Mutex::new(proc),
            pid: pi.dwProcessId,
        });
        Ok(OpenedPty {
            master: Box::new(master),
            reader,
            writer,
            child,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_env_merge_deduplicates_case_insensitively_without_registry_resurrection() {
        let base = vec![
            (
                OsString::from("Path"),
                OsString::from(r"C:\Windows\System32"),
            ),
            (
                OsString::from("HTTP_PROXY"),
                OsString::from("http://127.0.0.1:7890"),
            ),
            (
                OsString::from("TAP_CODE_SESSION"),
                OsString::from("old-parent"),
            ),
            (OsString::from("=C:"), OsString::from(r"C:\Work")),
        ];
        let merged = merge_windows_env(
            base,
            &["tap_code_session".into(), "http_proxy".into()],
            &[
                ("PATH".into(), r"C:\Tools;C:\Windows\System32".into()),
                ("TAP_CODE_SESSION".into(), "new-child".into()),
            ],
            &[("NODE_PATH".into(), r"C:\Node\node_modules".into())],
        );
        let pairs: Vec<(String, String)> = merged
            .into_iter()
            .map(|(k, v)| {
                (
                    k.to_string_lossy().into_owned(),
                    v.to_string_lossy().into_owned(),
                )
            })
            .collect();
        assert_eq!(
            pairs,
            vec![
                ("=C:".into(), r"C:\Work".into()),
                ("NODE_PATH".into(), r"C:\Node\node_modules".into()),
                ("PATH".into(), r"C:\Tools;C:\Windows\System32".into()),
                ("TAP_CODE_SESSION".into(), "new-child".into()),
            ]
        );
    }

    #[test]
    fn windows_argument_quoting_preserves_embedded_quotes_and_trailing_backslashes() {
        let mut out = String::new();
        append_windows_quoted(r"C:\Program Files\Tap-Code\tap-code-server.exe", &mut out);
        assert_eq!(out, r#""C:\Program Files\Tap-Code\tap-code-server.exe""#);

        let mut dir = String::new();
        append_windows_quoted(r"C:\Users\demo\ trailing\", &mut dir);
        assert_eq!(dir, r#""C:\Users\demo\ trailing\\""#);

        let mut hook = String::new();
        append_windows_quoted(
            r#"hooks.PermissionRequest=[{command="\"a\\b\""}]"#,
            &mut hook,
        );
        assert_eq!(
            hook,
            r#""hooks.PermissionRequest=[{command=\"\\\"a\\b\\\"\"}]""#
        );

        let mut empty = String::new();
        append_windows_quoted("", &mut empty);
        assert_eq!(empty, "\"\"");
    }

    #[test]
    fn windows_program_resolution_appends_pathext_without_clobbering_dots_or_empty_entries() {
        let dir = tempfile::tempdir().unwrap();
        let dotted = dir.path().join("codex-0.177.EXE");
        std::fs::write(&dotted, b"stub").unwrap();
        let path_env = std::env::join_paths([dir.path()]).unwrap();
        // PATHEXT 含前後空段與大小寫副檔名時不會 panic，且保留檔名中的 `.177` 圓點。
        let found = resolve_windows_program(
            Path::new("codex-0.177"),
            Some(&path_env),
            Some(OsStr::new(";.COM;.EXE;")),
        );
        assert_eq!(found, dotted);
    }

    #[cfg(windows)]
    #[test]
    fn windows_smoke_native_conpty_spawns_io_resizes_and_cleans_env() {
        use std::sync::mpsc;
        use std::time::{Duration, Instant};

        let cwd = std::env::temp_dir();
        let mut opened = open_and_spawn(&SpawnSpec {
            program: Path::new("cmd.exe"),
            prefix_args: &[],
            args: &["/d".into(), "/q".into()],
            cwd: &cwd,
            env: &[("TAP_CONPTY_CHECK".into(), "ok_vt_mode".into())],
            env_remove: &[],
            extra_env: &[],
            size: PtySize {
                rows: 24,
                cols: 80,
                pixel_width: 0,
                pixel_height: 0,
            },
        })
        .unwrap();

        opened
            .master
            .resize(PtySize {
                rows: 30,
                cols: 100,
                pixel_width: 0,
                pixel_height: 0,
            })
            .unwrap();
        assert_eq!(opened.master.get_size().unwrap().cols, 100);

        let (tx, rx) = mpsc::channel();
        let mut reader = opened.reader;
        std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            while let Ok(n @ 1..) = reader.read(&mut buf) {
                if tx.send(buf[..n].to_vec()).is_err() {
                    break;
                }
            }
        });

        opened
            .writer
            .write_all(b"echo %TAP_CONPTY_CHECK%\r\nexit 259\r\n")
            .unwrap();
        opened.writer.flush().unwrap();

        let deadline = Instant::now() + Duration::from_secs(15);
        let mut seen = Vec::new();
        while !String::from_utf8_lossy(&seen).contains("ok_vt_mode") {
            let remain = deadline.saturating_duration_since(Instant::now());
            seen.extend(rx.recv_timeout(remain).expect("未读到 ConPTY 输出"));
        }
        let status = opened.child.wait().unwrap();
        assert_eq!(status.exit_code(), 259);
        drop(opened.master);
    }
}
