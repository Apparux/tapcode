//! 保管程序（`tap-code-server hold <會話>`）：替一個會話拿著終端（PTY）與 CLI，後端重啟（部署）時
//! CLI 不跟著結束。後端透過資料目錄裡的 socket（`holders/<會話>.sock`）跟它說話：送輸入、調大小、
//! 結束，收輸出與結束的狀態。輸出在這裡留最後一段（後端不在的那幾秒寫出來的也不丟），新的後端接上時
//! 從上一個後端確認收到的地方補給它。CLI 結束後等後端收到結束的狀態（或很久都沒有後端來）才離開。
//!
//! 啟動參數與環境變數（裡面常有 API Key）從 stdin 交進來，不放在程序的命令列上。只有同一個使用者
//! 讀得到 socket（資料目錄與 socket 都只給自己）。連線、送訊號、程序群組、Job 與權限照 `system` 的 `ipc`、
//! `process`、`job`、`access` 做。
//!
//! Windows：socket 換成 named pipe（`holders/<會話>.sock` 是寫著 pipe 名稱的標記檔，見 system/ipc.rs），框與
//! `VERSION` 不變。保管程序自己開 ConPTY 與 CLI，CLI 一開好就放進這個會話的 Job Object（`system::job`），名稱經
//! `Welcome::job` 交給後端。保管程序不帶主控台、脫離後端所在的 Job（`process::detach_holder`）；那個 Job 不讓子程序
//! 脫離時開不起來（`Unavailable`），後端改成自己開終端（跟 `TAP_CODE_HOLD=0` 一樣）。
//!
//! 框的格式：一個位元組的種類、四個位元組（大端）的長度、內容。

use crate::system::{
    access,
    ipc::{Listener, Stream},
    job::{self, Job},
    process::{self, Signal},
};
use anyhow::{bail, Context, Result};
#[cfg(test)]
use portable_pty::{native_pty_system, CommandBuilder};
use portable_pty::{ChildKiller, MasterPty, PtySize};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::VecDeque,
    io::{self, BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering},
        mpsc, Arc, Condvar, Mutex,
    },
    time::{Duration, Instant},
};

/// 協定的版本：新的後端接舊的保管程序時先對一下，不一樣就不接（照舊標成重啟停掉的）。
pub const VERSION: u32 = 1;
/// 輸出留最後這麼多（後端重啟的那幾秒、CLI 一直在輸出也夠）。
const KEEP: usize = 4 * 1024 * 1024;
/// 有後端在線上時，尚未完成寫入 socket 的積壓上限取 `KEEP` 的一半（2 MiB）：
/// 另一半留給正在寫入的那一框、socket 佇列裡的資料與執行內核收到但尚未寫入回放的區段，
/// 確保積壓滿載時後端重啟仍能從較早的回放位置無缺口接回；同時不依賴 `ACK`，避免回放寫入失敗時擋住 CLI。
const UNSENT_LIMIT: usize = KEEP / 2;
/// CLI 長時間不讀標準輸入時的待寫緩衝上限；超過時捨棄超出部分並記錄，避免停讀輸入框而再次擋住 `ACK` 與 `KILL`。
const INPUT_QUEUE_LIMIT: usize = KEEP;
/// 一個框最大：輸入、輸出切成不超過這麼多的幾框。
const FRAME_LIMIT: usize = 256 * 1024;
/// CLI 結束後沒有後端來收結束的狀態：最多等這麼久就自己離開。
const ORPHAN_WAIT: Duration = Duration::from_secs(7 * 24 * 3600);
/// 後端開保管程序、等它說準備好了最多等多久。
const READY_WAIT: Duration = Duration::from_secs(15);
/// 多久看一次自己的 socket 還在不在（被刪掉、換掉了就再也沒有後端接得到）。
const SOCKET_CHECK: Duration = Duration::from_secs(5);

// 後端送來的框。
const HELLO: u8 = 1;
const INPUT: u8 = 2;
const RESIZE: u8 = 3;
/// 結束 CLI（送 SIGHUP）。新版保管程序經 `Hangup` 送，`END_RESEND` 後還沒收屍自己再送一次；
/// 協定與 `VERSION` 不變，舊的保管程序照舊只送一次。
const KILL: u8 = 4;
const ACK: u8 = 5;
const DONE: u8 = 6;
// 保管程序送出的框。
const WELCOME: u8 = 101;
const OUTPUT: u8 = 102;
const EXIT: u8 = 103;

/// 結束 CLI 送出 SIGHUP 之後，這麼久還沒收屍就再送一次（只補一次）。互動的 bash 剛啟動（還沒進到
/// readline）或正在處理 Ctrl+C 時收到 SIGHUP，偶爾一直不結束，再收到一次才結束（實測在啟動初 30 毫秒內或剛按 Ctrl+C 後送出時偶有漏接，補送一次即可結束）。不設得更短：
/// CLI 收到 SIGHUP 後要把對話紀錄寫好，有的 CLI 再收到一次會跳過收尾；正常的結束在這之前就完成了。
///
/// 限制：只有實際拿著 CLI 的一方（後端自己開的終端、支援 `Hangup` 的保管程序）補送。部署前由舊的保管程序拿著的
/// 會話不受益（後端不替它補送：它照存著的 PID 送、不跟收屍共用鎖）。不處理跟保管程序斷線、保管程序一直不讀
/// socket，或故意不理兩次 SIGHUP 的 CLI（這些照舊停在執行中，要你再結束一次）。
pub const END_RESEND: Duration = Duration::from_secs(3);
/// Windows 結束 CLI 時先關掉 ConPTY（CLI 與連在終端上的程式收到 CTRL_CLOSE_EVENT，自己收尾結束），這麼久之後
/// 還沒收屍就結束這個會話的整個 Job：比 Windows 等主控台程式收尾的 5 秒多一點，正常的收尾在這之前就完成了。
pub const CLOSE_GRACE: Duration = Duration::from_secs(6);
/// 等 CLI 結束、收屍時多久看一次（見 `Hangup::reap`）。
const REAP_POLL: Duration = Duration::from_millis(20);

/// 送給自己開的 CLI 的結束訊號（SIGHUP）：只在還沒收屍時送。收屍之後 PID 可能被別的程序重用；收屍
/// （`try_reap`）與送訊號拿同一把鎖，不會交錯。本機開的終端（sessions.rs）與保管程序都用它。
///
/// 沒有訊號的系統（Windows）照 `of` 拿著的程序代碼做，不照 PID 找程序：
/// 1. 第一次結束：在另一條執行緒關掉 ConPTY（`on_close` 給的；ClosePseudoConsole 在較舊的 Windows 上要等輸出被
///    讀完，不能在讀輸出的那一條呼叫）。CLI 與還連在這個終端上的程式（CLI 在終端裡開的命令、沒有另開主控台的
///    開發伺服器）收到 CTRL_CLOSE_EVENT，自己收尾後結束，跟關掉終端視窗一樣；Unix 則要等開著終端的程式都結束。
/// 2. `CLOSE_GRACE` 之後還沒收屍（或再結束一次）：結束這個會話自己的 Job（`with_job`，CLI 與它開的程序；Job 裡
///    有自己時不做），沒有 Job 時只結束 CLI。
///
/// 沒有 `on_close` 時（還沒接上讀輸出的那一頭）第一次就照第 2 步。收屍照程序代碼判斷（`process::Child::try_exit`），
/// 結束碼是 259（STILL_ACTIVE）的 CLI 也收得到。
#[derive(Clone)]
pub struct Hangup {
    pid: Option<u32>,
    /// 自己開的子程序的程序代碼：只在沒有訊號的系統有（見 `process::Child`）。
    child: Option<Arc<process::Child>>,
    /// 這個會話的 Job（Windows）：逾時時整個結束。
    job: Option<Arc<Job>>,
    /// 關掉 ConPTY（Windows）：所有的複本共用，讀輸出的那一頭接上後才給（見 `on_close`）。
    console: Arc<std::sync::OnceLock<Closer>>,
    state: Arc<Mutex<Signals>>,
}

type Closer = Box<dyn Fn() + Send + Sync>;

impl std::fmt::Debug for Hangup {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Hangup")
            .field("pid", &self.pid)
            .field("child", &self.child)
            .field("job", &self.job.as_ref().and_then(|job| job.name()))
            .finish()
    }
}

#[derive(Debug, Default)]
struct Signals {
    /// 已收屍：之後不送。
    reaped: bool,
    /// 已排了補送（同一個 CLI 只補一次）。
    resend: bool,
    /// 已經關掉 ConPTY（Windows）：之後再結束就強制結束。
    closed: bool,
}

/// 送訊號的結果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sent {
    /// 已送出。
    Sent,
    /// CLI 已經收屍（或沒有 PID）：沒有送。
    Gone,
}

impl Hangup {
    /// 照 PID 送訊號（沒有訊號的系統送不了，回「不支援」）。
    pub fn new(pid: Option<u32>) -> Self {
        Self {
            pid: pid.filter(|&pid| pid > 0),
            child: None,
            job: None,
            console: Arc::default(),
            state: Arc::new(Mutex::new(Signals::default())),
        }
    }

    /// 自己剛開的子程序：Unix 跟 `new` 一樣照 PID 送訊號；沒有訊號的系統另外拿一份它的程序代碼。
    pub fn of(child: &(dyn portable_pty::Child + Send + Sync)) -> Self {
        Self {
            child: process::Child::of(child).map(Arc::new),
            ..Self::new(child.process_id())
        }
    }

    /// 這個會話的 Job（Windows，見 `session_job`）：強制結束時整個結束。
    pub fn with_job(mut self, job: Option<Arc<Job>>) -> Self {
        self.job = job;
        self
    }

    /// 關掉 ConPTY 的方法（Windows；只有第一次給的算）：讀輸出的那一頭接上之後給，所有的複本都看得到。
    pub fn on_close(&self, close: impl Fn() + Send + Sync + 'static) {
        let _ = self.console.set(Box::new(close));
    }

    /// 拿著的程序代碼（只在沒有訊號的系統有）：讀輸出的一方照它等 CLI 結束（見 sessions.rs 的 `Pump::run`）。
    pub fn process(&self) -> Option<Arc<process::Child>> {
        self.child.clone()
    }

    /// 第一次結束到補送（強制結束）之間等多久：Unix 是 `END_RESEND`，Windows 是 `CLOSE_GRACE`。
    pub fn resend_after(&self) -> Duration {
        if self.child.is_some() {
            CLOSE_GRACE
        } else {
            END_RESEND
        }
    }

    /// 拿著鎖送：已收屍就不送。
    fn send(&self, state: &mut Signals) -> io::Result<Sent> {
        let Some(pid) = self.pid.filter(|_| !state.reaped) else {
            return Ok(Sent::Gone);
        };
        // 只送給還沒收屍的子程序：PID 不會被重用。
        match &self.child {
            Some(child) => match self.console.get() {
                Some(_) if !state.closed => {
                    state.closed = true;
                    let console = Arc::clone(&self.console);
                    std::thread::spawn(move || {
                        if let Some(close) = console.get() {
                            close();
                        }
                    });
                }
                _ => self.force(child)?,
            },
            None => process::signal(pid, Signal::Hangup)?,
        }
        Ok(Sent::Sent)
    }

    /// 強制結束（Windows）：結束這個會話的 Job（只有這個會話的程序）；沒有 Job、結束不了時只結束 CLI。
    fn force(&self, child: &process::Child) -> io::Result<()> {
        if self.job.as_ref().is_some_and(|job| job.terminate().is_ok()) {
            return Ok(());
        }
        child.terminate()
    }

    /// 結束 CLI：送 SIGHUP（CLI 會把紀錄寫好）。第一次送出時排一次補送：`resend_after` 之後還沒收屍就再送一次
    /// （另一條執行緒，送之前一樣拿鎖看收屍了沒）。
    pub fn hang_up(&self) -> io::Result<Sent> {
        let mut state = self.state.lock().unwrap();
        let sent = self.send(&mut state)?;
        if sent == Sent::Sent && !state.resend {
            state.resend = true;
            let again = self.clone();
            std::thread::spawn(move || {
                std::thread::sleep(again.resend_after());
                let mut state = again.state.lock().unwrap();
                let _ = again.send(&mut state);
            });
        }
        Ok(sent)
    }

