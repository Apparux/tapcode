//! 本機通訊：同一台機器上、同一個使用者的程序之間的連線。保管程序（holder.rs，後端與保管程序之間）、
//! 審批 hook 與團隊協調命令（approvals.rs 的 `hooks.sock`）共用，呼叫的一方只用這裡的型別。
//!
//! Unix（Linux、macOS）是 Unix domain socket：路徑由 sockets.rs 算（太長時改放 /tmp 底下的私有資料夾），
//! socket 檔只給自己（0600）。
//!
//! Windows 是 named pipe（同步的這一組，保管程序用）。名稱是 `\\.\pipe\tap-code-<隨機>`，寫在原本 socket 的
//! 路徑上的標記檔裡（資料目錄只給自己；連的一方照它找 pipe，保管程序照它的檔案識別看自己還在不在）。pipe 建立
//! 時只給目前使用者（`access::OnlyMine`，不給 Everyone 與其他使用者）、不接受遠端的連線
//! （`PIPE_REJECT_REMOTE_CLIENTS`）、第一個 instance 帶 `FILE_FLAG_FIRST_PIPE_INSTANCE`（已經有同名的就不開）。
//! 取代 Unix 的 uid 與 0700 檢查：連進來時以 `GetNamedPipeClientProcessId` 找到對方的程序、核對它的使用者 SID
//! （不是自己的就斷開）；連的一方也核對 pipe 另一端（`GetNamedPipeServerProcessId`）是自己的使用者，別的使用者
//! 搶先開了同名的 pipe 也攔不到送給 CLI 的輸入。讀寫用 overlapped I/O：同步的代碼在同一個檔案物件上的讀與寫會
//! 排隊，一條執行緒在讀的時候另一條寫不出去。
//!
//! 非同步的 `AsyncListener`、`AsyncStream`（後端收 hook 與團隊命令）在 Windows 用 tokio 的 named pipe，權限與核對
//! 跟同步的一樣：只給目前使用者、不接受遠端、第一個 instance 帶 `FILE_FLAG_FIRST_PIPE_INSTANCE`，連進來時核對對方
//! 程序的使用者 SID；`peer_pid` 是 `GetNamedPipeClientProcessId` 給的（核心給的，對方無法偽造）。連的一方（hook
//! 子命令、`tap-code-server team`）用同步的 `Stream`。
//!
//! 同步的 `Stream`、`Listener` 給保管程序與 hook 子命令（短命的程序，不開 tokio）；非同步的 `AsyncListener`、
//! `AsyncStream` 給後端收 hook 與團隊命令。

use std::{
    io::{self, Read, Write},
    path::Path,
    time::Duration,
};

/// 這個系統有沒有同步的本機通訊（保管程序用；沒有時後端照 `TAP_CODE_HOLD=0` 自己開終端）。
pub const SUPPORTED: bool = cfg!(any(unix, windows));

/// 這個系統有沒有非同步的本機通訊（後端收審批 hook 與團隊命令的 `hooks.sock`；沒有時 hook 與團隊命令都不用）。
pub const ASYNC_SUPPORTED: bool = cfg!(any(unix, windows));

/// 一條連線（同步）。
pub struct Stream(imp::Stream);

impl Stream {
    pub fn connect(path: &Path) -> io::Result<Self> {
        imp::Stream::connect(path).map(Self)
    }

    /// 同一條連線的另一個把手（一邊讀、一邊寫）。
    pub fn try_clone(&self) -> io::Result<Self> {
        self.0.try_clone().map(Self)
    }

    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.0.set_read_timeout(timeout)
    }

    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.0.set_write_timeout(timeout)
    }

    /// 兩個方向都關掉：另一頭讀到結尾，拿著另一個把手、正在讀的執行緒也醒過來。
    pub fn shutdown(&self) -> io::Result<()> {
        self.0.shutdown()
    }
}

impl Read for Stream {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        self.0.read(buffer)
    }
}

impl Read for &Stream {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        (&self.0).read(buffer)
    }
}

impl Write for Stream {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        self.0.write(data)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

impl Write for &Stream {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        (&self.0).write(data)
    }

    fn flush(&mut self) -> io::Result<()> {
        (&self.0).flush()
    }
}

/// 等別人連進來（同步）。
pub struct Listener(imp::Listener);

impl Listener {
    /// 在這個位置開一個只有自己連得進來的：先拿掉留下的舊檔，開好之後 socket 檔只給自己（0600）。
    pub fn bind_private(path: &Path) -> io::Result<Self> {
        imp::Listener::bind_private(path).map(Self)
    }

    /// 等下一條連線。
    pub fn accept(&self) -> io::Result<Stream> {
        self.0.accept().map(Stream)
    }

    /// 一條一條等下去（失敗的那一次也交出去，呼叫的一方自己決定略過）。
    pub fn incoming(&self) -> impl Iterator<Item = io::Result<Stream>> + '_ {
        std::iter::repeat_with(|| self.accept())
    }
}

/// 等別人連進來（非同步，後端用）。
pub struct AsyncListener(imp::AsyncListener);

impl AsyncListener {
    /// 同 `Listener::bind_private`。要在 tokio 的執行環境裡呼叫。
    pub fn bind_private(path: &Path) -> io::Result<Self> {
        imp::AsyncListener::bind_private(path).map(Self)
    }

    pub async fn accept(&self) -> io::Result<AsyncStream> {
        self.0.accept().await.map(AsyncStream)
    }

    /// Windows：寫在標記檔裡的 pipe 名稱（收尾時照它確認標記檔還是自己的才清，見 `owns_marker`）。
    #[cfg(windows)]
    pub fn pipe_name(&self) -> &str {
        self.0.pipe_name()
    }
}

/// Windows：標記檔裡寫的是不是這個 pipe 名稱（內容不合規、讀不到都不是）。只清自己的標記檔：重啟後別的執行內核
/// 已寫了新名稱時不動它。
#[cfg(windows)]
pub fn owns_marker(path: &Path, pipe: &str) -> bool {
    imp::read_marker(path).is_ok_and(|name| name == pipe)
}