    /// 等 CLI 結束並收屍，傳回結束碼（問不到時 `None`）。輪詢而不一直等著：收屍時要拿著鎖，不能拿著鎖
    /// 一直等，送訊號的一方會被擋住。
    pub fn reap(&self, child: &mut Box<dyn portable_pty::Child + Send + Sync>) -> Option<u32> {
        loop {
            if let Some(code) = self.try_reap(child) {
                return code;
            }
            std::thread::sleep(REAP_POLL);
        }
    }

    /// 看一次：CLI 已經結束就收屍、傳回 `Some(結束碼)`，還在跑傳回 `None`。查詢失敗時只有「沒有這個子程序」
    /// （ECHILD，已經被收走）算收屍了，其他錯誤當成還在跑、下次再看。拿著程序代碼的（Windows）照它判斷：
    /// portable-pty 的 `try_wait` 只看結束碼，結束碼 259（STILL_ACTIVE）的會被當成一直在跑。
    pub fn try_reap(
        &self,
        child: &mut Box<dyn portable_pty::Child + Send + Sync>,
    ) -> Option<Option<u32>> {
        let mut state = self.state.lock().unwrap();
        if let Some(process) = &self.child {
            let code = process.try_exit()?;
            state.reaped = true;
            return Some(Some(code));
        }
        match child.try_wait() {
            Ok(Some(status)) => {
                state.reaped = true;
                Some(Some(status.exit_code()))
            }
            Ok(None) => None,
            Err(error) if process::no_such_child(&error) => {
                state.reaped = true;
                Some(None)
            }
            Err(_) => None,
        }
    }
}

/// 替這個會話開 Job、把剛開的 CLI 放進去（Windows；Unix 與做不到時是 `None`，照舊只結束 CLI）。CLI 開好到放進去
/// 之間它還來不及開別的程序（載入程式就要幾毫秒），它之後開的程序都在裡面。
pub fn session_job(id: &str, hangup: &Hangup) -> Option<Arc<Job>> {
    let process = hangup.process()?;
    let job = Job::create(id).ok()?;
    job.assign(&process).ok()?;
    Some(Arc::new(job))
}

/// 後端記著保管程序交來的 Job（Windows，`Welcome::job`）：「本机」頁照它認這個會話的程序，會話結束後照它收掉
/// 留下的程式；後端拿著它，保管程序結束後名稱也還在。打不開時不記（照舊認不出來）。
pub fn keep_job(id: &str, welcome: &Welcome) {
    if let Some(opened) = welcome.job.as_deref().and_then(|name| Job::open(name).ok()) {
        job::keep(id, Arc::new(opened));
    }
}

impl ChildKiller for Hangup {
    fn kill(&mut self) -> io::Result<()> {
        self.hang_up().map(|_| ())
    }

    fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
        Box::new(self.clone())
    }
}

/// 要怎麼啟動 CLI（後端從 stdin 交進來）。
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Spec {
    pub program: String,
    pub args: Vec<String>,
    pub cwd: PathBuf,
    /// 要設的環境變數（照順序，後面的蓋過前面的）。
    pub env: Vec<(String, String)>,
    /// 要拿掉的環境變數（後端自己的設定，不交給 CLI）。
    pub env_remove: Vec<String>,
    pub cols: u16,
    pub rows: u16,
    /// 後端自己要記著的（啟動時的設定指紋、帶上的參數），重啟後接回時還給它。
    pub meta: Value,
}

/// 接上時保管程序先說的：CLI 的程序、留著的輸出到哪裡、結束了沒有。
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Welcome {
    pub version: u32,
    pub pid: u32,
    /// 留著的輸出從哪裡開始、寫到哪裡（位元組的位置，從 CLI 啟動算起）。
    pub start: u64,
    pub end: u64,
    /// 這次從哪裡開始送（後端要的，或上一個後端確認收到的地方）。
    pub from: u64,
    /// CLI 已經結束了：結束碼。
    pub exit: Option<u32>,
    pub cols: u16,
    pub rows: u16,
    pub meta: Value,
    /// 版本 1 的選填擴充；缺少時仍可接回終端，但不能自動結束其子程序。
    #[serde(
        rename = "guardRoot",
        default,
        deserialize_with = "decode_guard_root",
        skip_serializing_if = "Option::is_none"
    )]
    pub guard_root: Option<crate::memory_guard::targets::StartupRoot>,
    /// 版本 1 的選填擴充（Windows）：這個會話的 Job Object 的名稱（見 `system::job`）。Unix 沒有這一項、不送。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub job: Option<String>,
}

fn decode_guard_root<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<crate::memory_guard::targets::StartupRoot>, D::Error> {
    // 啟動證據的格式可以獨立演進；辨認失敗只取消自動結束資格，不影響會話接回。
    Ok(Option::<Value>::deserialize(deserializer)?
        .and_then(|value| serde_json::from_value(value).ok()))
}

#[derive(Serialize, Deserialize)]
struct Hello {
    version: u32,
    /// 從哪裡開始送；沒給就從上一個後端確認收到的地方。
    from: Option<u64>,
}

/// 這個會話的保管程序的 socket（資料目錄太深、放不下時改放 /tmp 底下，見 sockets.rs）。
pub fn socket_path(data_dir: &Path, id: &str) -> PathBuf {
    crate::sockets::fitted(&data_dir.join("holders").join(format!("{id}.sock")))
}

fn write_frame(stream: &mut impl Write, kind: u8, payload: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(payload.len() + 5);
    frame.push(kind);
    frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    frame.extend_from_slice(payload);
    stream.write_all(&frame)?;
    stream.flush()
}

fn read_frame(stream: &mut impl Read) -> io::Result<(u8, Vec<u8>)> {
    let mut header = [0u8; 5];
    stream.read_exact(&mut header)?;
    let length = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
    if length > FRAME_LIMIT + 16 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "frame too large",
        ));
    }
    let mut payload = vec![0u8; length];
    stream.read_exact(&mut payload)?;
    Ok((header[0], payload))
}

/// 留著的輸出：最後 `KEEP` 個位元組，`start` 是最前面那個位元組的位置。
#[derive(Default)]
struct Kept {
    bytes: VecDeque<u8>,
    start: u64,
}

impl Kept {
    fn end(&self) -> u64 {
        self.start + self.bytes.len() as u64
    }

    fn push(&mut self, data: &[u8], keep: usize) {
        self.bytes.extend(data);
        let excess = self.bytes.len().saturating_sub(keep);
        if excess > 0 {
            self.bytes.drain(..excess);
            self.start += excess as u64;
        }
    }

    /// 從 `from` 開始到最後（太早的從留著的最前面開始）。
    #[cfg(test)]
    fn since(&self, from: u64) -> (u64, Vec<u8>) {
        let from = from.clamp(self.start, self.end());
        let data = self.slice(from, self.bytes.len());
        (from, data)
    }

    /// 從 `from` 開始最多取 `max_len` 個位元組，供送出執行緒逐框複製而不長時間佔用狀態鎖。
    fn slice(&self, from: u64, max_len: usize) -> Vec<u8> {
        let from = from.clamp(self.start, self.end());
        let skip = (from - self.start) as usize;
        let take = max_len.min(self.bytes.len().saturating_sub(skip));
        let (first, second) = self.bytes.as_slices();
        let mut out = Vec::with_capacity(take);
        if skip < first.len() {
            let n = take.min(first.len() - skip);
            out.extend_from_slice(&first[skip..skip + n]);
            if out.len() < take {
                let rem = take - out.len();
                out.extend_from_slice(&second[..rem]);
            }
        } else {
            let s = skip - first.len();
            out.extend_from_slice(&second[s..s + take]);
        }
        out
    }
}

fn pack_dims(cols: u16, rows: u16) -> u32 {
    (u32::from(cols) << 16) | u32::from(rows)
}

fn unpack_dims(packed: u32) -> (u16, u16) {
    ((packed >> 16) as u16, (packed & 0xffff) as u16)
}

struct OutboundClient {
    generation: u64,
    closer: Stream,
    /// 下一段要從 `kept` 取出送給這條後端連線的位置。
    cursor: u64,
    /// 已完成 `write_frame` 寫進 socket 的位置（流量控制照此計算，確保寫入中的那一框也留在 `kept` 內）。
    written: u64,
    exit_sent: bool,
}

struct State {
    kept: Kept,
    exit: Option<u32>,
    /// 現在接著的後端（由獨立輸出執行緒送輸出，不在鎖內寫入 socket）。
    client: Option<OutboundClient>,
    /// 後端收到了結束的狀態：可以走了。
    done: bool,
}

#[derive(Default)]
struct InputQueue {
    bytes: VecDeque<u8>,
    dropped: u64,
    overflow_logged: bool,
    closed: bool,
}

/// 終端（ConPTY 或 PTY 的主控端）：調大小與關掉（Windows 結束 CLI、CLI 結束後）共用；關掉後是 `None`。
type Console = Arc<Mutex<Option<Box<dyn MasterPty + Send>>>>;

struct Holder {
    state: Mutex<State>,
    changed: Condvar,
    /// 上一個後端確認收到（寫進回放）的位置；原子更新，處理 `ACK` 不必等輸出送完。
    acked: AtomicU64,
    /// 目前有效的後端連線代數；核對 `generation` 不必拿 `state` 鎖。
    generation: AtomicU64,
    /// 目前終端欄列數（高 16 位 `cols`、低 16 位 `rows`），讀取與調整大小不必等輸出鎖。
    dims: AtomicU32,
    /// 已收到結束指示（`KILL` 或 socket 消失）：讓終端讀取執行緒不再對塞住的用戶端等待視窗，立即排空並收屍。
    ending: AtomicBool,
    input_queue: Mutex<InputQueue>,
    input_wake: Condvar,
    master: Console,
    killer: Mutex<Box<dyn ChildKiller + Send + Sync>>,
    /// 補送（強制結束）之前等多久（`Hangup::resend_after`）。
    resend_after: Duration,
    pid: u32,
    guard_root: Option<crate::memory_guard::targets::StartupRoot>,
    /// 這個會話的 Job（Windows）：保管程序拿著，名稱就一直在。
    job: Option<Arc<Job>>,
    meta: Value,
    socket: PathBuf,
}

/// 關掉終端：先拿出來再關，不拿著鎖關（ClosePseudoConsole 在較舊的 Windows 上要等輸出被讀完）。
fn close_console(console: &Console) {
    let master = console.lock().unwrap().take();
    drop(master);
}

impl Holder {
    /// 開始結束會話。拿著 `state` 鎖通知：終端讀取執行緒看過 `ending`、還沒開始等的那一刻也不會漏掉。
    fn begin_ending(&self) {
        let _state = self.state.lock().unwrap();
        self.ending.store(true, Ordering::Release);
        self.changed.notify_all();
    }

    fn clear_client(&self, generation: u64) {
        let old = {
            let mut state = self.state.lock().unwrap();
            if state
                .client
                .as_ref()
                .is_some_and(|client| client.generation == generation)
            {
                let old = state.client.take();
                self.changed.notify_all();
                old
            } else {
                None
            }
        };
        if let Some(old) = old {
            let _ = old.closer.shutdown();
        }
    }

    /// 每條後端連線獨立的輸出執行緒：持鎖只複製最多一框記憶體，放開 `state` 後才寫入 socket，
    /// 確保輸出佇列塞滿時絕不擋住讀取迴圈處理 `ACK`、輸入、調整大小與結束。
    fn run_outbound(self: Arc<Self>, generation: u64, mut writer: Stream) {
        enum Step {
            Output { offset: u64, data: Vec<u8> },
            Exit(u32),
            Done,
        }
        loop {
            let step = {
                let mut state = self.state.lock().unwrap();
                loop {
                    let Some(client) = state.client.as_ref() else {
                        return;
                    };
                    if client.generation != generation {
                        return;
                    }
                    let cursor = client.cursor.max(state.kept.start);
                    if cursor < state.kept.end() {
                        let take = ((state.kept.end() - cursor) as usize).min(FRAME_LIMIT);
                        let data = state.kept.slice(cursor, take);
                        state.client.as_mut().unwrap().cursor = cursor + data.len() as u64;
                        self.changed.notify_all();
                        break Step::Output {
                            offset: cursor,
                            data,
                        };
                    }
                    if let Some(code) = state.exit {
                        if !client.exit_sent {
                            state.client.as_mut().unwrap().exit_sent = true;
                            break Step::Exit(code);
                        }
                        break Step::Done;
                    }
                    state = self.changed.wait(state).unwrap();
                }
            };

            let write_res = match step {
                Step::Output { offset, data } => {
                    let end = offset + data.len() as u64;
                    let mut payload = Vec::with_capacity(data.len() + 8);
                    payload.extend_from_slice(&offset.to_be_bytes());
                    payload.extend_from_slice(&data);
                    write_frame(&mut writer, OUTPUT, &payload).map(|()| Some(end))
                }
                Step::Exit(code) => {
                    let payload = serde_json::json!({ "code": code }).to_string();
                    write_frame(&mut writer, EXIT, payload.as_bytes()).map(|()| None)
                }
                Step::Done => return,
            };

            match write_res {
                Ok(Some(end)) => {
                    let mut state = self.state.lock().unwrap();
                    if let Some(client) = state
                        .client
                        .as_mut()
                        .filter(|client| client.generation == generation)
                    {
                        client.written = client.written.max(end);
                        self.changed.notify_all();
                    } else {
                        return;
                    }
                }
                Ok(None) => {}
                Err(_) => {
                    self.clear_client(generation);
                    return;
                }
            }
        }
    }

    /// 一個後端接上來：先說 CLI 的狀況，補上它還沒有的輸出（結束了再說結束碼），之後的輸出都給它。
    fn welcome(self: &Arc<Self>, mut stream: Stream) -> io::Result<()> {
        stream.set_read_timeout(Some(Duration::from_secs(10)))?;
        let (kind, payload) = read_frame(&mut stream)?;
        stream.set_read_timeout(None)?;
        if kind != HELLO {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "expected hello"));
        }
        let hello: Hello = serde_json::from_slice(&payload)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
        let acked = self.acked.load(Ordering::Acquire);
        let (cols, rows) = unpack_dims(self.dims.load(Ordering::Acquire));
        let (welcome, accepted) = {
            let mut state = self.state.lock().unwrap();
            let requested = hello.from.unwrap_or(acked);
            let from = requested.clamp(state.kept.start, state.kept.end());
            let welcome = Welcome {
                version: VERSION,
                pid: self.pid,
                start: state.kept.start,
                end: state.kept.end(),
                from,
                exit: state.exit,
                cols,
                rows,
                meta: self.meta.clone(),
                guard_root: state
                    .exit
                    .is_none()
                    .then(|| self.guard_root.clone())
                    .flatten(),
                job: self
                    .job
                    .as_ref()
                    .and_then(|job| job.name())
                    .map(str::to_string),
            };
            let accepted = if hello.version == VERSION {
                let writer_stream = stream.try_clone()?;
                let closer = stream.try_clone()?;
                let previous = state.client.take();
                let generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
                // 先在同一個鎖內登記 `cursor = written = from`，確保 `WELCOME` 送出期間終端讀取執行緒不會把 `from` 之後的資料擠出緩衝。
                state.client = Some(OutboundClient {
                    generation,
                    closer,
                    cursor: from,
                    written: from,
                    exit_sent: false,
                });
                self.changed.notify_all();
                Some((generation, writer_stream, previous))
            } else {
                None
            };
            (welcome, accepted)
        };

        let text = serde_json::to_vec(&welcome).unwrap_or_default();
        if let Err(error) = write_frame(&mut stream, WELCOME, &text) {
            if let Some((generation, _, previous)) = accepted {
                self.clear_client(generation);
                if let Some(prev) = previous {
                    let _ = prev.closer.shutdown();
                }
            }
            return Err(error);
        }
        let Some((generation, writer_stream, previous)) = accepted else {
            return Ok(());
        };
        if let Some(prev) = previous {
            let _ = prev.closer.shutdown();
        }
        let outbound_holder = Arc::clone(self);
        std::thread::spawn(move || outbound_holder.run_outbound(generation, writer_stream));

        loop {
            let Ok((kind, payload)) = read_frame(&mut stream) else {
                self.clear_client(generation);
                return Ok(());
            };
            if self.generation.load(Ordering::Acquire) != generation {
                return Ok(());
            }
            match kind {
                INPUT => {
                    if !payload.is_empty() {
                        let mut queue = self.input_queue.lock().unwrap();
                        if !queue.closed {
                            let room = INPUT_QUEUE_LIMIT.saturating_sub(queue.bytes.len());
                            if room > 0 {
                                queue.bytes.extend(&payload[..payload.len().min(room)]);
                                self.input_wake.notify_one();
                            }
                            if payload.len() > room {
                                queue.dropped =
                                    queue.dropped.saturating_add((payload.len() - room) as u64);
                                if !queue.overflow_logged {
                                    queue.overflow_logged = true;
                                    crate::log_warn!(
                                        "会话进程 {} 长期未读取输入，待写入缓冲已达上限（{} MiB），超出部分已舍弃",
                                        self.pid,
                                        INPUT_QUEUE_LIMIT / (1024 * 1024)
                                    );
                                }
                            }
                        }
                    }
                }
                RESIZE if payload.len() == 4 => {
                    let cols = u16::from_be_bytes([payload[0], payload[1]]);
                    let rows = u16::from_be_bytes([payload[2], payload[3]]);
                    let master = self.master.lock().unwrap();
                    if let Some(master) = master.as_ref() {
                        if master
                            .resize(PtySize {
                                rows,
                                cols,
                                pixel_width: 0,
                                pixel_height: 0,
                            })
                            .is_ok()
                        {
                            self.dims.store(pack_dims(cols, rows), Ordering::Release);
                        }
                    }
                }
                KILL => {
                    self.begin_ending();
                    let _ = self.killer.lock().unwrap().kill();
                }
                ACK if payload.len() == 8 => {
                    let mut bytes = [0u8; 8];
                    bytes.copy_from_slice(&payload);
                    self.acked
                        .fetch_max(u64::from_be_bytes(bytes), Ordering::AcqRel);
                }
                DONE => {
                    let mut state = self.state.lock().unwrap();
                    if state.exit.is_some() {
                        state.done = true;
                        self.changed.notify_all();
                    }
                }
                _ => {}
            }
        }
    }
}

/// 保管程序本身（`tap-code-server hold <會話>`）：從 stdin 讀要怎麼啟動，開好終端與 CLI、聽 socket，
/// 在 stdout 寫一行「ready <pid>」（開不了寫「error <原因>」），之後一直拿著，直到 CLI 結束、後端收到
/// 結束的狀態。
pub fn run(data_dir: &Path, id: &str) -> Result<()> {
    uuid::Uuid::parse_str(id).context("会话不存在")?;
    let mut text = String::new();
    io::stdin().read_to_string(&mut text)?;
    let spec: Spec = serde_json::from_str(&text).context("启动参数读不懂")?;
    match start(data_dir, id, spec) {
        Ok(holder) => serve(holder),
        Err(error) => {
            println!("error {}", error.to_string().replace('\n', " "));
            std::process::exit(1);
        }
    }
}

/// 開好終端、啟動 CLI、聽 socket，說準備好了；傳回之後要服務的保管程序。
fn start(data_dir: &Path, id: &str, spec: Spec) -> Result<(Arc<Holder>, Listener)> {
    let size = PtySize {
        rows: spec.rows,
        cols: spec.cols,
        pixel_width: 0,
        pixel_height: 0,
    };
    let cwd = crate::winpath::strip_verbatim_path(spec.cwd.clone());
    let unwrapped = crate::agents::unwrap_windows_cmd_for_env(
        Path::new(&spec.program),
        &spec.env,
        &spec.env_remove,
    );
    let mut extra_env = Vec::new();
    if let Some((name, value)) = crate::agents::default_child_env_pair(
        &spec.env,
        std::env::var_os(crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some(),
    ) {
        extra_env.push((name.to_string(), value.to_string()));
    }
    if let Some(node_path) = unwrapped.as_ref().and_then(|t| t.node_path.as_deref()) {
        extra_env.push(("NODE_PATH".to_string(), node_path.to_string()));
    }
    let (program_path, prefix_args): (&Path, &[String]) = match &unwrapped {
        Some(target) => (target.program.as_path(), target.prefix_args.as_slice()),
        None => (Path::new(&spec.program), &[]),
    };
    let opened = crate::system::pty::open_and_spawn(&crate::system::pty::SpawnSpec {
        program: program_path,
        prefix_args,
        args: &spec.args,
        cwd: &cwd,
        env: &spec.env,
        env_remove: &spec.env_remove,
        extra_env: &extra_env,
        size,
    })?;
    let reader = opened.reader;
    let writer = opened.writer;
    let mut child = opened.child;
    // 結束（`KILL`）經 `Hangup`：漏接的自己補送一次，收屍之後不送。Windows：CLI 一開好就放進這個會話的 Job。
    let hangup = Hangup::of(&*child);
    let job = session_job(id, &hangup);
    let hangup = hangup.with_job(job.clone());
    let pid = child.process_id().unwrap_or(0);
    // 此時 child 尚未移交給讀取執行緒，PID 不會在採集途中被收屍後重用。
    let guard_root =
        crate::memory_guard::targets::StartupRoot::capture(id, pid, Path::new(&spec.program));
    let console: Console = Arc::new(Mutex::new(Some(opened.master)));
    // Windows：結束時先關掉 ConPTY（見 `Hangup`）。
    hangup.on_close({
        let console = Arc::clone(&console);
        move || close_console(&console)
    });
    let socket = socket_path(data_dir, id);
    let folder = socket.parent().context("找不到资料目录")?;
    if let Err(error) = crate::sockets::prepare(&socket, true) {
        let _ = child.kill();
        bail!("没能打开会话的 socket：{error}");
    }
    std::fs::create_dir_all(folder)?;
    let _ = access::set_mode(folder, 0o700);
    let listener = match Listener::bind_private(&socket) {
        Ok(listener) => listener,
        Err(error) => {
            let _ = child.kill();
            bail!("没能打开会话的 socket：{error}");
        }
    };
    let holder = Arc::new(Holder {
        state: Mutex::new(State {
            kept: Kept::default(),
            exit: None,
            client: None,
            done: false,
        }),
        changed: Condvar::new(),
        acked: AtomicU64::new(0),
        generation: AtomicU64::new(0),
        dims: AtomicU32::new(pack_dims(spec.cols, spec.rows)),
        ending: AtomicBool::new(false),
        input_queue: Mutex::new(InputQueue::default()),
        input_wake: Condvar::new(),
        master: Arc::clone(&console),
        killer: Mutex::new(Box::new(hangup.clone())),
        resend_after: hangup.resend_after(),
        pid,
        guard_root,
        job,
        meta: spec.meta,
        socket,
    });
    // 獨立寫入終端標準輸入：避免 CLI 未讀取標準輸入且貼上大段內容時，PTY 輸入緩衝塞滿而擋住讀取迴圈處理 `KILL`／`ACK`。
    let input_holder = Arc::clone(&holder);
    std::thread::spawn(move || {
        let mut writer = writer;
        let mut chunk = Vec::new();
        loop {
            chunk.clear();
            {
                let mut queue = input_holder.input_queue.lock().unwrap();
                while queue.bytes.is_empty() && !queue.closed {
                    queue = input_holder.input_wake.wait(queue).unwrap();
                }
                if queue.bytes.is_empty() && queue.closed {
                    return;
                }
                let take = queue.bytes.len().min(FRAME_LIMIT);
                chunk.extend(queue.bytes.drain(..take));
                if queue.bytes.len() < INPUT_QUEUE_LIMIT / 2 {
                    queue.overflow_logged = false;
                }
            }
            if writer
                .write_all(&chunk)
                .and_then(|_| writer.flush())
                .is_err()
            {
                let mut queue = input_holder.input_queue.lock().unwrap();
                queue.bytes.clear();
                queue.closed = true;
                return;
            }
        }
    });
    // Windows 的 ConPTY：CLI 結束後輸出讀不到結束（EOF），要關掉終端才會。拿得到程序代碼的系統（只有 Windows）
    // 另開一條執行緒等 CLI 結束，結束了就關掉終端（還連著這個終端的程式收到關閉事件）；關掉之前寫出來的照樣
    // 讀得到。Unix 照舊讀到 EOF（還開著終端的程式都結束）才算結束。
    if let Some(process) = hangup.process() {
        std::thread::spawn(move || {
            process.wait();
            close_console(&console);
        });
    }
    // 讀終端：留著、通知輸出執行緒送給接著的後端；終端關了（CLI 與它開的程序都結束了）再等 CLI 的結束碼。
    let pump = Arc::clone(&holder);
    std::thread::spawn(move || {
        let mut reader = reader;
        let mut buffer = [0u8; 16384];
        loop {
            match reader.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(length) => {
                    let mut state = pump.state.lock().unwrap();
                    // 有後端在線上且尚未結束會話時，未完成寫出的積壓不得超過 `UNSENT_LIMIT`（`KEEP` 的一半），
                    // 為正在寫入的一框、socket 佇列與執行內核尚未落盤的區段預留另一半 `KEEP` 空間，且等待期間放開 `state` 鎖。
                    while !pump.ending.load(Ordering::Acquire) {
                        let Some(client) = state.client.as_ref() else {
                            break;
                        };
                        let unsent = state.kept.end().saturating_sub(client.written) as usize;
                        if unsent + length <= UNSENT_LIMIT {
                            break;
                        }
                        state = pump.changed.wait(state).unwrap();
                    }
                    state.kept.push(&buffer[..length], KEEP);
                    let kept_start = state.kept.start;
                    if let Some(client) = state.client.as_mut() {
                        if client.cursor < kept_start {
                            client.cursor = kept_start;
                        }
                        if client.written < kept_start {
                            client.written = kept_start;
                        }
                    }
                    pump.changed.notify_all();
                }
            }
        }
        let code = hangup.reap(&mut child).unwrap_or(1);
        {
            let mut queue = pump.input_queue.lock().unwrap();
            queue.bytes.clear();
            queue.closed = true;
            pump.input_wake.notify_all();
        }
        let mut state = pump.state.lock().unwrap();
        state.exit = Some(code);
        pump.changed.notify_all();
    });
    println!("ready {pid}");
    io::stdout().flush()?;
    Ok((holder, listener))
}