/// Windows：非同步地連上標記檔指的本機 pipe（核心池的 helper 用），見 `imp::connect_client`。
#[cfg(windows)]
pub async fn connect_client(
    path: &Path,
) -> io::Result<tokio::net::windows::named_pipe::NamedPipeClient> {
    imp::connect_client(path).await
}

/// 一條連線（非同步）。
pub struct AsyncStream(imp::AsyncStream);

/// 拆開的讀與寫兩頭。
pub type AsyncReadHalf = imp::AsyncReadHalf;
pub type AsyncWriteHalf = imp::AsyncWriteHalf;

impl AsyncStream {
    /// 連線另一端的程序（核心給的，對方無法偽造）；問不到時是 `None`。團隊協調命令照它認出是哪個會話在問。
    pub fn peer_pid(&self) -> Option<u32> {
        self.0.peer_pid()
    }

    pub fn into_split(self) -> (AsyncReadHalf, AsyncWriteHalf) {
        self.0.into_split()
    }
}

#[cfg(unix)]
mod imp {
    use std::{
        io::{self, Read, Write},
        os::unix::{
            fs::PermissionsExt,
            net::{UnixListener, UnixStream},
        },
        path::Path,
        time::Duration,
    };

    pub struct Stream(UnixStream);

    impl Stream {
        pub fn connect(path: &Path) -> io::Result<Self> {
            UnixStream::connect(path).map(Self)
        }

        pub fn try_clone(&self) -> io::Result<Self> {
            self.0.try_clone().map(Self)
        }

        pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            self.0.set_read_timeout(timeout)
        }

        pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            self.0.set_write_timeout(timeout)
        }

        pub fn shutdown(&self) -> io::Result<()> {
            self.0.shutdown(std::net::Shutdown::Both)
        }
    }

    impl Read for Stream {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.0.read(buffer)
        }
    }

    impl Read for &Stream {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            (&self.0).read(buffer)
        }
    }

    impl Write for Stream {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.0.write(data)
        }

        fn flush(&mut self) -> io::Result<()> {
            self.0.flush()
        }
    }

    impl Write for &Stream {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            (&self.0).write(data)
        }

        fn flush(&mut self) -> io::Result<()> {
            (&self.0).flush()
        }
    }

    /// 開之前拿掉留下的舊檔（上一次沒收好的）；開好之後只給自己讀寫。改權限失敗不算開不成：
    /// 放 socket 的資料夾本來就只給自己（資料目錄，或 sockets.rs 檢查過的私有資料夾）。
    fn private(path: &Path) {
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }

    pub struct Listener(UnixListener);

    impl Listener {
        pub fn bind_private(path: &Path) -> io::Result<Self> {
            let _ = std::fs::remove_file(path);
            let listener = UnixListener::bind(path)?;
            private(path);
            Ok(Self(listener))
        }

        pub fn accept(&self) -> io::Result<Stream> {
            self.0.accept().map(|(stream, _)| Stream(stream))
        }
    }

    pub struct AsyncListener(tokio::net::UnixListener);

    impl AsyncListener {
        pub fn bind_private(path: &Path) -> io::Result<Self> {
            let _ = std::fs::remove_file(path);
            let listener = tokio::net::UnixListener::bind(path)?;
            private(path);
            Ok(Self(listener))
        }

        pub async fn accept(&self) -> io::Result<AsyncStream> {
            self.0.accept().await.map(|(stream, _)| AsyncStream(stream))
        }
    }

    pub struct AsyncStream(tokio::net::UnixStream);

    pub type AsyncReadHalf = tokio::net::unix::OwnedReadHalf;
    pub type AsyncWriteHalf = tokio::net::unix::OwnedWriteHalf;

    impl AsyncStream {
        pub fn peer_pid(&self) -> Option<u32> {
            self.0
                .peer_cred()
                .ok()
                .and_then(|cred| cred.pid())
                .and_then(|pid| u32::try_from(pid).ok())
        }

        pub fn into_split(self) -> (AsyncReadHalf, AsyncWriteHalf) {
            self.0.into_split()
        }
    }
}

/// 還沒接上本機通訊的系統（Unix、Windows 以外）：開與連都回「不支援」，所以拿不到連線，連線的型別裝的是沒有值的
/// `Infallible`，各方法不會被呼叫到。欄位不公開：呼叫的一方看不出型別沒有值，才不會把拿到連線之後的程式碼判成
/// 走不到而發警告。
#[cfg(not(any(unix, windows)))]
mod unsupported_async {
    use std::{
        convert::Infallible,
        io,
        path::Path,
        pin::Pin,
        task::{Context, Poll},
    };
    use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

    fn unsupported() -> io::Error {
        io::Error::new(io::ErrorKind::Unsupported, "当前系统尚未支持本机连接")
    }

    pub struct AsyncListener(Infallible);

    impl AsyncListener {
        pub fn bind_private(_path: &Path) -> io::Result<Self> {
            Err(unsupported())
        }

        pub async fn accept(&self) -> io::Result<AsyncStream> {
            match self.0 {}
        }
    }

    pub struct AsyncStream(Infallible);

    pub struct AsyncReadHalf(Infallible);
    pub struct AsyncWriteHalf(Infallible);

    impl AsyncStream {
        pub fn peer_pid(&self) -> Option<u32> {
            match self.0 {}
        }

        pub fn into_split(self) -> (AsyncReadHalf, AsyncWriteHalf) {
            match self.0 {}
        }
    }

    impl AsyncRead for AsyncReadHalf {
        fn poll_read(
            self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
            _buf: &mut ReadBuf<'_>,
        ) -> Poll<io::Result<()>> {
            match self.get_mut().0 {}
        }
    }

    impl AsyncWrite for AsyncWriteHalf {
        fn poll_write(
            self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
            _buf: &[u8],
        ) -> Poll<io::Result<usize>> {
            match self.get_mut().0 {}
        }

        fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            match self.get_mut().0 {}
        }

        fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            match self.get_mut().0 {}
        }
    }
}