fn serve((holder, listener): (Arc<Holder>, Listener)) -> Result<()> {
    // CLI 結束、後端收到結束的狀態（或很久都沒有後端來）：收掉 socket、離開。
    let waiter = Arc::clone(&holder);
    std::thread::spawn(move || {
        let mut state = waiter.state.lock().unwrap();
        while state.exit.is_none() {
            state = waiter.changed.wait(state).unwrap();
        }
        let (state, _) = waiter
            .changed
            .wait_timeout_while(state, ORPHAN_WAIT, |state| !state.done)
            .unwrap();
        drop(state);
        let _ = std::fs::remove_file(&waiter.socket);
        std::process::exit(0);
    });
    // socket 不見了或換成別的（資料目錄被刪掉、新的後端認不得這個版本、測試跑完把資料目錄收掉）：
    // 再也沒有後端接得到這個 CLI，留著只是一直佔著。結束 CLI（讓它把紀錄寫好），然後離開。
    let watcher = Arc::clone(&holder);
    let bound = access::path_id(&holder.socket);
    std::thread::spawn(move || loop {
        std::thread::sleep(SOCKET_CHECK);
        if bound.is_some() && access::path_id(&watcher.socket) == bound {
            continue;
        }
        watcher.begin_ending();
        let _ = watcher.killer.lock().unwrap().kill();
        // 漏接第一次的由 `Hangup` 在 `resend_after` 後補送（Windows 是強制結束）：等到那之後再 3 秒才離開。
        let state = watcher.state.lock().unwrap();
        let _ = watcher.changed.wait_timeout_while(
            state,
            watcher.resend_after + Duration::from_secs(3),
            |state| state.exit.is_none(),
        );
        std::process::exit(0);
    });
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let holder = Arc::clone(&holder);
        std::thread::spawn(move || {
            let _ = holder.welcome(stream);
        });
    }
    Ok(())
}

/// 連續輸出累積達 64 KiB（低於保管程序 4 MiB 緩衝的 2%）時合併送一次 `ACK`；
/// 閒置後的第一筆立即送出（不增加互動延遲），連續輸出中的未滿批次尾段最多 15 毫秒內送出。
const ACK_BATCH: u64 = 64 * 1024;
const ACK_COALESCE: Duration = Duration::from_millis(15);
const DONE_FLUSH_TIMEOUT: Duration = Duration::from_secs(2);

struct InFlightGuard<'a>(&'a AtomicUsize);

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

struct LinkInner {
    writer: Mutex<Stream>,
    /// 不經 `writer` 鎖直接關閉雙向連線，讓 `detach` 能立即打斷卡住的送出呼叫。
    closer: Stream,
    detached: AtomicBool,
    in_flight_writes: AtomicUsize,
    ack_target: AtomicU64,
    ack_sent: AtomicU64,
    ack_flush: AtomicBool,
    ack_closed: AtomicBool,
    ack_lock: Mutex<()>,
    ack_wake: Condvar,
}

impl LinkInner {
    fn send_raw(&self, kind: u8, payload: &[u8]) -> io::Result<()> {
        if self.detached.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "保管程序连接已断开",
            ));
        }
        self.in_flight_writes.fetch_add(1, Ordering::AcqRel);
        let _guard = InFlightGuard(&self.in_flight_writes);
        if self.detached.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "保管程序连接已断开",
            ));
        }
        let mut stream = self.writer.lock().unwrap();
        if self.detached.load(Ordering::Acquire) {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "保管程序连接已断开",
            ));
        }
        write_frame(&mut *stream, kind, payload)
    }

    fn close_now(&self) {
        self.detached.store(true, Ordering::Release);
        {
            let _guard = self.ack_lock.lock().unwrap();
            self.ack_closed.store(true, Ordering::Release);
            self.ack_wake.notify_all();
        }
        let _ = self.closer.shutdown();
    }
}

fn run_ack_worker(inner: Arc<LinkInner>) {
    let mut last_sent = 0u64;
    let mut next_earliest = Instant::now();
    loop {
        let target = {
            let mut guard = inner.ack_lock.lock().unwrap();
            loop {
                if inner.ack_closed.load(Ordering::Acquire)
                    || inner.detached.load(Ordering::Acquire)
                {
                    return;
                }
                let target = inner.ack_target.load(Ordering::Acquire);
                let flush = inner.ack_flush.load(Ordering::Acquire);
                if target > last_sent {
                    let now = Instant::now();
                    if flush
                        || target.saturating_sub(last_sent) >= ACK_BATCH
                        || now >= next_earliest
                    {
                        inner.ack_flush.store(false, Ordering::Release);
                        break target;
                    }
                    let wait = next_earliest.saturating_duration_since(now);
                    let (next_guard, _) = inner.ack_wake.wait_timeout(guard, wait).unwrap();
                    guard = next_guard;
                } else {
                    if flush {
                        inner.ack_flush.store(false, Ordering::Release);
                        inner.ack_wake.notify_all();
                    }
                    guard = inner.ack_wake.wait(guard).unwrap();
                }
            }
        };

        // 放開 ack_lock 再寫入 socket，確保讀取輸出的執行緒呼叫 link.ack() 永遠不阻塞。
        if inner.send_raw(ACK, &target.to_be_bytes()).is_err() {
            let _guard = inner.ack_lock.lock().unwrap();
            inner.ack_closed.store(true, Ordering::Release);
            inner.ack_wake.notify_all();
            return;
        }
        last_sent = target;
        next_earliest = Instant::now() + ACK_COALESCE;
        let _guard = inner.ack_lock.lock().unwrap();
        inner.ack_sent.fetch_max(target, Ordering::AcqRel);
        inner.ack_wake.notify_all();
    }
}

/// 後端這一頭：接著一個保管程序，送輸入、調大小、結束、確認收到的位置。
pub struct Link {
    inner: Arc<LinkInner>,
    pub pid: u32,
}

impl Drop for Link {
    fn drop(&mut self) {
        {
            let _guard = self.inner.ack_lock.lock().unwrap();
            self.inner.ack_closed.store(true, Ordering::Release);
            self.inner.ack_wake.notify_all();
        }
        if self.inner.in_flight_writes.load(Ordering::Acquire) > 0 {
            self.inner.detached.store(true, Ordering::Release);
            let _ = self.inner.closer.shutdown();
        }
    }
}

/// 保管程序送來的。
#[derive(Debug, PartialEq)]
pub enum Incoming {
    /// 一段輸出與它的位置。
    Output { offset: u64, data: Vec<u8> },
    /// CLI 結束了（結束碼）。
    Exit(u32),
    /// 斷了（保管程序不在了，或這一頭要關了）。
    Closed,
}

/// 讀保管程序送來的（讀取的執行緒拿著）。
pub struct LinkReader {
    stream: Stream,
}

impl LinkReader {
    pub fn next(&mut self) -> Incoming {
        loop {
            let Ok((kind, payload)) = read_frame(&mut self.stream) else {
                return Incoming::Closed;
            };
            match kind {
                OUTPUT if payload.len() >= 8 => {
                    let mut offset = [0u8; 8];
                    offset.copy_from_slice(&payload[..8]);
                    return Incoming::Output {
                        offset: u64::from_be_bytes(offset),
                        data: payload[8..].to_vec(),
                    };
                }
                EXIT => {
                    let code = serde_json::from_slice::<Value>(&payload)
                        .ok()
                        .and_then(|value| value["code"].as_u64())
                        .unwrap_or(1);
                    return Incoming::Exit(code as u32);
                }
                _ => {}
            }
        }
    }
}

impl Link {
    /// 接上一個保管程序：說我是誰、要從哪裡開始；傳回它的狀況與讀取的那一頭。版本不一樣時不接。
    pub fn connect(path: &Path, from: Option<u64>) -> Result<(Arc<Link>, Welcome, LinkReader)> {
        crate::sockets::prepare(path, false)?;
        let mut stream = Stream::connect(path)?;
        stream.set_read_timeout(Some(Duration::from_secs(10)))?;
        let hello = serde_json::to_vec(&Hello {
            version: VERSION,
            from,
        })?;
        write_frame(&mut stream, HELLO, &hello)?;
        let (kind, payload) = read_frame(&mut stream)?;
        if kind != WELCOME {
            bail!("保管程序没有回应");
        }
        let welcome: Welcome = serde_json::from_slice(&payload)?;
        if welcome.version != VERSION {
            bail!("保管程序的版本不一样（{}）", welcome.version);
        }
        stream.set_read_timeout(None)?;
        let reader = LinkReader {
            stream: stream.try_clone()?,
        };
        let closer = stream.try_clone()?;
        let inner = Arc::new(LinkInner {
            writer: Mutex::new(stream),
            closer,
            detached: AtomicBool::new(false),
            in_flight_writes: AtomicUsize::new(0),
            ack_target: AtomicU64::new(0),
            ack_sent: AtomicU64::new(0),
            ack_flush: AtomicBool::new(false),
            ack_closed: AtomicBool::new(false),
            ack_lock: Mutex::new(()),
            ack_wake: Condvar::new(),
        });
        let worker_inner = Arc::clone(&inner);
        std::thread::Builder::new()
            .name("tap-holder-ack".into())
            .spawn(move || run_ack_worker(worker_inner))?;
        let link = Arc::new(Link {
            inner,
            pid: welcome.pid,
        });
        Ok((link, welcome, reader))
    }

    fn send(&self, kind: u8, payload: &[u8]) -> io::Result<()> {
        self.inner.send_raw(kind, payload)
    }

    pub fn input(&self, data: &[u8]) -> io::Result<()> {
        for chunk in data.chunks(FRAME_LIMIT) {
            self.send(INPUT, chunk)?;
        }
        Ok(())
    }

    pub fn resize(&self, cols: u16, rows: u16) -> io::Result<()> {
        let mut payload = cols.to_be_bytes().to_vec();
        payload.extend_from_slice(&rows.to_be_bytes());
        self.send(RESIZE, &payload)
    }

    pub fn kill(&self) -> io::Result<()> {
        self.send(KILL, &[])
    }

    /// 寫進回放了：只更新最新位置並通知每條連線獨立的 ACK 執行緒，呼叫端絕不等待送出。
    pub fn ack(&self, offset: u64) {
        if offset == 0 {
            return;
        }
        let prev = self.inner.ack_target.fetch_max(offset, Ordering::AcqRel);
        if offset > prev {
            let _guard = self.inner.ack_lock.lock().unwrap();
            self.inner.ack_wake.notify_all();
        }
    }

    /// 盡量在 `timeout` 內把最新 `ACK` 送出；逾時或連線已斷開時立即返回 `false`，不無限等待。
    pub fn flush_ack(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        let mut guard = self.inner.ack_lock.lock().unwrap();
        let target = self.inner.ack_target.load(Ordering::Acquire);
        if target == 0 || self.inner.ack_sent.load(Ordering::Acquire) >= target {
            return true;
        }
        self.inner.ack_flush.store(true, Ordering::Release);
        self.inner.ack_wake.notify_all();
        loop {
            if self.inner.ack_sent.load(Ordering::Acquire) >= target {
                return true;
            }
            if self.inner.ack_closed.load(Ordering::Acquire)
                || self.inner.detached.load(Ordering::Acquire)
            {
                return false;
            }
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            let (next_guard, _) = self
                .inner
                .ack_wake
                .wait_timeout(guard, deadline.saturating_duration_since(now))
                .unwrap();
            guard = next_guard;
        }
    }

    /// 收到結束的狀態了：先在期限內送出最後的 `ACK`，再於剩餘期限內等待寫入權送出 `DONE`，逾時才斷開。
    pub fn done(&self) {
        let deadline = Instant::now() + DONE_FLUSH_TIMEOUT;
        if !self.flush_ack(DONE_FLUSH_TIMEOUT) {
            self.detach();
            return;
        }
        let mut stream = loop {
            if self.inner.detached.load(Ordering::Acquire) {
                return;
            }
            if let Ok(guard) = self.inner.writer.try_lock() {
                break guard;
            }
            if Instant::now() >= deadline {
                self.detach();
                return;
            }
            std::thread::sleep(Duration::from_millis(2));
        };
        if self.inner.detached.load(Ordering::Acquire) {
            return;
        }
        let wait = deadline
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(100));
        let _ = stream.set_write_timeout(Some(wait));
        if write_frame(&mut *stream, DONE, &[]).is_err() {
            drop(stream);
            self.detach();
        }
    }

    /// 斷開（後端要關了）：不必等正在送出的內容，直接關閉雙向連線打斷阻塞中的寫入；保管程序照樣拿著 CLI。
    pub fn detach(&self) {
        self.inner.close_now();
    }
}

/// 寫到保管程序的終端（會話的輸入）。
pub struct LinkWriter(pub Arc<Link>);

impl Write for LinkWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        self.0.input(data)?;
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// 結束保管程序裡的 CLI（跟本機的一樣送 SIGHUP，CLI 會把紀錄寫好）。
#[derive(Clone)]
pub struct LinkKiller(pub Arc<Link>);

impl std::fmt::Debug for LinkKiller {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "LinkKiller({})", self.0.pid)
    }
}

impl ChildKiller for LinkKiller {
    fn kill(&mut self) -> io::Result<()> {
        self.0.kill()
    }

    fn clone_killer(&self) -> Box<dyn ChildKiller + Send + Sync> {
        Box::new(self.clone())
    }
}

/// 開一個保管程序替這個會話啟動 CLI，等它準備好、接上。`binary` 是 tap-code-server 自己。
/// 把保管程序包在另一個程式裡啟動（成員會話的 `systemd-run --scope …`，見 `teams::member_limits`）。被包的
/// 程式要原地 `exec` 保管程序：PID、標準輸入輸出、行程群組都照舊，協定與 `VERSION` 不變。
#[derive(Clone, Debug)]
pub struct Wrap {
    pub program: std::ffi::OsString,
    pub args: Vec<std::ffi::OsString>,
    pub env: Vec<(std::ffi::OsString, std::ffi::OsString)>,
}

/// 包著啟動時，包的程式自己沒能開出保管程序（例如 systemd 拒絕開 scope）：保管程序沒有開始，呼叫的一方
/// 可以改成不包再試，不會出現兩個保管程序。
#[derive(Debug)]
pub struct WrapFailed(pub String);

impl std::fmt::Display for WrapFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "未能在资源限制中启动会话的保管程序：{}", self.0)
    }
}

impl std::error::Error for WrapFailed {}

/// 開不了保管程序：後端所在的 Job（Windows 的工作排程器、服務管理員開的）不讓子程序脫離。保管程序沒有開始，
/// 呼叫的一方改成自己開終端（跟 `TAP_CODE_HOLD=0` 一樣；後端重啟時這個會話會停下）。
#[derive(Debug)]
pub struct Unavailable(pub String);

impl std::fmt::Display for Unavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "执行内核所在的 Job 不允许子程序脱离，无法启动会话的保管程序：{}",
            self.0
        )
    }
}

impl std::error::Error for Unavailable {}

pub fn launch(
    binary: &Path,
    data_dir: &Path,
    id: &str,
    spec: &Spec,
) -> Result<(Arc<Link>, Welcome, LinkReader)> {
    launch_wrapped(binary, data_dir, id, spec, None)
}