#[cfg(not(any(unix, windows)))]
mod unsupported_sync {
    use std::{
        convert::Infallible,
        io::{self, Read, Write},
        path::Path,
        time::Duration,
    };

    fn unsupported() -> io::Error {
        io::Error::new(io::ErrorKind::Unsupported, "当前系统尚未支持本机连接")
    }

    pub struct Stream(Infallible);

    impl Stream {
        pub fn connect(_path: &Path) -> io::Result<Self> {
            Err(unsupported())
        }

        pub fn try_clone(&self) -> io::Result<Self> {
            match self.0 {}
        }

        pub fn set_read_timeout(&self, _timeout: Option<Duration>) -> io::Result<()> {
            match self.0 {}
        }

        pub fn set_write_timeout(&self, _timeout: Option<Duration>) -> io::Result<()> {
            match self.0 {}
        }

        pub fn shutdown(&self) -> io::Result<()> {
            match self.0 {}
        }
    }

    impl Read for Stream {
        fn read(&mut self, _buffer: &mut [u8]) -> io::Result<usize> {
            match self.0 {}
        }
    }

    impl Read for &Stream {
        fn read(&mut self, _buffer: &mut [u8]) -> io::Result<usize> {
            match self.0 {}
        }
    }

    impl Write for Stream {
        fn write(&mut self, _data: &[u8]) -> io::Result<usize> {
            match self.0 {}
        }

        fn flush(&mut self) -> io::Result<()> {
            match self.0 {}
        }
    }

    impl Write for &Stream {
        fn write(&mut self, _data: &[u8]) -> io::Result<usize> {
            match self.0 {}
        }

        fn flush(&mut self) -> io::Result<()> {
            match self.0 {}
        }
    }

    pub struct Listener(Infallible);

    impl Listener {
        pub fn bind_private(_path: &Path) -> io::Result<Self> {
            Err(unsupported())
        }

        pub fn accept(&self) -> io::Result<Stream> {
            match self.0 {}
        }
    }
}

#[cfg(not(any(unix, windows)))]
mod imp {
    pub use super::unsupported_async::{AsyncListener, AsyncReadHalf, AsyncStream, AsyncWriteHalf};
    pub use super::unsupported_sync::{Listener, Stream};
}

/// Windows：同步的是 named pipe（見最上面的說明），非同步的還不支援。
#[cfg(windows)]
mod imp {
    use crate::system::access::{OnlyMine, User};
    use std::{
        io::{self, Read, Write},
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        path::Path,
        ptr::null_mut,
        sync::{
            atomic::{AtomicBool, Ordering},
            Arc, Mutex, RwLock,
        },
        time::{Duration, Instant},
    };
    use tokio::net::windows::named_pipe::{NamedPipeServer, PipeMode, ServerOptions};
    use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
    use windows_sys::Win32::{
        Foundation::{
            GetLastError, ERROR_BROKEN_PIPE, ERROR_IO_PENDING, ERROR_NO_DATA,
            ERROR_OPERATION_ABORTED, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED,
            ERROR_PIPE_NOT_CONNECTED, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE,
            WAIT_TIMEOUT,
        },
        Storage::FileSystem::{
            CreateFileW, ReadFile, WriteFile, FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED,
            OPEN_EXISTING, PIPE_ACCESS_DUPLEX, SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT,
        },
        System::{
            Pipes::{
                ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe,
                GetNamedPipeClientProcessId, GetNamedPipeServerProcessId, WaitNamedPipeW,
                PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE,
                PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
            },
            Threading::{CreateEventW, WaitForSingleObject, INFINITE},
            IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED},
        },
    };

    /// pipe 名稱的開頭：標記檔裡寫的不是這樣開頭、後面不是 32 個十六進位字的，不連（標記檔被換掉時不連到
    /// 別的 pipe）。
    const PREFIX: &str = r"\\.\pipe\tap-code-";
    /// pipe 兩個方向的緩衝區。
    const BUFFER: u32 = 64 * 1024;
    /// 標記檔最多讀這麼多（裡面只有 pipe 的名稱）。
    const MARKER_LIMIT: u64 = 256;
    /// 所有的 instance 都在忙時，連的一方最多等這麼久。
    const BUSY_WAIT: Duration = Duration::from_secs(5);

    pub(super) fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(Some(0)).collect()
    }

    fn last_error() -> u32 {
        // SAFETY：讀這條執行緒上一個 Win32 錯誤碼。
        unsafe { GetLastError() }
    }

    /// 連線另一端（或這一頭）已經關了。
    fn disconnected(code: u32) -> bool {
        matches!(
            code,
            ERROR_BROKEN_PIPE | ERROR_PIPE_NOT_CONNECTED | ERROR_NO_DATA
        )
    }

    fn closed() -> io::Error {
        io::Error::new(io::ErrorKind::BrokenPipe, "连接已经关闭")
    }

    /// 這次讀寫用的事件（手動重設、一開始沒有訊號），用完就關。
    struct Event(OwnedHandle);

    impl Event {
        fn new() -> io::Result<Self> {
            // SAFETY：不具名、不繼承；傳回的代碼交給 OwnedHandle 關。
            let raw = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
            if raw.is_null() {
                return Err(io::Error::last_os_error());
            }
            // SAFETY：CreateEventW 剛給的代碼。
            Ok(Self(unsafe { OwnedHandle::from_raw_handle(raw) }))
        }
    }

    /// 等一次 overlapped 的操作結束：`started` 是發起時的結果。逾時或這一頭關了就取消，並一定等到它真的結束
    /// （完成或取消）才傳回，OVERLAPPED 與緩衝區不會在操作進行中被放掉。
    fn finish(
        handle: HANDLE,
        overlapped: &OVERLAPPED,
        event: &Event,
        started: bool,
        timeout: Option<Duration>,
        closing: &AtomicBool,
    ) -> io::Result<usize> {
        let mut timed_out = false;
        if !started {
            let code = last_error();
            if code != ERROR_IO_PENDING {
                return Err(io::Error::from_raw_os_error(code as i32));
            }
            // 發起之後才看到這一頭要關：自己取消（見 `Pipe::shutdown`）。
            if closing.load(Ordering::SeqCst) {
                // SAFETY：只取消這一次的操作。
                unsafe { CancelIoEx(handle, overlapped) };
            }
            let wait = timeout.map_or(INFINITE, |timeout| {
                timeout.as_millis().clamp(1, u128::from(INFINITE - 1)) as u32
            });
            // SAFETY：事件是這次操作自己的。
            if unsafe { WaitForSingleObject(event.0.as_raw_handle(), wait) } == WAIT_TIMEOUT {
                timed_out = true;
                // SAFETY：只取消這一次的操作。
                unsafe { CancelIoEx(handle, overlapped) };
            }
        }
        let mut done = 0u32;
        // SAFETY：等到這次操作結束（bWait），結果只寫進 `done`。
        if unsafe { GetOverlappedResult(handle, overlapped, &mut done, 1) } == 0 {
            let code = last_error();
            if code == ERROR_OPERATION_ABORTED {
                return Err(if timed_out {
                    io::Error::new(io::ErrorKind::TimedOut, "本机连接读写超时")
                } else {
                    closed()
                });
            }
            return Err(io::Error::from_raw_os_error(code as i32));
        }
        Ok(done as usize)
    }

    /// 一條 pipe 連線（兩頭都是）：同一條連線的把手（`try_clone`）共用這一份。
    struct Pipe {
        /// 關掉時（`shutdown`）換成 `None`：等進行中的讀寫都放開讀鎖才關代碼。
        handle: RwLock<Option<OwnedHandle>>,
        closing: AtomicBool,
        read_timeout: Mutex<Option<Duration>>,
        write_timeout: Mutex<Option<Duration>>,
    }

    impl Pipe {
        fn new(handle: OwnedHandle) -> Arc<Self> {
            Arc::new(Self {
                handle: RwLock::new(Some(handle)),
                closing: AtomicBool::new(false),
                read_timeout: Mutex::new(None),
                write_timeout: Mutex::new(None),
            })
        }

        /// 做一次讀或寫：`start` 以這個代碼與 OVERLAPPED 發起，傳回發起時的結果。
        fn transfer(
            &self,
            timeout: Option<Duration>,
            start: impl FnOnce(HANDLE, *mut OVERLAPPED) -> bool,
        ) -> io::Result<usize> {
            let guard = self.handle.read().unwrap();
            let Some(handle) = guard
                .as_ref()
                .filter(|_| !self.closing.load(Ordering::SeqCst))
            else {
                return Err(closed());
            };
            let raw = handle.as_raw_handle();
            let event = Event::new()?;
            // SAFETY：純資料的結構，全為 0 是合法的值；只填事件。
            let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
            overlapped.hEvent = event.0.as_raw_handle();
            let started = start(raw, &mut overlapped);
            finish(raw, &overlapped, &event, started, timeout, &self.closing)
        }

        fn read(&self, buffer: &mut [u8]) -> io::Result<usize> {
            if buffer.is_empty() {
                return Ok(0);
            }
            let timeout = *self.read_timeout.lock().unwrap();
            let length = buffer.len().min(u32::MAX as usize) as u32;
            loop {
                let result = self.transfer(timeout, |handle, overlapped| {
                    // SAFETY：緩衝區有 `length` 個位元組，活到 `transfer` 等這次操作結束為止。
                    let started = unsafe {
                        ReadFile(handle, buffer.as_mut_ptr(), length, null_mut(), overlapped)
                    };
                    started != 0
                });
                match result {
                    // 另一頭寫了 0 個位元組（這裡不會這樣寫）：不是結尾，再讀。
                    Ok(0) => continue,
                    Ok(read) => return Ok(read),
                    // 另一頭關了、這一頭關了：讀到結尾（跟 Unix 的 socket 一樣）。
                    Err(error)
                        if error.kind() == io::ErrorKind::BrokenPipe
                            || error
                                .raw_os_error()
                                .is_some_and(|code| disconnected(code as u32)) =>
                    {
                        return Ok(0)
                    }
                    Err(error) => return Err(error),
                }
            }
        }

        fn write(&self, data: &[u8]) -> io::Result<usize> {
            // 不寫 0 個位元組：另一頭會讀到 0 個位元組。
            if data.is_empty() {
                return Ok(0);
            }
            let timeout = *self.write_timeout.lock().unwrap();
            let length = data.len().min(u32::MAX as usize) as u32;
            self.transfer(timeout, |handle, overlapped| {
                // SAFETY：資料有 `length` 個位元組，活到 `transfer` 等這次操作結束為止。
                let started =
                    unsafe { WriteFile(handle, data.as_ptr(), length, null_mut(), overlapped) };
                started != 0
            })
            .map_err(|error| {
                if error
                    .raw_os_error()
                    .is_some_and(|code| disconnected(code as u32))
                {
                    closed()
                } else {
                    error
                }
            })
        }

        /// 兩個方向都關掉：先標成要關、取消進行中的讀寫（正在讀的執行緒醒過來、讀到結尾），等它們放開後
        /// 關掉代碼，另一頭讀到結尾、寫不出去。
        fn shutdown(&self) {
            self.closing.store(true, Ordering::SeqCst);
            if let Some(handle) = self.handle.read().unwrap().as_ref() {
                // SAFETY：取消這個代碼上這個程序發起的所有讀寫。
                unsafe { CancelIoEx(handle.as_raw_handle(), std::ptr::null()) };
            }
            self.handle.write().unwrap().take();
        }

        #[cfg(test)]
        fn raw(&self) -> Option<HANDLE> {
            self.handle
                .read()
                .unwrap()
                .as_ref()
                .map(|handle| handle.as_raw_handle())
        }
    }

    fn check_timeout(timeout: Option<Duration>) -> io::Result<Option<Duration>> {
        // 跟 std 的 socket 一樣：0 不是合法的逾時。
        if timeout == Some(Duration::ZERO) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "超时不能是 0"));
        }
        Ok(timeout)
    }

    /// 這個程序的使用者是不是自己。
    fn same_user(pid: u32, me: &User) -> bool {
        User::of_process(pid).is_ok_and(|user| user.same(me))
    }

    pub struct Stream(Arc<Pipe>);

    impl Stream {
        /// 讀標記檔找到 pipe 的名稱、連上去，確認另一端是自己的使用者。
        pub fn connect(path: &Path) -> io::Result<Self> {
            let name = read_marker(path)?;
            let wide_name = wide(&name);
            let deadline = Instant::now() + BUSY_WAIT;
            let raw = loop {
                // SAFETY：名稱結尾有 0；讀寫、overlapped，只讓對方「認得」自己（SECURITY_IDENTIFICATION），不讓
                // 它以自己的身分做事；成功時的代碼交給 OwnedHandle 關。
                let raw = unsafe {
                    CreateFileW(
                        wide_name.as_ptr(),
                        GENERIC_READ | GENERIC_WRITE,
                        0,
                        std::ptr::null(),
                        OPEN_EXISTING,
                        FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                        null_mut(),
                    )
                };
                if raw != INVALID_HANDLE_VALUE {
                    break raw;
                }
                let code = last_error();
                if code == ERROR_PIPE_BUSY && Instant::now() < deadline {
                    // SAFETY：名稱結尾有 0；最多等一秒有空的 instance。
                    unsafe { WaitNamedPipeW(wide_name.as_ptr(), 1000) };
                    continue;
                }
                return Err(io::Error::from_raw_os_error(code as i32));
            };
            // SAFETY：CreateFileW 剛給的代碼。
            let handle = unsafe { OwnedHandle::from_raw_handle(raw) };
            let mut server = 0u32;
            // SAFETY：代碼有效，結果只寫進 `server`。
            let known =
                unsafe { GetNamedPipeServerProcessId(handle.as_raw_handle(), &mut server) } != 0;
            if !known || !same_user(server, &User::current()?) {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "本机连接的另一端不是当前用户",
                ));
            }
            Ok(Self(Pipe::new(handle)))
        }

        pub fn try_clone(&self) -> io::Result<Self> {
            Ok(Self(Arc::clone(&self.0)))
        }

        pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            *self.0.read_timeout.lock().unwrap() = check_timeout(timeout)?;
            Ok(())
        }

        pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
            *self.0.write_timeout.lock().unwrap() = check_timeout(timeout)?;
            Ok(())
        }

        pub fn shutdown(&self) -> io::Result<()> {
            self.0.shutdown();
            Ok(())
        }

        /// 測試用：pipe 的代碼（看它的 DACL）。
        #[cfg(test)]
        pub(super) fn raw(&self) -> Option<HANDLE> {
            self.0.raw()
        }
    }

    impl Read for Stream {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.0.read(buffer)
        }
    }

    impl Read for &Stream {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.0.read(buffer)
        }
    }

    impl Write for Stream {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.0.write(data)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    impl Write for &Stream {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.0.write(data)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    pub struct Listener {
        name: Vec<u16>,
        security: OnlyMine,
        user: User,
        /// 下一個連線用的 instance（先開好，連的一方不用等）。
        next: Mutex<Option<OwnedHandle>>,
    }

    /// 開一個 pipe 的 instance：只給目前使用者、不接受遠端、雙向、overlapped；`first` 時已經有同名的就失敗。
    pub(super) fn instance(
        name: &[u16],
        first: bool,
        security: &OnlyMine,
    ) -> io::Result<OwnedHandle> {
        let mut mode = PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED;
        if first {
            mode |= FILE_FLAG_FIRST_PIPE_INSTANCE;
        }
        let attributes = security.attributes();
        // SAFETY：名稱結尾有 0；`attributes` 與它指的描述元活到這次呼叫結束；成功時的代碼交給 OwnedHandle 關。
        let raw = unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                mode,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                PIPE_UNLIMITED_INSTANCES,
                BUFFER,
                BUFFER,
                0,
                &attributes,
            )
        };
        if raw == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY：CreateNamedPipeW 剛給的代碼。
        Ok(unsafe { OwnedHandle::from_raw_handle(raw) })
    }

    /// 讀標記檔裡的 pipe 名稱：只接受 `PREFIX` 加 32 個十六進位字（標記檔被換掉時不連到別的 pipe）。
    pub(super) fn read_marker(path: &Path) -> io::Result<String> {
        let mut text = String::new();
        std::fs::File::open(path)?
            .take(MARKER_LIMIT)
            .read_to_string(&mut text)?;
        let name = text.trim();
        let valid = name.strip_prefix(PREFIX).is_some_and(|rest| {
            rest.len() == 32 && rest.bytes().all(|byte| byte.is_ascii_hexdigit())
        });
        if !valid {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "本机连接的标记文件内容不对",
            ));
        }
        Ok(name.to_owned())
    }

    /// 非同步地連上標記檔指的 pipe（核心池的 helper 用）：跟同步的 `Stream::connect` 一樣只讓對方「認得」自己
    /// （`SECURITY_IDENTIFICATION`，不讓它以自己的身分做事），連上後核對 pipe 另一端是目前使用者，不是就斷開；
    /// 所有的 instance 都在忙時最多等 `BUSY_WAIT`。要在 tokio 的執行環境裡呼叫。
    pub async fn connect_client(
        path: &Path,
    ) -> io::Result<tokio::net::windows::named_pipe::NamedPipeClient> {
        use tokio::net::windows::named_pipe::ClientOptions;
        let name = read_marker(path)?;
        let deadline = Instant::now() + BUSY_WAIT;
        let client = loop {
            match ClientOptions::new()
                .security_qos_flags(SECURITY_IDENTIFICATION)
                .open(&name)
            {
                Ok(client) => break client,
                Err(error)
                    if error.raw_os_error() == Some(ERROR_PIPE_BUSY as i32)
                        && Instant::now() < deadline =>
                {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                Err(error) => return Err(error),
            }
        };
        let mut server = 0u32;
        // SAFETY：代碼有效，結果只寫進 `server`。
        let known =
            unsafe { GetNamedPipeServerProcessId(client.as_raw_handle(), &mut server) } != 0;
        if !known || !same_user(server, &User::current()?) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "本机连接的另一端不是当前用户",
            ));
        }
        Ok(client)
    }

    /// 把 pipe 的名稱寫進標記檔：先寫到旁邊只給自己的暫存檔再改名，連的一方不會讀到寫了一半的。
    fn write_marker(path: &Path, pipe: &str) -> io::Result<()> {
        let mut temporary = path.as_os_str().to_owned();
        temporary.push(format!(".{}.tmp", uuid::Uuid::new_v4().simple()));
        let temporary = std::path::PathBuf::from(temporary);
        let written = crate::system::access::private_file(&temporary)
            .and_then(|mut file| file.write_all(pipe.as_bytes()))
            .and_then(|_| std::fs::rename(&temporary, path));
        if written.is_err() {
            let _ = std::fs::remove_file(&temporary);
        }
        written
    }

    impl Listener {
        pub fn bind_private(path: &Path) -> io::Result<Self> {
            let _ = std::fs::remove_file(path);
            let pipe = format!("{PREFIX}{}", uuid::Uuid::new_v4().simple());
            let name = wide(&pipe);
            let security = OnlyMine::new()?;
            let user = User::current()?;
            let first = instance(&name, true, &security)?;
            write_marker(path, &pipe)?;
            Ok(Self {
                name,
                security,
                user,
                next: Mutex::new(Some(first)),
            })
        }

        pub fn accept(&self) -> io::Result<Stream> {
            let handle = match self.next.lock().unwrap().take() {
                Some(handle) => handle,
                None => instance(&self.name, false, &self.security).inspect_err(|_| {
                    // 開不了新的 instance（不該發生）：等一下再讓呼叫的一方重試，不要一直空轉。
                    std::thread::sleep(Duration::from_millis(100));
                })?,
            };
            let raw = handle.as_raw_handle();
            let event = Event::new()?;
            // SAFETY：純資料的結構，全為 0 是合法的值；只填事件。
            let mut overlapped: OVERLAPPED = unsafe { std::mem::zeroed() };
            overlapped.hEvent = event.0.as_raw_handle();
            // SAFETY：代碼與 OVERLAPPED 活到 `finish` 等這次操作結束為止。
            let started = unsafe { ConnectNamedPipe(raw, &mut overlapped) } != 0;
            let connected = if !started && last_error() == ERROR_PIPE_CONNECTED {
                // 在呼叫之前就連上了。
                Ok(0)
            } else {
                finish(
                    raw,
                    &overlapped,
                    &event,
                    started,
                    None,
                    &AtomicBool::new(false),
                )
            };
            // 先開好下一個 instance，再處理這一個。
            *self.next.lock().unwrap() = instance(&self.name, false, &self.security).ok();
            connected?;
            let mut client = 0u32;
            // SAFETY：代碼有效，結果只寫進 `client`。
            let known = unsafe { GetNamedPipeClientProcessId(raw, &mut client) } != 0;
            if !known || !same_user(client, &self.user) {
                // SAFETY：斷開這一個不是自己的使用者的連線，代碼跟著關掉。
                unsafe { DisconnectNamedPipe(raw) };
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "连进来的不是当前用户的程序",
                ));
            }
            Ok(Stream(Pipe::new(handle)))
        }
    }

    /// 開一個非同步的 pipe instance：跟 `instance` 一樣只給目前使用者、不接受遠端、雙向；`first` 時已經有同名的
    /// 就失敗。
    pub(super) fn async_instance(
        name: &str,
        first: bool,
        security: &OnlyMine,
    ) -> io::Result<NamedPipeServer> {
        let mut attributes = security.attributes();
        let mut options = ServerOptions::new();
        options
            .first_pipe_instance(first)
            .reject_remote_clients(true)
            .access_inbound(true)
            .access_outbound(true)
            .pipe_mode(PipeMode::Byte);
        // SAFETY：`attributes` 與它指的描述元活到這次呼叫結束；tokio 只在建立時讀它。
        unsafe {
            options.create_with_security_attributes_raw(
                name,
                (&mut attributes as *mut SECURITY_ATTRIBUTES).cast(),
            )
        }
    }

    pub struct AsyncListener {
        name: String,
        security: OnlyMine,
        user: User,
        /// 下一個連線用的 instance（先開好，連的一方不用等）。
        next: Mutex<Option<NamedPipeServer>>,
    }

    impl AsyncListener {
        pub fn bind_private(path: &Path) -> io::Result<Self> {
            let _ = std::fs::remove_file(path);
            let name = format!("{PREFIX}{}", uuid::Uuid::new_v4().simple());
            let security = OnlyMine::new()?;
            let user = User::current()?;
            let first = async_instance(&name, true, &security)?;
            write_marker(path, &name)?;
            Ok(Self {
                name,
                security,
                user,
                next: Mutex::new(Some(first)),
            })
        }

        pub async fn accept(&self) -> io::Result<AsyncStream> {
            let waiting = self.next.lock().unwrap().take();
            let server = match waiting {
                Some(server) => server,
                None => match async_instance(&self.name, false, &self.security) {
                    Ok(server) => server,
                    Err(error) => {
                        // 開不了新的 instance（不該發生）：等一下再讓呼叫的一方重試，不要一直空轉。
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        return Err(error);
                    }
                },
            };
            let connected = server.connect().await;
            // 先開好下一個 instance，再處理這一個：一直有一個在等，連的一方頂多遇到「忙」而重試。
            *self.next.lock().unwrap() = async_instance(&self.name, false, &self.security).ok();
            connected?;
            let mut client = 0u32;
            // SAFETY：代碼有效，結果只寫進 `client`。
            let known =
                unsafe { GetNamedPipeClientProcessId(server.as_raw_handle(), &mut client) } != 0;
            if !known || !same_user(client, &self.user) {
                let _ = server.disconnect();
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "连进来的不是当前用户的程序",
                ));
            }
            Ok(AsyncStream {
                pipe: server,
                peer: client,
            })
        }

        /// 這個監聽的 pipe 名稱（寫在標記檔裡的那一個）：收尾時照它確認標記檔還是自己的才清。
        pub fn pipe_name(&self) -> &str {
            &self.name
        }

        /// 測試用：還沒有人連的那一個 instance 的代碼（看它的 DACL）。
        #[cfg(test)]
        pub(super) fn waiting_raw(&self) -> Option<HANDLE> {
            self.next
                .lock()
                .unwrap()
                .as_ref()
                .map(|server| server.as_raw_handle())
        }
    }

    pub struct AsyncStream {
        pipe: NamedPipeServer,
        peer: u32,
    }

    pub type AsyncReadHalf = tokio::io::ReadHalf<NamedPipeServer>;
    pub type AsyncWriteHalf = tokio::io::WriteHalf<NamedPipeServer>;

    impl AsyncStream {
        pub fn peer_pid(&self) -> Option<u32> {
            Some(self.peer)
        }

        pub fn into_split(self) -> (AsyncReadHalf, AsyncWriteHalf) {
            tokio::io::split(self.pipe)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn a_private_listener_replaces_a_leftover_file_and_keeps_the_socket_to_itself() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("x.sock");
        std::fs::write(&path, b"leftover").unwrap();
        let listener = Listener::bind_private(&path).unwrap();
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        let server = std::thread::spawn(move || {
            let mut stream = listener.accept().unwrap();
            let mut text = [0u8; 5];
            stream.read_exact(&mut text).unwrap();
            stream.write_all(&text).unwrap();
        });
        let mut client = Stream::connect(&path).unwrap();
        client.write_all(b"hello").unwrap();
        let mut echoed = [0u8; 5];
        (&client).read_exact(&mut echoed).unwrap();
        assert_eq!(&echoed, b"hello");
        server.join().unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn the_backend_end_knows_which_process_connected() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("hooks.sock");
        let listener = AsyncListener::bind_private(&path).unwrap();
        let connect = path.clone();
        let client = std::thread::spawn(move || {
            let mut stream = Stream::connect(&connect).unwrap();
            stream.write_all(b"x").unwrap();
        });
        let stream = listener.accept().await.unwrap();
        assert_eq!(stream.peer_pid(), Some(std::process::id()));
        client.join().unwrap();
    }

    #[cfg(not(any(unix, windows)))]
    #[test]
    fn systems_without_local_connections_say_so() {
        let path = Path::new("x.sock");
        assert!(!SUPPORTED);
        assert_eq!(
            Stream::connect(path).err().unwrap().kind(),
            io::ErrorKind::Unsupported
        );
        assert_eq!(
            Listener::bind_private(path).err().unwrap().kind(),
            io::ErrorKind::Unsupported
        );
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：保管程序用的 named pipe。
    #[cfg(windows)]
    mod windows_smoke {
        use super::*;
        use std::io::BufRead;
        use std::time::Instant;

        #[test]
        fn windows_smoke_the_named_pipe_is_only_for_the_current_user() {
            assert!(SUPPORTED);
            assert!(ASYNC_SUPPORTED);
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("x.sock");
            std::fs::write(&path, b"leftover").unwrap();
            let listener = Listener::bind_private(&path).unwrap();
            // 留下的舊檔換成標記檔：寫著 pipe 的名稱、只給自己。
            let marker = std::fs::read_to_string(&path).unwrap();
            assert!(marker.starts_with(r"\\.\pipe\tap-code-"), "{marker}");
            assert!(crate::system::access::only_current_user(&path).unwrap());
            let id = crate::system::access::path_id(&path).unwrap();
            // 同名的 pipe 已經在了：別人（這裡是自己再試一次）開不了第一個 instance。
            let security = crate::system::access::OnlyMine::new().unwrap();
            assert!(imp::instance(&imp::wide(&marker), true, &security).is_err());
            let server = std::thread::spawn(move || {
                let stream = listener.accept().unwrap();
                // 連上的這個 instance 也只給目前使用者（SDDL `D:P(A;;GA;;;<SID>)`）。
                let raw = stream.0.raw().unwrap();
                assert!(crate::system::access::kernel_object_only_mine(raw).unwrap());
                let mut text = [0u8; 5];
                (&stream).read_exact(&mut text).unwrap();
                (&stream).write_all(&text).unwrap();
                (stream, listener)
            });
            let client = Stream::connect(&path).unwrap();
            (&client).write_all(b"hello").unwrap();
            let mut echoed = [0u8; 5];
            (&client).read_exact(&mut echoed).unwrap();
            assert_eq!(&echoed, b"hello");
            let (_stream, _listener) = server.join().unwrap();
            // 標記檔換成別的檔案：檔案識別跟著變（保管程序照它看自己還在不在）。
            std::fs::remove_file(&path).unwrap();
            assert_eq!(crate::system::access::path_id(&path), None);
            std::fs::write(&path, b"other").unwrap();
            assert_ne!(crate::system::access::path_id(&path), Some(id));
            // 標記檔裡不是 Tap-Code 的 pipe 名稱：不連。
            assert_eq!(
                Stream::connect(&path).err().unwrap().kind(),
                io::ErrorKind::InvalidData
            );
        }

        /// 非同步的（後端收 hook 與團隊命令）：一樣只給目前使用者、同名的開不了第一個 instance；連進來的照同步的
        /// `Stream` 連，收發一行，對方的程序代碼是自己（測試裡連的一方就是這個程序）；連的一方關掉時讀到結尾；
        /// 接著還能接下一個。
        #[test]
        fn windows_smoke_the_async_named_pipe_is_only_for_the_current_user_and_knows_its_peer() {
            use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt};
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("hooks.sock");
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            let listener = runtime
                .block_on(async { AsyncListener::bind_private(&path) })
                .unwrap();
            let marker = std::fs::read_to_string(&path).unwrap();
            assert!(marker.starts_with(r"\\.\pipe\tap-code-"), "{marker}");
            assert!(crate::system::access::only_current_user(&path).unwrap());
            let raw = listener.0.waiting_raw().unwrap();
            assert!(crate::system::access::kernel_object_only_mine(raw).unwrap());
            let security = crate::system::access::OnlyMine::new().unwrap();
            assert!(runtime
                .block_on(async { imp::async_instance(&marker, true, &security) })
                .is_err());
            let serving = runtime.spawn(async move {
                let mut peers = Vec::new();
                for _ in 0..2 {
                    let stream = listener.accept().await.unwrap();
                    peers.push(stream.peer_pid());
                    let (read, mut write) = stream.into_split();
                    let mut reader = tokio::io::BufReader::new(read);
                    let mut line = String::new();
                    reader.read_line(&mut line).await.unwrap();
                    // 回一段比 pipe 緩衝區（64 KB）長的：寫完就放掉，另一頭照樣收得完整。
                    let reply = format!("{}{}\n", line.trim(), "x".repeat(200_000));
                    write.write_all(reply.as_bytes()).await.unwrap();
                    let mut rest = Vec::new();
                    // 連的一方關掉：讀到結尾。
                    assert_eq!(reader.read_to_end(&mut rest).await.unwrap(), 0);
                }
                peers
            });
            for word in ["first", "second"] {
                let client = Stream::connect(&path).unwrap();
                (&client).write_all(format!("{word}\n").as_bytes()).unwrap();
                let mut line = String::new();
                std::io::BufReader::new(&client)
                    .read_line(&mut line)
                    .unwrap();
                assert_eq!(line.len(), word.len() + 200_001);
                assert!(line.starts_with(word));
                client.shutdown().unwrap();
            }
            let peers = runtime.block_on(serving).unwrap();
            assert_eq!(peers, vec![Some(std::process::id()); 2]);
        }

        #[test]
        fn windows_smoke_the_named_pipe_reads_and_writes_at_once_and_shuts_down() {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("y.sock");
            let listener = Listener::bind_private(&path).unwrap();
            let accepting = std::thread::spawn(move || (listener.accept().unwrap(), listener));
            let client = Stream::connect(&path).unwrap();
            let (server, _listener) = accepting.join().unwrap();
            // 一條執行緒在讀（還沒有資料）時，另一條照樣寫得出去：overlapped，讀寫不排隊。
            let reader = server.try_clone().unwrap();
            let reading = std::thread::spawn(move || {
                let mut text = [0u8; 4];
                (&reader).read_exact(&mut text).unwrap();
                text
            });
            std::thread::sleep(Duration::from_millis(200));
            (&server).write_all(b"ping").unwrap();
            let mut text = [0u8; 4];
            (&client).read_exact(&mut text).unwrap();
            assert_eq!(&text, b"ping");
            (&client).write_all(b"pong").unwrap();
            assert_eq!(&reading.join().unwrap(), b"pong");
            // 讀逾時：回錯誤，之後寫來的照樣讀得到（取消的那一次沒有吃掉資料）。
            client
                .set_read_timeout(Some(Duration::from_millis(100)))
                .unwrap();
            let started = Instant::now();
            assert_eq!(
                (&client).read(&mut text).unwrap_err().kind(),
                io::ErrorKind::TimedOut
            );
            assert!(started.elapsed() < Duration::from_secs(10));
            (&server).write_all(b"late").unwrap();
            client.set_read_timeout(None).unwrap();
            (&client).read_exact(&mut text).unwrap();
            assert_eq!(&text, b"late");
            assert!(client.set_read_timeout(Some(Duration::ZERO)).is_err());
            // 正在讀的執行緒：另一條執行緒關掉這一頭時醒過來、讀到結尾。
            let blocked = client.try_clone().unwrap();
            let waiting = std::thread::spawn(move || (&blocked).read(&mut [0u8; 8]).unwrap());
            std::thread::sleep(Duration::from_millis(200));
            client.shutdown().unwrap();
            assert_eq!(waiting.join().unwrap(), 0);
            // 另一頭讀到結尾、寫不出去。
            assert_eq!((&server).read(&mut text).unwrap(), 0);
            assert!((&client).write_all(b"x").is_err());
        }
    }

    /// 核心池的本機端點（Windows 當 B）：helper 用的非同步客端照標記檔連，偽造與過期的標記檔不連；只清自己的標記檔。
    #[cfg(windows)]
    mod windows_pool {
        use super::*;

        #[test]
        fn windows_pool_client_follows_only_a_valid_marker_and_owns_only_its_own() {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("pool.sock");
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            runtime.block_on(async {
                // 偽造的標記檔（不是 Tap-Code 的 pipe 名稱）：不連。
                std::fs::write(&path, br"\\.\pipe\someone-else").unwrap();
                assert_eq!(
                    connect_client(&path).await.err().unwrap().kind(),
                    io::ErrorKind::InvalidData
                );
                // 過期的標記檔（名稱合規，但沒有這個 pipe）：連不上，不會接到別的。
                std::fs::write(&path, format!(r"\\.\pipe\tap-code-{}", "0".repeat(32))).unwrap();
                assert!(connect_client(&path).await.is_err());
                let listener = AsyncListener::bind_private(&path).unwrap();
                let name = listener.pipe_name().to_owned();
                assert!(owns_marker(&path, &name));
                let serving = tokio::spawn(async move {
                    let stream = listener.accept().await.unwrap();
                    assert_eq!(stream.peer_pid(), Some(std::process::id()));
                    let (mut read, mut write) = stream.into_split();
                    let mut bytes = [0u8; 4];
                    read.read_exact(&mut bytes).await.unwrap();
                    write.write_all(&bytes).await.unwrap();
                    listener
                });
                let client = connect_client(&path).await.unwrap();
                let (mut read, mut write) = tokio::io::split(client);
                write.write_all(&[0, 1, 2, 255]).await.unwrap();
                let mut echoed = [0u8; 4];
                read.read_exact(&mut echoed).await.unwrap();
                assert_eq!(echoed, [0, 1, 2, 255]);
                let listener = serving.await.unwrap();
                // 標記檔已換成別的執行內核寫的名稱：不是自己的，不清。
                std::fs::write(&path, format!(r"\\.\pipe\tap-code-{}", "a".repeat(32))).unwrap();
                assert!(!owns_marker(&path, listener.pipe_name()));
            });
        }
    }
}