pub fn launch_wrapped(
    binary: &Path,
    data_dir: &Path,
    id: &str,
    spec: &Spec,
    wrap: Option<&Wrap>,
) -> Result<(Arc<Link>, Welcome, LinkReader)> {
    let mut command = match wrap {
        Some(wrap) => {
            let mut command = std::process::Command::new(&wrap.program);
            command.args(&wrap.args).arg(binary);
            for (name, value) in &wrap.env {
                command.env(name, value);
            }
            command
        }
        None => std::process::Command::new(binary),
    };
    command
        .arg("--data-dir")
        .arg(data_dir)
        .arg("hold")
        .arg(id)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    // 自己一個行程群組：後端收到的信號（Ctrl+C、整組結束）不會傳給它。Windows 另外不帶主控台、脫離後端所在的
    // Job；那個 Job 不讓子程序脫離時回 `Unavailable`。
    let mut process = match process::detach_holder(&mut command).spawn() {
        Ok(process) => process,
        Err(error) if process::breakaway_denied(&error) => {
            return Err(Unavailable(error.to_string()).into())
        }
        Err(error) => return Err(anyhow::Error::new(error).context("没能启动会话的保管程序")),
    };
    let mut input = process.stdin.take().context("没能启动会话的保管程序")?;
    let payload = serde_json::to_vec(spec)?;
    // 在背景執行緒寫入規格並放開管線：
    // 1. 包著啟動（例如 systemd-run）立即失敗時，寫入可能收到 Broken pipe，不該提早跳過 WrapFailed 判斷；
    // 2. 規格超過 64 KiB 管線緩衝時不會阻塞主執行緒讀取 stdout 與判斷程序結束。
    let (write_tx, write_rx) = mpsc::channel();
    std::thread::spawn(move || {
        let result = input.write_all(&payload);
        drop(input);
        let _ = write_tx.send(result);
    });
    let output = process.stdout.take().context("没能启动会话的保管程序")?;
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let _ = BufReader::new(output).read_line(&mut line);
        let _ = sender.send(line);
    });
    let line = receiver.recv_timeout(READY_WAIT).unwrap_or_default();
    if wrap.is_some() && line.trim().is_empty() {
        // 一行都沒印就結束（不論寫規格是否遇到 Broken pipe）：包的程式自己失敗，保管程序沒有開始。
        // 還在跑的不算（可能是保管程序卡住），照下面的一般錯誤處理，不讓呼叫的一方再開第二個。
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        loop {
            match process.try_wait() {
                Ok(Some(status)) => return Err(WrapFailed(status.to_string()).into()),
                Ok(None) if std::time::Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(20))
                }
                _ => break,
            }
        }
    }
    // 它是這個後端的子程序：結束時收掉（後端先重啟的話，由系統收）。
    std::thread::spawn(move || {
        let _ = process.wait();
    });
    let line = line.trim();
    if let Some(reason) = line.strip_prefix("error ") {
        bail!("{reason}");
    }
    if !line.starts_with("ready ") {
        if let Ok(Err(error)) = write_rx.try_recv() {
            if error.kind() != std::io::ErrorKind::BrokenPipe {
                return Err(error).context("没能向会话的保管程序写入启动规格");
            }
        }
        bail!("会话的保管程序没有准备好");
    }
    Link::connect(&socket_path(data_dir, id), Some(0))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_version_one_welcome_without_memory_guard_proof_still_decodes() {
        let old = serde_json::json!({"version":1,"pid":500,"start":0,"end":10,"from":1,
            "exit":null,"cols":120,"rows":36,"meta":{}});
        let welcome: Welcome = serde_json::from_value(old.clone()).unwrap();
        assert_eq!(welcome.version, VERSION);
        assert!(welcome.guard_root.is_none());
        assert_eq!(serde_json::to_value(welcome).unwrap(), old);
    }

    #[test]
    fn welcome_ignores_incompatible_memory_guard_proof_only() {
        let old = serde_json::json!({"version":1,"pid":500,"start":0,"end":10,"from":1,
            "exit":null,"cols":120,"rows":36,"meta":{"preset":["--example"]}});
        let proof = serde_json::json!({
            "sessionId":"example", "runGeneration":uuid::Uuid::nil(), "bootId":uuid::Uuid::nil(),
            "identity":{
                "pid":500, "ppid":2, "startTicks":1, "uids":[1,1,1,1], "namespaces":([[1,1]; 7]),
                "cgroup":"0::/", "exe":"bash", "image":[1,2], "execLayout":[3,4]
            }
        });
        let mut supported = old.clone();
        supported["guardRoot"] = proof.clone();
        let welcome: Welcome = serde_json::from_value(supported.clone()).unwrap();
        assert!(welcome.guard_root.is_some());
        assert_eq!(serde_json::to_value(welcome).unwrap(), supported);

        for (field, replacement) in [
            ("execLayout", None),
            ("namespaces", Some(serde_json::json!(([[1, 1]; 6])))),
            ("startTicks", Some(serde_json::json!("incorrect type"))),
        ] {
            let mut input = supported.clone();
            let identity = input["guardRoot"]["identity"].as_object_mut().unwrap();
            if let Some(replacement) = replacement {
                identity.insert(field.into(), replacement);
            } else {
                identity.remove(field);
            }
            let welcome: Welcome = serde_json::from_value(input).unwrap();
            assert!(welcome.guard_root.is_none(), "{field}");
            assert_eq!(serde_json::to_value(welcome).unwrap(), old);
        }
    }

    /// 測試開的程序：中途斷言失敗也收掉。只給用 /bin/sh 的測試用。
    #[cfg(unix)]
    struct Owned(std::process::Child);

    #[cfg(unix)]
    impl Drop for Owned {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    // 用 /bin/sh 當 CLI（Windows 沒有）。
    #[cfg(unix)]
    #[test]
    fn a_reaped_cli_is_not_sent_the_second_hangup_even_if_its_pid_is_reused() {
        // 第一次 SIGHUP 送出之後、補送之前 CLI 結束並收屍：PID 可能已經給了別的程序，補送不能送。用另一個在跑、
        // 每收到一次 SIGHUP 印一行的程序當「重用了這個 PID 的程序」，看它收到幾次。
        let mut stranger = std::process::Command::new("sh")
            .args([
                "-c",
                "trap 'echo tap-hup' HUP; echo tap-ready; while :; do sleep 0.1; done",
            ])
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = stranger.stdout.take().unwrap();
        let stranger = Owned(stranger);
        let (line, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for text in BufReader::new(output).lines() {
                let Ok(text) = text else { return };
                if line.send(text).is_err() {
                    return;
                }
            }
        });
        let ready = lines.recv_timeout(Duration::from_secs(30));
        let hangup = Hangup::new(Some(stranger.0.id()));
        let first = hangup.hang_up().ok();
        let heard = lines.recv_timeout(Duration::from_secs(30));
        // 這個 `Hangup` 的 CLI（`true`）結束、收屍。
        let pair = native_pty_system()
            .openpty(PtySize {
                rows: 24,
                cols: 80,
                pixel_width: 0,
                pixel_height: 0,
            })
            .unwrap();
        let mut child = pair
            .slave
            .spawn_command(CommandBuilder::new("true"))
            .unwrap();
        drop(pair.slave);
        let start = std::time::Instant::now();
        let mut reaped = None;
        while reaped.is_none() && start.elapsed() < Duration::from_secs(30) {
            reaped = hangup.try_reap(&mut child);
            std::thread::sleep(REAP_POLL);
        }
        // 補送的時間過了：沒有再收到。
        let resent = lines.recv_timeout(END_RESEND + Duration::from_secs(1));
        let again = hangup.hang_up().ok();
        drop(stranger);
        assert_eq!(ready.as_deref(), Ok("tap-ready"));
        assert_eq!(first, Some(Sent::Sent));
        assert_eq!(heard.as_deref(), Ok("tap-hup"));
        assert!(reaped.is_some(), "30 秒内未收回子程序");
        assert!(resent.is_err(), "已收回的 PID 仍收到补送的结束信号");
        assert_eq!(again, Some(Sent::Gone));
    }

    #[test]
    fn frames_round_trip_and_reject_oversized_ones() {
        let mut bytes = Vec::new();
        write_frame(&mut bytes, INPUT, b"ls\r").unwrap();
        write_frame(&mut bytes, ACK, &42u64.to_be_bytes()).unwrap();
        let mut reader = io::Cursor::new(bytes);
        assert_eq!(read_frame(&mut reader).unwrap(), (INPUT, b"ls\r".to_vec()));
        assert_eq!(
            read_frame(&mut reader).unwrap(),
            (ACK, 42u64.to_be_bytes().to_vec())
        );
        let mut huge = vec![OUTPUT];
        huge.extend_from_slice(&u32::MAX.to_be_bytes());
        assert!(read_frame(&mut io::Cursor::new(huge)).is_err());
    }

    #[test]
    fn kept_output_drops_the_oldest_and_resumes_from_a_position() {
        let mut kept = Kept::default();
        kept.push(b"hello ", 10);
        kept.push(b"world!", 10);
        // 只留最後 10 個位元組：前兩個丟掉了。
        assert_eq!((kept.start, kept.end()), (2, 12));
        assert_eq!(kept.since(6), (6, b"world!".to_vec()));
        // 要的比留著的還早：從留著的最前面開始。
        assert_eq!(kept.since(0), (2, b"llo world!".to_vec()));
        // 已經都有了：沒有要補的。
        assert_eq!(kept.since(99), (12, Vec::new()));
    }

    // 用 /bin/sh 當 CLI（Windows 沒有）。
    #[cfg(unix)]
    #[test]
    fn start_injects_agy_auto_update_disable_and_respects_spec_override() {
        if std::env::var_os(crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some() {
            crate::agents::rerun_exact_test_with_env(
                "holder::tests::start_injects_agy_auto_update_disable_and_respects_spec_override",
                &[],
                &[crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV],
            );
            return;
        }
        let data = tempfile::tempdir().unwrap();
        let run_case = |id: &str, env: Vec<(String, String)>, out_name: &str| -> String {
            let out = data.path().join(out_name);
            let spec = Spec {
                program: "/bin/sh".into(),
                args: vec![
                    "-c".into(),
                    format!(
                        "printf '%s\\n' \"$AGY_CLI_DISABLE_AUTO_UPDATE\" > '{}'",
                        out.display()
                    ),
                ],
                cwd: data.path().to_path_buf(),
                env,
                env_remove: Vec::new(),
                cols: 80,
                rows: 24,
                meta: serde_json::json!({}),
            };
            let (holder, _listener) = start(data.path(), id, spec).unwrap();
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut result = None;
            while std::time::Instant::now() < deadline {
                if let Ok(content) = std::fs::read_to_string(&out) {
                    if let Some(line) = content.strip_suffix('\n') {
                        result = Some(line.trim_end_matches('\r').to_string());
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            let _ = holder.killer.lock().unwrap().kill();
            let _ = std::fs::remove_file(&holder.socket);
            result.expect("受保管子程序應寫出環境變數值")
        };

        assert_eq!(
            run_case(
                "11111111-1111-4111-8111-111111111111",
                Vec::new(),
                "default.txt"
            ),
            "true"
        );
        assert_eq!(
            run_case(
                "22222222-2222-4222-8222-222222222222",
                vec![(
                    crate::agents::AGY_DISABLE_AUTO_UPDATE_ENV.into(),
                    "false".into()
                )],
                "override.txt"
            ),
            "false"
        );
    }

    #[cfg(unix)]
    #[test]
    fn link_detach_unblocks_a_stuck_outbound_write_within_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let socket = socket_path(dir.path(), "33333333-3333-4333-8333-333333333333");
        std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
        let listener = Listener::bind_private(&socket).unwrap();
        let (peer_tx, peer_rx) = mpsc::channel();
        std::thread::spawn(move || {
            let Some(Ok(mut server)) = listener.incoming().next() else {
                return;
            };
            let (kind, payload) = read_frame(&mut server).unwrap();
            assert_eq!(kind, HELLO);
            let hello: Hello = serde_json::from_slice(&payload).unwrap();
            let welcome = Welcome {
                version: hello.version,
                pid: std::process::id(),
                start: 0,
                end: 0,
                from: 0,
                exit: None,
                cols: 80,
                rows: 24,
                meta: serde_json::json!({}),
                guard_root: None,
                job: None,
            };
            write_frame(&mut server, WELCOME, &serde_json::to_vec(&welcome).unwrap()).unwrap();
            // 保持連線開啟但不讀取任何後續框，讓後端送出佇列填滿並卡在寫入呼叫。
            let _ = peer_tx.send(server);
        });

        let (link, _, _reader) = Link::connect(&socket, Some(0)).unwrap();
        let peer = peer_rx.recv_timeout(Duration::from_secs(3)).unwrap();

        let writing_link = Arc::clone(&link);
        let in_write = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let in_write_bg = Arc::clone(&in_write);
        let (write_done_tx, write_done_rx) = mpsc::channel();
        std::thread::spawn(move || {
            let chunk = vec![b'x'; FRAME_LIMIT];
            let mut result = Ok(());
            for _ in 0..32 {
                in_write_bg.store(true, std::sync::atomic::Ordering::Release);
                result = writing_link.input(&chunk);
                in_write_bg.store(false, std::sync::atomic::Ordering::Release);
                if result.is_err() {
                    break;
                }
            }
            let _ = write_done_tx.send(result);
        });

        // 等到寫入執行緒確實卡在滿了的 socket 上。
        let wait_block = std::time::Instant::now();
        loop {
            std::thread::sleep(Duration::from_millis(80));
            if in_write.load(std::sync::atomic::Ordering::Acquire) {
                break;
            }
            assert!(
                wait_block.elapsed() < Duration::from_secs(3),
                "送出佇列未在期限內填滿阻塞"
            );
        }

        let detaching = Arc::clone(&link);
        let (detach_tx, detach_rx) = mpsc::channel();
        std::thread::spawn(move || {
            detaching.detach();
            let _ = detach_tx.send(());
        });

        let detach_res = detach_rx.recv_timeout(Duration::from_millis(500));
        let write_res = write_done_rx.recv_timeout(Duration::from_millis(500));
        // 無論斷言是否通過都先釋放對端，避免失敗時測試執行緒殘留。
        drop(peer);
        assert!(
            detach_res.is_ok(),
            "detach 被卡住的送出擋住，未在 500ms 內完成"
        );
        assert!(
            matches!(write_res, Ok(Err(_))),
            "detach 後卡住的送出應立即被打斷並回報錯誤，實際：{write_res:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn holder_processes_ack_input_resize_and_kill_while_outbound_output_is_jammed() {
        let data = tempfile::tempdir().unwrap();
        let id = "44444444-4444-4444-8444-444444444444";
        let big = data.path().join("burst.bin");
        std::fs::write(&big, vec![b'A'; 3 * 1024 * 1024]).unwrap();
        let marker = data.path().join("input-marker.txt");
        let ready = data.path().join("ready.txt");
        // POSIX 非互動背景子程序預設會將 stdin 重導向 /dev/null，先以 fd 3 保留終端標準輸入；
        // 關閉回顯後，背景讀取一行寫入標記檔，前景輸出 3 MiB 把保管程序往後端的佇列與積壓上限一併塞滿。
        let script = format!(
            "exec 3<&0; \
             stty -echo 2>/dev/null || true; \
             (IFS= read -r line <&3 && printf '%s' \"$line\" > '{}') & \
             printf 'ok' > '{}'; \
             cat '{}'; \
             while :; do sleep 1; done",
            marker.display(),
            ready.display(),
            big.display()
        );
        let spec = Spec {
            program: "/bin/sh".into(),
            args: vec!["-c".into(), script],
            cwd: data.path().to_path_buf(),
            env: Vec::new(),
            env_remove: Vec::new(),
            cols: 80,
            rows: 24,
            meta: serde_json::json!({}),
        };
        let (holder, listener) = start(data.path(), id, spec).unwrap();
        let pid = holder.pid;

        struct Cleanup {
            holder: Arc<Holder>,
            pid: u32,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = self.holder.killer.lock().unwrap().kill();
                if self.pid > 0 {
                    unsafe {
                        libc::kill(-(self.pid as i32), libc::SIGKILL);
                        libc::kill(self.pid as i32, libc::SIGKILL);
                    }
                }
                let _ = std::fs::remove_file(&self.holder.socket);
            }
        }
        let _cleanup = Cleanup {
            holder: Arc::clone(&holder),
            pid,
        };

        let serving = Arc::clone(&holder);
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let holder = Arc::clone(&serving);
                std::thread::spawn(move || {
                    let _ = holder.welcome(stream);
                });
            }
        });

        let mut jammed = Stream::connect(&holder.socket).unwrap();
        let hello = serde_json::to_vec(&Hello {
            version: VERSION,
            from: Some(0),
        })
        .unwrap();
        write_frame(&mut jammed, HELLO, &hello).unwrap();
        let (kind, _) = read_frame(&mut jammed).unwrap();
        assert_eq!(kind, WELCOME);

        let wait_ready = std::time::Instant::now();
        while !ready.exists() {
            assert!(
                wait_ready.elapsed() < Duration::from_secs(5),
                "子程序未進入輸出階段"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
        // 完全不讀 jammed 上的 OUTPUT，讓保管程序送往用戶端的佇列徹底塞滿。
        std::thread::sleep(Duration::from_millis(350));

        // 輸出仍塞住時依序送出 ACK、RESIZE 與 INPUT。
        write_frame(&mut jammed, ACK, &123_456u64.to_be_bytes()).unwrap();
        let mut resize = Vec::from(132u16.to_be_bytes());
        resize.extend_from_slice(&45u16.to_be_bytes());
        write_frame(&mut jammed, RESIZE, &resize).unwrap();
        write_frame(&mut jammed, INPUT, b"jammed-input-ok\n").unwrap();

        let input_deadline = std::time::Instant::now() + Duration::from_secs(3);
        let mut got_input = false;
        while std::time::Instant::now() < input_deadline {
            if std::fs::read_to_string(&marker).ok().as_deref() == Some("jammed-input-ok") {
                got_input = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        if !got_input {
            drop(jammed);
            panic!("保管程序輸出塞住時未能在 3 秒內處理 ACK 與輸入");
        }

        // 仍然不讀 OUTPUT，直接送出結束指示。
        write_frame(&mut jammed, KILL, &[]).unwrap();
        let kill_deadline = std::time::Instant::now() + Duration::from_secs(5);
        let mut exited = false;
        while std::time::Instant::now() < kill_deadline {
            if !crate::system::alive(pid) {
                exited = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        if !exited {
            drop(jammed);
            panic!("保管程序輸出塞住時未能在 5 秒內處理 KILL 結束子程序");
        }

        // 新連線接上時應能看到塞住期間更新過的 ACK 位置、終端尺寸與結束碼。
        let (again, resumed, _reader) = Link::connect(&holder.socket, None).unwrap();
        assert_eq!(resumed.from, 123_456);
        assert_eq!((resumed.cols, resumed.rows), (132, 45));
        assert!(resumed.exit.is_some());
        again.done();
        drop(jammed);
    }

    #[cfg(unix)]
    #[test]
    fn holder_processes_ack_resize_and_kill_when_pty_stdin_buffer_is_full() {
        let data = tempfile::tempdir().unwrap();
        let id = "99999999-9999-4999-8999-999999999999";
        let ready = data.path().join("ready-stdin.txt");
        // 子程序完全不讀標準輸入，貼入大段文字會把 PTY 輸入緩衝塞滿。
        let script = format!(
            "stty -echo 2>/dev/null || true; printf 'ok' > '{}'; while :; do sleep 1; done",
            ready.display()
        );
        let spec = Spec {
            program: "/bin/sh".into(),
            args: vec!["-c".into(), script],
            cwd: data.path().to_path_buf(),
            env: Vec::new(),
            env_remove: Vec::new(),
            cols: 80,
            rows: 24,
            meta: serde_json::json!({}),
        };
        let (holder, listener) = start(data.path(), id, spec).unwrap();
        let pid = holder.pid;

        struct Cleanup {
            holder: Arc<Holder>,
            pid: u32,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = self.holder.killer.lock().unwrap().kill();
                if self.pid > 0 {
                    unsafe {
                        libc::kill(-(self.pid as i32), libc::SIGKILL);
                        libc::kill(self.pid as i32, libc::SIGKILL);
                    }
                }
                let _ = std::fs::remove_file(&self.holder.socket);
            }
        }
        let _cleanup = Cleanup {
            holder: Arc::clone(&holder),
            pid,
        };

        let serving = Arc::clone(&holder);
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let holder = Arc::clone(&serving);
                std::thread::spawn(move || {
                    let _ = holder.welcome(stream);
                });
            }
        });

        let (link, _, _reader) = Link::connect(&holder.socket, Some(0)).unwrap();
        let wait_ready = Instant::now();
        while !ready.exists() {
            assert!(wait_ready.elapsed() < Duration::from_secs(5));
            std::thread::sleep(Duration::from_millis(20));
        }

        // 送出超過上限（5 MiB > INPUT_QUEUE_LIMIT）的輸入填滿 PTY 標準輸入緩衝與待寫佇列，
        // 確認佇列嚴格受限、不無限增長，且後續 ACK、RESIZE 與 KILL 仍能被保管程序即時處理。
        let chunk = vec![b'k'; 256 * 1024];
        for _ in 0..20 {
            link.input(&chunk).unwrap();
        }
        link.ack(512);
        assert!(link.flush_ack(Duration::from_secs(1)));
        {
            let queue = holder.input_queue.lock().unwrap();
            assert!(
                queue.bytes.len() <= INPUT_QUEUE_LIMIT,
                "待寫輸入佇列超過上限：{}",
                queue.bytes.len()
            );
            assert!(
                queue.dropped > 0,
                "超過上限的待寫輸入應被捨棄而非無限佔用記憶體"
            );
        }
        link.resize(110, 36).unwrap();
        link.kill().unwrap();

        let kill_deadline = Instant::now() + Duration::from_secs(5);
        while crate::system::alive(pid) {
            assert!(
                Instant::now() < kill_deadline,
                "PTY 輸入緩衝塞滿時保管程序未能在 5 秒內處理 KILL"
            );
            std::thread::sleep(Duration::from_millis(25));
        }

        let (again, resumed, _) = Link::connect(&holder.socket, None).unwrap();
        assert_eq!((resumed.cols, resumed.rows), (110, 36));
        assert!(resumed.exit.is_some());
        again.done();
    }

    #[cfg(unix)]
    #[test]
    fn holder_retains_unpersisted_in_flight_output_when_backlog_hits_limit_and_client_reconnects() {
        let data = tempfile::tempdir().unwrap();
        let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
        let total = 6 * 1024 * 1024;
        let mut expected = Vec::with_capacity(total);
        for idx in 0..(total / 8) {
            expected.extend_from_slice(&(idx as u64).to_be_bytes());
        }
        let burst_path = data.path().join("burst-6m.bin");
        std::fs::write(&burst_path, &expected).unwrap();

        // 關閉終端字元轉換與回顯，輸出完整 6 MiB 二進位內容與結尾標記。
        let script = format!(
            "stty raw -echo 2>/dev/null || true; \
             printf '<<B6M>>'; \
             cat '{}'; \
             printf '<<E6M>>'; \
             while :; do sleep 1; done",
            burst_path.display()
        );
        let spec = Spec {
            program: "/bin/sh".into(),
            args: vec!["-c".into(), script],
            cwd: data.path().to_path_buf(),
            env: Vec::new(),
            env_remove: Vec::new(),
            cols: 80,
            rows: 24,
            meta: serde_json::json!({}),
        };
        let (holder, listener) = start(data.path(), id, spec).unwrap();
        let pid = holder.pid;

        struct Cleanup {
            holder: Arc<Holder>,
            pid: u32,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = self.holder.killer.lock().unwrap().kill();
                if self.pid > 0 {
                    unsafe {
                        libc::kill(-(self.pid as i32), libc::SIGKILL);
                        libc::kill(self.pid as i32, libc::SIGKILL);
                    }
                }
                let _ = std::fs::remove_file(&self.holder.socket);
            }
        }
        let _cleanup = Cleanup {
            holder: Arc::clone(&holder),
            pid,
        };

        let serving = Arc::clone(&holder);
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let holder = Arc::clone(&serving);
                std::thread::spawn(move || {
                    let _ = holder.welcome(stream);
                });
            }
        });

        let (client1, _, mut reader1) = Link::connect(&holder.socket, Some(0)).unwrap();
        let mut received1 = Vec::new();
        // 先讀 3 MiB 後停止讀取，模擬執行內核讀進記憶體但最後 512 KiB 尚未落盤時停住。
        while received1.len() < 3 * 1024 * 1024 {
            match reader1.next() {
                Incoming::Output { offset, data } => {
                    assert_eq!(offset as usize, received1.len());
                    received1.extend_from_slice(&data);
                }
                other => panic!("讀取前段輸出時連線異常結束：{other:?}"),
            }
        }
        let persisted = (received1.len() - 512 * 1024) as u64;
        client1.ack(persisted);
        assert!(client1.flush_ack(Duration::from_secs(1)));

        // 完全停止從 reader1 讀取，等到保管程序的積壓達到上限並穩定下來（此時 kept.end() 已超過 4 MiB 環形緩衝大小）。
        let wait_cap = Instant::now();
        let mut prev_end = 0u64;
        let mut stable_ticks = 0usize;
        loop {
            std::thread::sleep(Duration::from_millis(60));
            let cur_end = holder.state.lock().unwrap().kept.end();
            if cur_end > KEEP as u64 && cur_end == prev_end {
                stable_ticks += 1;
                if stable_ticks >= 3 {
                    break;
                }
            } else {
                stable_ticks = 0;
                prev_end = cur_end;
            }
            assert!(
                wait_cap.elapsed() < Duration::from_secs(5),
                "積壓未在期限內達到流量控制上限（cur_end={cur_end}）"
            );
        }

        // 第一任後端斷開，第二任後端從較早、已寫入回放的 persisted 位置重新接上。
        client1.detach();
        drop(reader1);

        let (client2, resumed, mut reader2) =
            Link::connect(&holder.socket, Some(persisted)).unwrap();
        assert_eq!(
            resumed.from, persisted,
            "在途未落盤區段已被擠出保管緩衝：要求從 {persisted} 接回，實際被推到 {}",
            resumed.from
        );

        let mut combined = received1[..persisted as usize].to_vec();
        let end_tag = b"<<E6M>>";
        while !combined
            .windows(end_tag.len())
            .rev()
            .take(64)
            .any(|w| w == end_tag)
        {
            match reader2.next() {
                Incoming::Output { offset, data } => {
                    assert_eq!(
                        offset as usize,
                        combined.len(),
                        "補送位移不連續：offset={offset}, combined={}",
                        combined.len()
                    );
                    combined.extend_from_slice(&data);
                }
                other => panic!("讀取補送輸出時異常結束：{other:?}"),
            }
        }

        let begin_tag = b"<<B6M>>";
        let start = combined
            .windows(begin_tag.len())
            .position(|w| w == begin_tag)
            .expect("找不到起始標記")
            + begin_tag.len();
        let end = combined[start..]
            .windows(end_tag.len())
            .position(|w| w == end_tag)
            .expect("找不到結束標記")
            + start;
        let payload = &combined[start..end];
        assert_eq!(payload.len(), expected.len());
        assert!(
            payload == expected.as_slice(),
            "積壓滿載後從較早回放位置接回的內容與原始輸出並非逐位元組相同"
        );

        client2.kill().unwrap();
        client2.detach();
    }

    #[cfg(unix)]
    #[test]
    fn link_done_waits_for_concurrent_write_lock_within_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let socket = socket_path(dir.path(), "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb");
        std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
        let listener = Listener::bind_private(&socket).unwrap();

        let server = std::thread::spawn(move || -> Vec<u8> {
            let mut stream = listener.incoming().next().unwrap().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(3)))
                .unwrap();
            let (kind, payload) = read_frame(&mut stream).unwrap();
            assert_eq!(kind, HELLO);
            let hello: Hello = serde_json::from_slice(&payload).unwrap();
            let welcome = Welcome {
                version: hello.version,
                pid: std::process::id(),
                start: 0,
                end: 0,
                from: 0,
                exit: None,
                cols: 80,
                rows: 24,
                meta: serde_json::json!({}),
                guard_root: None,
                job: None,
            };
            write_frame(&mut stream, WELCOME, &serde_json::to_vec(&welcome).unwrap()).unwrap();

            let mut kinds = Vec::new();
            while let Ok((k, _)) = read_frame(&mut stream) {
                kinds.push(k);
                if k == DONE {
                    break;
                }
            }
            kinds
        });

        let (link, _, _reader) = Link::connect(&socket, Some(0)).unwrap();
        link.ack(64);
        assert!(link.flush_ack(Duration::from_secs(1)));

        // 模擬另一個執行緒正持著 writer 鎖送出輸入或調整大小，確認 done() 會等待寫入權而非直接 detach 漏送 DONE。
        let holding = Arc::clone(&link);
        let (locked_tx, locked_rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut guard = holding.inner.writer.lock().unwrap();
            let _ = locked_tx.send(());
            std::thread::sleep(Duration::from_millis(80));
            let _ = write_frame(&mut *guard, RESIZE, &[0, 100, 0, 30]);
        });
        locked_rx.recv_timeout(Duration::from_secs(1)).unwrap();

        link.done();
        let kinds = server.join().unwrap();
        assert!(
            kinds.contains(&RESIZE) && kinds.last() == Some(&DONE),
            "done() 應等到併發寫入完成後送出 DONE，實際收到框種類：{kinds:?}"
        );
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：保管程序在這個程序裡開
    /// （`start`），自己跑接受連線的迴圈（`serve` 收尾時會結束整個程序，不用）。CLI 是 cmd.exe 與 ping 自己。
    #[cfg(windows)]
    mod windows_smoke {
        use super::super::*;
        use std::{
            os::windows::process::CommandExt,
            process::Command,
            sync::mpsc,
            time::{Duration, Instant},
        };

        const WAIT: Duration = Duration::from_secs(30);

        /// 去掉控制序列與空白：ConPTY 會重繪畫面，空白可能換成游標移動。
        fn plain(bytes: &[u8]) -> String {
            let text = String::from_utf8_lossy(bytes);
            let mut out = String::new();
            let mut chars = text.chars().peekable();
            while let Some(c) = chars.next() {
                match c {
                    '\u{1b}' => match chars.next() {
                        Some('[') => {
                            for c in chars.by_ref() {
                                if ('@'..='~').contains(&c) {
                                    break;
                                }
                            }
                        }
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

        /// 在這個程序裡開的保管程序；測試結束（含失敗）時結束這個會話的 Job、關掉終端。
        struct Held {
            holder: Arc<Holder>,
            data: tempfile::TempDir,
            id: String,
        }

        impl Drop for Held {
            fn drop(&mut self) {
                if let Some(job) = &self.holder.job {
                    let _ = job.terminate();
                }
                close_console(&self.holder.master);
            }
        }

        fn hold(args: &[&str]) -> Held {
            let data = tempfile::tempdir().unwrap();
            let id = uuid::Uuid::new_v4().to_string();
            let spec = Spec {
                program: args[0].into(),
                args: args[1..].iter().map(|arg| arg.to_string()).collect(),
                cwd: data.path().to_path_buf(),
                env: Vec::new(),
                env_remove: Vec::new(),
                cols: 120,
                rows: 30,
                meta: serde_json::json!({ "test": true }),
            };
            let (holder, listener) = start(data.path(), &id, spec).unwrap();
            let serving = Arc::clone(&holder);
            std::thread::spawn(move || {
                for stream in listener.incoming() {
                    let Ok(stream) = stream else { continue };
                    let holder = Arc::clone(&serving);
                    std::thread::spawn(move || {
                        let _ = holder.welcome(stream);
                    });
                }
            });
            Held { holder, data, id }
        }

        impl Held {
            fn socket(&self) -> PathBuf {
                socket_path(self.data.path(), &self.id)
            }
        }

        /// 讀保管程序送來的（另一條執行緒），交給 channel。
        fn relay(mut reader: LinkReader) -> mpsc::Receiver<Incoming> {
            let (sender, receiver) = mpsc::channel();
            std::thread::spawn(move || loop {
                let incoming = reader.next();
                let closed = incoming == Incoming::Closed;
                if sender.send(incoming).is_err() || closed {
                    break;
                }
            });
            receiver
        }

        /// 讀到輸出裡出現這段字；傳回第一段輸出的位置與讀到的最後位置。
        fn expect(
            receiver: &mpsc::Receiver<Incoming>,
            seen: &mut Vec<u8>,
            text: &str,
        ) -> (Option<u64>, u64) {
            let deadline = Instant::now() + WAIT;
            let (mut first, mut end) = (None, 0);
            while !plain(seen).contains(text) {
                let left = deadline.saturating_duration_since(Instant::now());
                match receiver.recv_timeout(left) {
                    Ok(Incoming::Output { offset, data }) => {
                        first.get_or_insert(offset);
                        end = offset + data.len() as u64;
                        seen.extend(data);
                    }
                    Ok(other) => panic!(
                        "讀到 {text:?} 之前就收到 {other:?}，讀到的是 {:?}",
                        String::from_utf8_lossy(seen)
                    ),
                    Err(_) => panic!(
                        "{WAIT:?} 內沒有讀到 {text:?}，讀到的是 {:?}",
                        String::from_utf8_lossy(seen)
                    ),
                }
            }
            (first, end)
        }

        /// 等到 CLI 結束（略過之前的輸出），傳回結束碼。
        fn exit_code(receiver: &mpsc::Receiver<Incoming>) -> u32 {
            let deadline = Instant::now() + WAIT;
            loop {
                let left = deadline.saturating_duration_since(Instant::now());
                match receiver.recv_timeout(left) {
                    Ok(Incoming::Output { .. }) => {}
                    Ok(Incoming::Exit(code)) => return code,
                    Ok(Incoming::Closed) => panic!("CLI 還沒結束，連線就斷了"),
                    Err(_) => panic!("{WAIT:?} 內 CLI 沒有結束"),
                }
            }
        }

        fn wait_until(what: &str, mut done: impl FnMut() -> bool) {
            let deadline = Instant::now() + WAIT;
            while !done() {
                assert!(Instant::now() < deadline, "{WAIT:?} 內沒有{what}");
                std::thread::sleep(Duration::from_millis(20));
            }
        }

        #[test]
        fn windows_smoke_a_held_cli_relays_output_and_resumes_after_a_reconnect() {
            let held = hold(&["cmd.exe", "/d", "/q"]);
            let socket = held.socket();
            // 標記檔在只給自己的資料夾裡、本身也只給自己。
            assert!(crate::system::access::only_current_user(&socket).unwrap());
            let (link, welcome, reader) = Link::connect(&socket, Some(0)).unwrap();
            assert_eq!(welcome.version, VERSION);
            assert_eq!(welcome.meta["test"], true);
            assert!(welcome.pid > 0 && welcome.exit.is_none());
            // CLI 一開好就在這個會話的 Job 裡（名稱照會話 ID，帶隨機的一段）。
            let name = welcome.job.clone().unwrap();
            assert!(name.starts_with(&format!("Local\\tap-code-{}-", held.id)));
            let job = Job::open(&name).unwrap();
            assert!(job.members().unwrap().contains(&welcome.pid));
            let incoming = relay(reader);
            let mut seen = Vec::new();
            // `%COMSPEC:~0,0%` 展開成空字串，連在一起的這段只有真的執行了才看得到（打進去的字也會顯示）。
            link.input(b"echo tap-code-%COMSPEC:~0,0%first\r").unwrap();
            let (_, acked) = expect(&incoming, &mut seen, "tap-code-first");
            link.ack(acked);
            link.resize(100, 40).unwrap();
            // 斷開期間才印出來的那一行：後端不在的那幾秒寫出來的也不丟。
            link.input(b"ping -n 3 127.0.0.1 >nul & echo tap-code-%COMSPEC:~0,0%later\r")
                .unwrap();
            let _ = link.flush_ack(Duration::from_secs(1));
            link.detach();
            wait_until("讀到斷開", || {
                matches!(
                    incoming.recv_timeout(Duration::from_millis(100)),
                    Ok(Incoming::Closed)
                )
            });
            // 再接上（跟後端重啟後的 `attach_held` 一樣不指定從哪裡開始）：從上一個後端確認收到的地方補。
            let (again, resumed, reader) = Link::connect(&socket, None).unwrap();
            assert_eq!(resumed.from, acked);
            assert_eq!((resumed.cols, resumed.rows), (100, 40));
            assert_eq!(resumed.job.as_deref(), Some(name.as_str()));
            let incoming = relay(reader);
            let mut replayed = Vec::new();
            let (first, _) = expect(&incoming, &mut replayed, "tap-code-later");
            assert_eq!(first, Some(acked));
            // 結束：關掉 ConPTY，cmd 收到關閉事件自己結束，結束的狀態照樣送到。
            again.kill().unwrap();
            exit_code(&incoming);
            again.done();
            wait_until("清空 Job", || job.members().unwrap().is_empty());
            assert!(held.holder.state.lock().unwrap().exit.is_some());
        }

        /// DETACHED_PROCESS（winbase.h）：不帶主控台。
        const DETACHED_PROCESS: u32 = 0x0000_0008;

        /// 會話開的、沒有連在終端上的程式（自己一個主控台、在背景跑的）：關掉終端結束不了它，只有結束這個
        /// 會話的 Job 才會。這裡由測試開（ping 自己）、放進同一個 Job。
        fn detached(job: &Job) -> std::process::Child {
            let child = Command::new("ping")
                .args(["-n", "60", "127.0.0.1"])
                .creation_flags(DETACHED_PROCESS)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            job.assign(&process::Child::of_std(&child).unwrap())
                .unwrap();
            child
        }

        #[test]
        fn windows_smoke_ending_a_held_session_ends_its_cli_and_what_runs_on_its_console() {
            let held = hold(&["cmd.exe", "/d", "/c", "ping", "-n", "60", "127.0.0.1"]);
            let (link, welcome, reader) = Link::connect(&held.socket(), Some(0)).unwrap();
            let job = Job::open(welcome.job.as_deref().unwrap()).unwrap();
            let mut background = detached(&job);
            let incoming = relay(reader);
            expect(&incoming, &mut Vec::new(), "127.0.0.1");
            // cmd、它在終端裡開的 ping、背景的那一個。
            assert!(job.members().unwrap().len() >= 3);
            let started = Instant::now();
            // 結束：關掉 ConPTY，CLI 與連在終端上的程式收到關閉事件結束，結束的狀態照樣送到。
            link.kill().unwrap();
            exit_code(&incoming);
            link.done();
            assert!(
                started.elapsed() < Duration::from_secs(20),
                "沒有等 ping 跑完就結束"
            );
            // 自己另開主控台的還在：跟 Unix 一樣是會話留下的程式，後端照這個 Job 收（resources.rs 的 `reap`）。
            wait_until("只剩背景的那一個", || {
                job.members().unwrap() == vec![background.id()]
            });
            let start = job
                .processes()
                .into_iter()
                .find(|proc| proc.pid == background.id())
                .unwrap()
                .start;
            assert!(job.end(background.id(), start).unwrap());
            assert_eq!(background.wait().unwrap().code(), Some(1));
            // 自己（測試的程序）不在 Job 裡、照樣在跑。
            assert!(crate::system::alive(std::process::id()));
        }

        /// 關掉終端之後 CLI 一直不結束（這裡讓關掉終端什麼都不做來模擬）：`CLOSE_GRACE` 之後結束這個會話的整個
        /// Job，連背景的程式一起；別的程序不碰。
        #[test]
        fn windows_smoke_a_cli_that_outlives_its_closed_console_is_ended_with_its_job() {
            let pair = native_pty_system()
                .openpty(PtySize {
                    rows: 24,
                    cols: 80,
                    pixel_width: 0,
                    pixel_height: 0,
                })
                .unwrap();
            let mut command = CommandBuilder::new("cmd.exe");
            command.args(["/d", "/c", "ping", "-n", "60", "127.0.0.1"]);
            let mut reader = pair.master.try_clone_reader().unwrap();
            let mut child = pair.slave.spawn_command(command).unwrap();
            let id = uuid::Uuid::new_v4().to_string();
            let hangup = Hangup::of(&*child);
            let job = session_job(&id, &hangup).unwrap();
            let hangup = hangup.with_job(Some(Arc::clone(&job)));
            hangup.on_close(|| {});
            drop(pair.slave);
            let mut background = detached(&job);
            let (sender, output) = mpsc::channel();
            std::thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                while let Ok(length @ 1..) = reader.read(&mut buffer) {
                    if sender.send(buffer[..length].to_vec()).is_err() {
                        break;
                    }
                }
            });
            let mut seen = Vec::new();
            let deadline = Instant::now() + WAIT;
            while !plain(&seen).contains("127.0.0.1") {
                let left = deadline.saturating_duration_since(Instant::now());
                seen.extend(output.recv_timeout(left).expect("沒有讀到 ping 的輸出"));
            }
            let started = Instant::now();
            assert_eq!(hangup.hang_up().unwrap(), Sent::Sent);
            let reaping = hangup.clone();
            let (done, reaped) = mpsc::channel();
            std::thread::spawn(move || {
                let _ = done.send(reaping.reap(&mut child));
            });
            assert_eq!(reaped.recv_timeout(WAIT).expect("CLI 沒有結束"), Some(1));
            let waited = started.elapsed();
            assert!(
                waited >= CLOSE_GRACE - Duration::from_millis(500),
                "沒等 CLOSE_GRACE 就強制結束（{waited:?}）"
            );
            assert_eq!(background.wait().unwrap().code(), Some(1));
            wait_until("清空 Job", || job.members().unwrap().is_empty());
            // 收屍之後不再送。
            assert_eq!(hangup.hang_up().unwrap(), Sent::Gone);
            drop(pair.master);
            assert!(crate::system::alive(std::process::id()));
        }
    }
}
