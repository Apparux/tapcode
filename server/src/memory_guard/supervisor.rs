//! 後端側記憶體保護守護程序監督器（`GuardSupervisor`）。
//!
//! 主要職責：
//! - 僅在設定開啟（非 `Off`）且目前平台合格（Linux）時啟動 `tap-code-server guard` 子程序；
//!   預設關閉，未開啟時不啟動子程序。
//! - 建立 `UnixStream::pair()` 作為有界控制通道：父端維持 `FD_CLOEXEC`，僅在 `pre_exec` 清除子端
//!   `FD_CLOEXEC` 並透過 `--control-fd` 交給 guard，確保保管程序（holder）與會話子程序不會繼承控制通道。
//! - 清除子程序環境中的敏感憑據（`env_clear`），只保留最小安全變數。
//! - 全量同步採分段傳輸（`SyncBegin` → `SyncRootsChunk` → `SyncEnd`），確保 256 筆帶證據根清單不超框。
//! - 動作期間容忍 `in_action` 心跳延長等待，不誤殺正在執行結束流程的 guard。
//! - 異常崩潰（含事故期間被核心 OOM 結束）採指數退避持續重試至上限 5 分鐘，絕不因三次快速失敗永久停用；
//!   僅平台不支援或執行檔不存在等環境錯誤才停用並記下 `disabled_reason`。
//! - 擷取 guard 的 stderr 有界轉記至後端日誌，避免兩程序搶寫同一日誌檔亦不丟失診斷訊息。
//! - 後端優雅關閉時只收斂 guard 子程序，絕不碰保管程序（holder）或會話程序。

#[cfg(target_os = "linux")]
use super::protocol::{
    read_frame, write_frame, FrameRead, GuardMessage, HostMessage, MAX_FRAME_BYTES, MAX_SYNC_ROOTS,
    PROTOCOL_VERSION, SYNC_CHUNK_TARGET_BYTES,
};
use super::protocol::{EventRecord, GuardMode, RootDescriptor, ThresholdConfig};
use anyhow::{anyhow, bail, Result};
use std::{
    path::PathBuf,
    sync::{mpsc, Arc, Mutex},
    thread::JoinHandle,
    time::Duration,
};

#[cfg(target_os = "linux")]
use std::{
    collections::{HashMap, VecDeque},
    io::{self, BufRead, BufReader, Read},
    os::unix::{
        io::{AsRawFd, RawFd},
        net::UnixStream,
        process::CommandExt,
    },
    process::{Child, Command, Stdio},
    thread,
    time::Instant,
};

/// 連續失敗達此門檻時於狀態中標記 `degraded_reason` 供介面告警（仍持續指數退避重試）。
pub const DEFAULT_DEGRADED_THRESHOLD: u32 = 3;
/// 預設穩定運行超過此時間後重設連續崩潰計數。
pub const DEFAULT_RESTART_WINDOW: Duration = Duration::from_secs(60);
/// 預設指數退避上限（5 分鐘）。
pub const DEFAULT_MAX_BACKOFF: Duration = Duration::from_secs(300);
/// 預設指數退避序列（秒）：2s → 5s → 15s → 30s → 60s → 120s → 300s，之後維持 300s 持續重試。
const DEFAULT_BACKOFF_SECS: [u64; 7] = [2, 5, 15, 30, 60, 120, 300];
/// 預設握手與同步回應逾時（可由 `SupervisorConfig.handshake_timeout` 調整）。
pub const DEFAULT_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
/// 單次設定／根變更基本確認逾時。
#[cfg(target_os = "linux")]
const ACK_TIMEOUT: Duration = Duration::from_secs(8);
/// 動作進行中收到 `in_action` 心跳時允許延長的總等待上限。
#[cfg(target_os = "linux")]
const MAX_ACTION_ACK_WAIT: Duration = Duration::from_secs(20);
/// 優雅關閉 guard 等待逾時。
const SHUTDOWN_WAIT: Duration = Duration::from_secs(2);
/// 單一 guard 實例的 stderr 轉記總量上限（256 KiB，防止異常刷屏）。
#[cfg(target_os = "linux")]
const STDERR_CAPTURE_LIMIT_BYTES: u64 = 256 * 1024;
/// 單行 stderr 日誌長度上限。
#[cfg(target_os = "linux")]
const STDERR_LINE_LIMIT_BYTES: usize = 1024;

/// 已落盤事件的觀察回呼。
pub type EventCallback = Arc<dyn Fn(EventRecord) + Send + Sync>;
pub type PersistEvent = Arc<dyn Fn(&EventRecord, bool) -> Result<()> + Send + Sync>;

#[cfg(target_os = "linux")]
const EVENT_RETRY: Duration = Duration::from_secs(5);
pub(crate) const EVENT_STORAGE_DEGRADED: &str = "无法保存内存保护事件，正在重试";

/// 監督器啟動設定。
#[derive(Clone)]
pub struct SupervisorConfig {
    pub data_dir: PathBuf,
    pub program: PathBuf,
    pub mode: GuardMode,
    pub thresholds: ThresholdConfig,
    pub tick_ms: u64,
    /// 連續異常退出達此門檻後記錄 `degraded_reason`（仍持續指數退避重試）。
    pub degraded_threshold: u32,
    pub restart_backoff: Vec<Duration>,
    pub max_backoff: Duration,
    pub restart_window: Duration,
    pub handshake_timeout: Duration,
    pub on_event: Option<EventCallback>,
    pub persist_event: Option<PersistEvent>,
    pub settings_revision: Option<u64>,
    pub on_status: Option<Arc<dyn Fn() + Send + Sync>>,
}

impl SupervisorConfig {
    pub fn new(data_dir: PathBuf, program: PathBuf) -> Self {
        Self {
            data_dir,
            program,
            mode: GuardMode::Off,
            thresholds: ThresholdConfig::default(),
            tick_ms: super::daemon::DEFAULT_TICK_MS,
            degraded_threshold: DEFAULT_DEGRADED_THRESHOLD,
            restart_backoff: DEFAULT_BACKOFF_SECS
                .iter()
                .map(|&s| Duration::from_secs(s))
                .collect(),
            max_backoff: DEFAULT_MAX_BACKOFF,
            restart_window: DEFAULT_RESTART_WINDOW,
            handshake_timeout: DEFAULT_HANDSHAKE_TIMEOUT,
            on_event: None,
            persist_event: None,
            settings_revision: None,
            on_status: None,
        }
    }
}

/// 監督器即時狀態快照（供診斷、測試與步驟④狀態接口查詢）。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SupervisorStatus {
    pub running: bool,
    pub synced: bool,
    pub guard_pid: Option<u32>,
    pub effective_mode: GuardMode,
    pub effective_settings_revision: Option<u64>,
    pub revision: u64,
    pub restart_count: u32,
    /// 僅平台不支援或環境／配置本身不可用時設值並停止重試。
    pub disabled_reason: Option<String>,
    /// 連續異常退出後於指數退避重試期間的告警說明（重啟成功即清空）。
    pub degraded_reason: Option<String>,
    pub unacked_events: usize,
    /// guard 最後一次同步或根變更 ACK 回報的有效根數量。
    pub active_roots: usize,
}

enum ControlCmd {
    SetConfig {
        mode: GuardMode,
        thresholds: ThresholdConfig,
        settings_revision: Option<u64>,
        reply: mpsc::Sender<Result<Option<bool>>>,
    },
    ReplaceRoots {
        roots: Vec<RootDescriptor>,
        reply: mpsc::Sender<Result<()>>,
    },
    UpsertRoot {
        root: RootDescriptor,
        reply: mpsc::Sender<Result<()>>,
    },
    RevokeRoot {
        root_id: String,
        reply: mpsc::Sender<Result<()>>,
    },
    Shutdown {
        reply: mpsc::Sender<()>,
    },
}

/// 後端主程序持有的記憶體保護監督器句柄；可安全包進 `Arc` 跨執行緒共用，離開作用域時自動收斂 guard。
pub struct GuardSupervisor {
    tx: Mutex<Option<mpsc::Sender<ControlCmd>>>,
    status: Arc<Mutex<SupervisorStatus>>,
    on_event: Arc<Mutex<Option<EventCallback>>>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl GuardSupervisor {
    /// 建立監督器；若平台合格且 `config.mode != GuardMode::Off`，立即於背景啟動並同步 guard。
    /// 預設模式為 `Off` 時不啟動任何 guard 子程序。
    pub fn start(mut config: SupervisorConfig) -> Self {
        let on_event = Arc::new(Mutex::new(config.on_event.take()));
        let initial_status = if !crate::system::memory_guard_supported() {
            SupervisorStatus {
                effective_mode: GuardMode::Off,
                disabled_reason: Some("当前平台暂不支持内存保护".into()),
                ..SupervisorStatus::default()
            }
        } else {
            SupervisorStatus {
                effective_mode: GuardMode::Off,
                ..SupervisorStatus::default()
            }
        };
        let status = Arc::new(Mutex::new(initial_status));

        #[cfg(not(target_os = "linux"))]
        {
            let _ = config;
            return Self {
                tx: Mutex::new(None),
                status,
                on_event,
                worker: Mutex::new(None),
            };
        }

        #[cfg(target_os = "linux")]
        {
            let (tx, rx) = mpsc::channel();
            let status_clone = Arc::clone(&status);
            let on_event_clone = Arc::clone(&on_event);
            let worker = thread::Builder::new()
                .name("memory-guard-supervisor".into())
                .spawn(move || supervisor_loop(config, rx, status_clone, on_event_clone))
                .ok();
            Self {
                tx: Mutex::new(Some(tx)),
                status,
                on_event,
                worker: Mutex::new(worker),
            }
        }
    }

    /// 動態替換觀察回呼；落盤走 SupervisorConfig::persist_event。
    pub fn set_event_callback(&self, cb: Option<EventCallback>) {
        if let Ok(mut slot) = self.on_event.lock() {
            *slot = cb;
        }
    }

    /// 讀取目前監督器與守護程序狀態快照。
    pub fn status(&self) -> SupervisorStatus {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
    }

    fn send_cmd(&self, cmd: ControlCmd) -> Result<()> {
        let guard = self
            .tx
            .lock()
            .map_err(|_| anyhow!("内存保护监督通道状态异常"))?;
        let Some(tx) = guard.as_ref() else {
            bail!("当前平台暂不支持内存保护或监督器已停止");
        };
        tx.send(cmd).map_err(|_| anyhow!("内存保护监督线程已停止"))
    }

    /// 阻塞等待配置確認；非同步呼叫者需使用 spawn_blocking。
    pub fn set_config(&self, mode: GuardMode, thresholds: ThresholdConfig) -> Result<Option<bool>> {
        self.configure(mode, thresholds, None)
    }

    pub fn set_config_revision(
        &self,
        mode: GuardMode,
        thresholds: ThresholdConfig,
        revision: u64,
    ) -> Result<Option<bool>> {
        self.configure(mode, thresholds, Some(revision))
    }

    fn configure(
        &self,
        mode: GuardMode,
        thresholds: ThresholdConfig,
        settings_revision: Option<u64>,
    ) -> Result<Option<bool>> {
        let (reply, result) = mpsc::channel();
        self.send_cmd(ControlCmd::SetConfig {
            mode,
            thresholds,
            settings_revision,
            reply,
        })?;
        result
            .recv_timeout(Duration::from_secs(25))
            .map_err(|_| anyhow!("等待内存保护配置确认超时"))?
    }

    /// 全量替換並同步所有已核驗根清單（後端啟動接回完成或重同步時呼叫）。
    /// 注意：最多可能阻塞 25 秒，非同步處理函式請經 `tokio::task::spawn_blocking` 呼叫。
    pub fn replace_roots(&self, roots: Vec<RootDescriptor>) -> Result<()> {
        let has_tx = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        if !has_tx {
            return Ok(());
        }
        let (reply_tx, reply_rx) = mpsc::channel();
        self.send_cmd(ControlCmd::ReplaceRoots {
            roots,
            reply: reply_tx,
        })?;
        reply_rx
            .recv_timeout(Duration::from_secs(25))
            .map_err(|_| anyhow!("等待根清单全量同步确认超时"))?
    }

    /// 新增或更新一個已核驗的根程序（會話啟動或接回時呼叫）。
    /// 注意：最多可能阻塞 25 秒，非同步處理函式請經 `tokio::task::spawn_blocking` 呼叫。
    pub fn upsert_root(&self, root: RootDescriptor) -> Result<()> {
        let has_tx = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        if !has_tx {
            return Ok(());
        }
        let (reply_tx, reply_rx) = mpsc::channel();
        self.send_cmd(ControlCmd::UpsertRoot {
            root,
            reply: reply_tx,
        })?;
        reply_rx
            .recv_timeout(Duration::from_secs(25))
            .map_err(|_| anyhow!("等待根清单同步确认超时"))?
    }

    /// 撤銷一個根程序（會話結束或換代時呼叫）。
    /// 注意：最多可能阻塞 25 秒，非同步處理函式請經 `tokio::task::spawn_blocking` 呼叫。
    pub fn revoke_root(&self, root_id: impl Into<String>) -> Result<()> {
        let has_tx = self.tx.lock().map(|g| g.is_some()).unwrap_or(false);
        if !has_tx {
            return Ok(());
        }
        let (reply_tx, reply_rx) = mpsc::channel();
        self.send_cmd(ControlCmd::RevokeRoot {
            root_id: root_id.into(),
            reply: reply_tx,
        })?;
        reply_rx
            .recv_timeout(Duration::from_secs(25))
            .map_err(|_| anyhow!("等待根撤销确认超时"))?
    }

    /// 優雅停止 guard 子程序並等待監督執行緒結束（絕不觸碰任何 holder 或會話程序）。
    pub fn shutdown(&self) {
        let tx = self.tx.lock().ok().and_then(|mut g| g.take());
        if let Some(tx) = tx {
            let (reply_tx, reply_rx) = mpsc::channel();
            if tx.send(ControlCmd::Shutdown { reply: reply_tx }).is_ok() {
                let _ = reply_rx.recv_timeout(SHUTDOWN_WAIT + Duration::from_secs(2));
            }
        }
        let worker = self.worker.lock().ok().and_then(|mut g| g.take());
        if let Some(worker) = worker {
            let _ = worker.join();
        }
    }
}

impl Drop for GuardSupervisor {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(target_os = "linux")]
struct LiveGuard {
    child: Child,
    channel: UnixStream,
    started_at: Instant,
}

#[cfg(target_os = "linux")]
enum SpawnFailure {
    /// 確定性的環境或設定錯誤（如執行檔不存在、無執行權限）：停用並記下原因。
    Environment(String),
    /// 執行期瞬時失敗或異常退出（如 OOM、ENOMEM、搶鎖、握手逾時）：指數退避持續重試。
    Transient(String),
}

#[cfg(target_os = "linux")]
struct SupervisorRuntime {
    config: SupervisorConfig,
    status: Arc<Mutex<SupervisorStatus>>,
    on_event: Arc<Mutex<Option<EventCallback>>>,
    desired_mode: GuardMode,
    desired_thresholds: ThresholdConfig,
    desired_settings_revision: Option<u64>,
    acknowledged: Option<(GuardMode, Option<u64>)>,
    roots: HashMap<String, RootDescriptor>,
    reported_active_roots: usize,
    revision: u64,
    live: Option<LiveGuard>,
    consecutive_failures: u32,
    next_retry_at: Option<Instant>,
    disabled_reason: Option<String>,
    degraded_reason: Option<String>,
    stopping: bool,
    pending_events: VecDeque<(EventRecord, bool)>,
    ephemeral_event: Option<(EventRecord, bool)>,
    retry_events_at: Option<Instant>,
    event_storage_failed: bool,
}

#[cfg(target_os = "linux")]
impl SupervisorRuntime {
    fn new(
        config: SupervisorConfig,
        status: Arc<Mutex<SupervisorStatus>>,
        on_event: Arc<Mutex<Option<EventCallback>>>,
    ) -> Self {
        let desired_mode = config.mode;
        let desired_thresholds = config.thresholds;
        let desired_settings_revision = config.settings_revision;
        Self {
            config,
            status,
            on_event,
            desired_mode,
            desired_thresholds,
            desired_settings_revision,
            acknowledged: None,
            roots: HashMap::new(),
            reported_active_roots: 0,
            revision: 0,
            live: None,
            consecutive_failures: 0,
            next_retry_at: None,
            disabled_reason: None,
            degraded_reason: None,
            stopping: false,
            pending_events: VecDeque::new(),
            ephemeral_event: None,
            retry_events_at: None,
            event_storage_failed: false,
        }
    }

    fn update_status(&self, synced: bool, unacked: Option<usize>) {
        let changed = if let Ok(mut s) = self.status.lock() {
            let before = s.clone();
            s.running = self.live.is_some();
            s.synced = synced && s.running;
            s.guard_pid = self.live.as_ref().map(|g| g.child.id());
            let (mode, revision) = self.acknowledged.unwrap_or_default();
            s.effective_mode = mode;
            s.effective_settings_revision = revision;
            s.revision = self.revision;
            s.restart_count = self.consecutive_failures;
            s.disabled_reason = self.disabled_reason.clone();
            s.degraded_reason = if self.event_storage_failed && self.desired_mode != GuardMode::Off
            {
                Some(EVENT_STORAGE_DEGRADED.into())
            } else {
                self.degraded_reason.clone()
            };
            s.active_roots = if self.live.is_some() {
                self.reported_active_roots
            } else {
                0
            };
            if let Some(u) = unacked {
                s.unacked_events = u;
            }
            before.synced != s.synced
                || before.effective_mode != s.effective_mode
                || before.effective_settings_revision != s.effective_settings_revision
                || before.disabled_reason != s.disabled_reason
                || before.degraded_reason != s.degraded_reason
        } else {
            false
        };
        if changed {
            if let Some(notify) = &self.config.on_status {
                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| notify())).is_err() {
                    crate::log_warn!("内存保护状态回调异常");
                }
            }
        }
    }

    fn accept_event(&mut self, record: EventRecord, replay: bool) {
        if self
            .pending_events
            .iter()
            .any(|(event, _)| event.event_id == record.event_id)
        {
            return;
        }
        // 等待控制 ACK 時只收集事件，SQLite 忙碌不能佔用握手或配置確認的期限。
        if record.stage == super::protocol::EventStage::StorageUnavailable {
            self.ephemeral_event = Some((record, replay));
        } else if self.pending_events.len() < super::store::MAX_UNACKED_EVENTS {
            self.pending_events.push_back((record, replay));
        }
        self.retry_events_at.get_or_insert_with(Instant::now);
    }

    fn persist(&self, record: &EventRecord, replay: bool) -> bool {
        let Some(persist) = &self.config.persist_event else {
            return false;
        };
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| persist(record, replay))) {
            Ok(Ok(())) => true,
            Ok(Err(err)) => {
                crate::log_warn!("无法保存内存保护事件，将重试：{err:#}");
                false
            }
            Err(_) => {
                crate::log_warn!("内存保护事件保存回调异常，将重试");
                false
            }
        }
    }

    fn ack_event(&self, channel: &mut UnixStream, record: EventRecord) -> Result<()> {
        let event_id = record.event_id.clone();
        let cb = self.on_event.lock().ok().and_then(|slot| slot.clone());
        if let Some(cb) = cb {
            if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| cb(record))).is_err() {
                crate::log_warn!("内存保护事件观察回调异常");
            }
        }
        write_frame(channel, &HostMessage::EventAck { event_id })?;
        Ok(())
    }

    fn retry_event(&mut self, channel: &mut UnixStream, now: Instant) -> Result<()> {
        if self.retry_events_at.is_none_or(|at| now < at) {
            return Ok(());
        }
        let Some((record, replay)) = self
            .pending_events
            .front()
            .or(self.ephemeral_event.as_ref())
        else {
            self.retry_events_at = None;
            return Ok(());
        };
        if !self.persist(record, *replay) {
            self.event_storage_failed = true;
            self.retry_events_at = Some(Instant::now() + EVENT_RETRY);
            return Ok(());
        }
        self.event_storage_failed = false;
        let (record, _) = self
            .pending_events
            .pop_front()
            .or_else(|| self.ephemeral_event.take())
            .unwrap();
        if self.pending_events.is_empty() && self.ephemeral_event.is_none() {
            self.retry_events_at = None;
        }
        self.ack_event(channel, record)
    }

    fn ensure_started_if_needed(&mut self) {
        if self.stopping
            || self.desired_mode == GuardMode::Off
            || self.live.is_some()
            || self.disabled_reason.is_some()
        {
            return;
        }
        if let Some(retry_at) = self.next_retry_at {
            if Instant::now() < retry_at {
                return;
            }
        }
        match self.spawn_and_sync() {
            Ok(live) => {
                self.live = Some(live);
                self.next_retry_at = None;
                self.degraded_reason = None;
                self.update_status(true, None);
            }
            Err(SpawnFailure::Environment(reason)) => {
                crate::log_warn!("内存保护环境或配置异常，已停用守护程序：{reason}");
                self.disabled_reason = Some(reason);
                self.next_retry_at = None;
                self.update_status(false, None);
            }
            Err(SpawnFailure::Transient(reason)) => {
                crate::log_warn!("启动内存保护守护程序失败：{reason}");
                self.record_crash(reason);
            }
        }
    }

    fn spawn_and_sync(&mut self) -> std::result::Result<LiveGuard, SpawnFailure> {
        // 新通道會重播 guard 已持久化的未確認事件；不讓舊通道的待辦跨實例混用。
        self.pending_events.clear();
        self.ephemeral_event = None;
        self.retry_events_at = None;
        self.event_storage_failed = false;
        let (parent_sock, child_sock) = UnixStream::pair()
            .map_err(|err| SpawnFailure::Transient(format!("创建通道失败：{err}")))?;
        let _ = parent_sock.set_read_timeout(Some(Duration::from_millis(500)));
        let _ = parent_sock.set_write_timeout(Some(Duration::from_secs(2)));
        let child_fd: RawFd = child_sock.as_raw_fd();
        let parent_pid = std::process::id();

        // 先建立 stderr 轉記執行緒再 spawn guard；建立失敗時直接繼承後端 stderr，絕不讓管線提前關閉導致 EPIPE。
        let stderr_tx = prepare_stderr_forwarder();
        let stderr_stdio = if stderr_tx.is_some() {
            Stdio::piped()
        } else {
            Stdio::inherit()
        };

        let mut cmd = Command::new(&self.config.program);
        cmd.arg("--data-dir")
            .arg(&self.config.data_dir)
            .arg("guard")
            .arg("--control-fd")
            .arg(child_fd.to_string())
            .arg("--parent-pid")
            .arg(parent_pid.to_string())
            .arg("--tick-ms")
            .arg(self.config.tick_ms.to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            // 有界轉記至後端日誌；若轉記執行緒建立失敗則直接繼承 stderr。
            .stderr(stderr_stdio)
            .env_clear();

        // 僅透傳最小必要非憑據環境變數。
        for key in ["PATH", "TZ", "LANG", "LC_ALL", "RUST_LOG"] {
            if let Ok(val) = std::env::var(key) {
                cmd.env(key, val);
            }
        }
        #[cfg(feature = "memory-guard-drill")]
        for key in [
            "TAP_CODE_MEMORY_GUARD_DRILL_CGROUP",
            "TAP_CODE_MEMORY_GUARD_DRILL_SAMPLE_LOG",
        ] {
            if let Ok(val) = std::env::var(key) {
                cmd.env(key, val);
            }
        }

        // SAFETY: 僅於 fork 後 exec 前對子端控制通道 FD 清除 FD_CLOEXEC，不觸碰其他描述元或分配記憶體。
        unsafe {
            cmd.pre_exec(move || {
                let rc = libc::fcntl(child_fd, libc::F_SETFD, 0);
                if rc == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }

        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(err) => {
                return match err.kind() {
                    io::ErrorKind::NotFound | io::ErrorKind::PermissionDenied => {
                        Err(SpawnFailure::Environment(format!(
                            "无法执行内存保护守护程序（{}）：{err}",
                            self.config.program.display()
                        )))
                    }
                    _ => Err(SpawnFailure::Transient(format!("拉起守护程序失败：{err}"))),
                };
            }
        };
        // 父程序立刻關閉子端描述元，確保對端生命期僅屬 guard 子程序。
        drop(child_sock);
        // 把已開啟的 stderr 交給就緒的轉記執行緒。
        if let (Some(tx), Some(stderr)) = (stderr_tx, child.stderr.take()) {
            let _ = tx.send(stderr);
        }

        let mut parent = parent_sock;
        let boot_id = super::current_boot_id().unwrap_or_default();
        if let Err(err) = write_frame(
            &mut parent,
            &HostMessage::Hello {
                version: PROTOCOL_VERSION,
                host_pid: parent_pid,
                boot_id,
            },
        ) {
            terminate_child_only(&mut child);
            return Err(SpawnFailure::Transient(format!("发送握手消息失败：{err}")));
        }

        // 等待 Ready；期間可能先收到重啟前未確認事件的補送或搶鎖錯誤訊息。
        let handshake_deadline = Instant::now() + self.config.handshake_timeout;
        let mut ready_seen = false;
        while Instant::now() < handshake_deadline {
            match read_frame::<_, GuardMessage>(&mut parent) {
                FrameRead::Message(GuardMessage::Ready { version, .. }) => {
                    if version != PROTOCOL_VERSION {
                        terminate_child_only(&mut child);
                        return Err(SpawnFailure::Environment(format!(
                            "守护程序协议版本不匹配：{version}"
                        )));
                    }
                    ready_seen = true;
                    break;
                }
                FrameRead::Message(GuardMessage::Event { record }) => {
                    self.accept_event(record, true);
                }
                FrameRead::Message(GuardMessage::Error { code, message }) => {
                    terminate_child_only(&mut child);
                    return Err(SpawnFailure::Transient(format!(
                        "守护程序启动拒绝（{code}）：{message}"
                    )));
                }
                FrameRead::Message(_) | FrameRead::WouldBlock => continue,
                FrameRead::Eof => {
                    let status = child.wait().ok();
                    return Err(SpawnFailure::Transient(format!(
                        "守护程序握手前已退出：{status:?}"
                    )));
                }
                FrameRead::Error(err) => {
                    terminate_child_only(&mut child);
                    return Err(SpawnFailure::Transient(format!(
                        "读取守护程序握手失败：{err}"
                    )));
                }
            }
        }
        if !ready_seen {
            terminate_child_only(&mut child);
            return Err(SpawnFailure::Transient("等待守护程序握手超时".into()));
        }

        let mut live = LiveGuard {
            child,
            channel: parent,
            started_at: Instant::now(),
        };
        if let Err(err) = self.send_full_sync(&mut live, true) {
            terminate_child_only(&mut live.child);
            return Err(SpawnFailure::Transient(err.to_string()));
        }
        Ok(live)
    }

    /// 以 `SyncBegin` → 動態切批 `SyncRootsChunk` → `SyncEnd` 執行分段全量同步，
    /// 確保攜帶步驟②完整證據的 256 筆根清單永遠不會超出單框上限。
    fn send_full_sync(&mut self, live: &mut LiveGuard, replay: bool) -> Result<()> {
        self.revision = self.revision.saturating_add(1).max(1);
        let revision = self.revision;
        let mut roots: Vec<RootDescriptor> = self.roots.values().cloned().collect();
        if roots.len() > MAX_SYNC_ROOTS {
            crate::log_warn!(
                "内存保护根清单数量（{}）超过上限 {MAX_SYNC_ROOTS}，已截断至上限以继续同步",
                roots.len()
            );
            roots.sort_by(|a, b| a.root_id.cmp(&b.root_id));
            roots.truncate(MAX_SYNC_ROOTS);
        }

        // 先驗證單筆尺寸並動態切批（每批目標不超過 SYNC_CHUNK_TARGET_BYTES，嚴格低於 MAX_FRAME_BYTES）。
        let mut sanitized = Vec::with_capacity(roots.len());
        for mut root in roots {
            let mut size = serde_json::to_vec(&root)
                .map(|v| v.len())
                .unwrap_or(usize::MAX);
            if size > MAX_FRAME_BYTES / 2 {
                crate::log_warn!(
                    "内存保护根 {} 附带证据过大（{size} 字节），已裁剪附加负载后同步",
                    root.root_id
                );
                root.payload = None;
                size = serde_json::to_vec(&root)
                    .map(|v| v.len())
                    .unwrap_or(usize::MAX);
            }
            if size <= MAX_FRAME_BYTES / 2 {
                sanitized.push((root, size));
            }
        }

        write_frame(
            &mut live.channel,
            &HostMessage::SyncBegin {
                revision,
                mode: self.desired_mode,
                thresholds: self.desired_thresholds,
                total_roots: sanitized.len(),
            },
        )?;

        let mut chunk = Vec::new();
        let mut chunk_bytes = 0usize;
        for (root, item_size) in sanitized {
            if !chunk.is_empty() && chunk_bytes.saturating_add(item_size) > SYNC_CHUNK_TARGET_BYTES
            {
                write_frame(
                    &mut live.channel,
                    &HostMessage::SyncRootsChunk {
                        revision,
                        roots: std::mem::take(&mut chunk),
                    },
                )?;
                chunk_bytes = 0;
            }
            chunk_bytes = chunk_bytes.saturating_add(item_size);
            chunk.push(root);
        }
        if !chunk.is_empty() {
            write_frame(
                &mut live.channel,
                &HostMessage::SyncRootsChunk {
                    revision,
                    roots: chunk,
                },
            )?;
        }

        write_frame(&mut live.channel, &HostMessage::SyncEnd { revision })?;

        let deadline = Instant::now() + self.config.handshake_timeout;
        while Instant::now() < deadline {
            match read_frame::<_, GuardMessage>(&mut live.channel) {
                FrameRead::Message(GuardMessage::SyncAck {
                    revision: ack_rev,
                    effective_mode,
                    active_roots,
                }) if ack_rev == revision => {
                    self.acknowledged = Some((effective_mode, self.desired_settings_revision));
                    self.reported_active_roots = active_roots;
                    return Ok(());
                }
                FrameRead::Message(GuardMessage::Event { record }) => {
                    self.accept_event(record, replay);
                }
                FrameRead::Message(GuardMessage::Error { code, message }) => {
                    bail!("全量同步失败（{code}）：{message}");
                }
                FrameRead::Message(_) | FrameRead::WouldBlock => continue,
                FrameRead::Eof => bail!("全量同步期间守护程序通道关闭"),
                FrameRead::Error(err) => bail!("读取全量同步确认失败：{err}"),
            }
        }
        bail!("等待守护程序全量同步确认超时")
    }

    fn handle_cmd(&mut self, cmd: ControlCmd) {
        match cmd {
            ControlCmd::SetConfig {
                mode,
                thresholds,
                settings_revision,
                reply,
            } => {
                let parsed: super::policy::Thresholds = thresholds.into();
                if let Err(msg) = parsed.validate() {
                    let _ = reply.send(Err(anyhow!("{msg}")));
                    return;
                }
                self.desired_mode = mode;
                self.desired_thresholds = thresholds;
                self.desired_settings_revision = settings_revision;
                if mode != GuardMode::Off {
                    // N5：使用者明確重新開啟時清掉先前環境錯誤，再嘗試一次。
                    self.disabled_reason = None;
                    self.consecutive_failures = 0;
                    self.next_retry_at = None;
                    self.degraded_reason = None;
                }

                if self.live.is_none() {
                    if mode != GuardMode::Off {
                        self.ensure_started_if_needed();
                        if let Some(reason) = &self.disabled_reason {
                            let _ = reply.send(Err(anyhow!("{reason}")));
                            return;
                        }
                    } else {
                        self.acknowledged = Some((GuardMode::Off, settings_revision));
                        self.update_status(false, None);
                    }
                    let _ = reply.send(Ok(Some(false)));
                    return;
                }

                self.revision = self.revision.saturating_add(1);
                let revision = self.revision;
                let res = self.send_and_wait_config_ack(revision, mode, thresholds, ACK_TIMEOUT);
                if mode == GuardMode::Off {
                    // 已透過 SetConfig(Off) 取消待升級訊號後，優雅停止 guard 以免未啟用時常駐。
                    self.stop_live_gracefully();
                } else if res.is_err() {
                    self.handle_live_failure("发送配置更新失败");
                } else {
                    self.update_status(true, None);
                }
                let _ = reply.send(res);
            }
            ControlCmd::ReplaceRoots { roots, reply } => {
                self.roots.clear();
                for root in roots {
                    self.roots.insert(root.root_id.clone(), root);
                }
                let Some(mut live) = self.live.take() else {
                    let _ = reply.send(Ok(()));
                    return;
                };
                let res = self.send_full_sync(&mut live, false);
                self.live = Some(live);
                if res.is_err() {
                    self.handle_live_failure("发送根清单全量同步失败");
                } else {
                    self.update_status(true, None);
                }
                let _ = reply.send(res);
            }
            ControlCmd::UpsertRoot { root, reply } => {
                self.roots.insert(root.root_id.clone(), root.clone());
                if self.live.is_none() {
                    let _ = reply.send(Ok(()));
                    return;
                }
                self.revision = self.revision.saturating_add(1);
                let revision = self.revision;
                let res = self
                    .send_and_wait_root_ack(HostMessage::UpsertRoot { revision, root }, revision);
                if res.is_err() {
                    self.handle_live_failure("发送根清单新增失败");
                } else {
                    self.update_status(true, None);
                }
                let _ = reply.send(res);
            }
            ControlCmd::RevokeRoot { root_id, reply } => {
                self.roots.remove(&root_id);
                if self.live.is_none() {
                    let _ = reply.send(Ok(()));
                    return;
                }
                self.revision = self.revision.saturating_add(1);
                let revision = self.revision;
                let res = self.send_and_wait_root_ack(
                    HostMessage::RevokeRoot { revision, root_id },
                    revision,
                );
                if res.is_err() {
                    self.handle_live_failure("发送根清单撤销失败");
                } else {
                    self.update_status(true, None);
                }
                let _ = reply.send(res);
            }
            ControlCmd::Shutdown { reply } => {
                self.stopping = true;
                self.stop_live_gracefully();
                let _ = reply.send(());
            }
        }
    }

    fn send_and_wait_config_ack(
        &mut self,
        revision: u64,
        mode: GuardMode,
        thresholds: ThresholdConfig,
        timeout: Duration,
    ) -> Result<Option<bool>> {
        let Some(mut live) = self.live.take() else {
            return Ok(None);
        };
        let send_res = write_frame(
            &mut live.channel,
            &HostMessage::SetConfig {
                revision,
                mode,
                thresholds,
            },
        );
        if let Err(err) = send_res {
            self.live = Some(live);
            return Err(anyhow!("发送配置失败：{err}"));
        }
        let started = Instant::now();
        let mut deadline = started + timeout;
        let hard_deadline = started + MAX_ACTION_ACK_WAIT;
        let mut out = Err(anyhow!("等待配置确认超时"));
        while Instant::now() < deadline {
            match read_frame::<_, GuardMessage>(&mut live.channel) {
                FrameRead::Message(GuardMessage::ConfigAck {
                    revision: ack_rev,
                    cancelled_pending_kill,
                    effective_mode,
                }) if ack_rev == revision => {
                    self.acknowledged = Some((effective_mode, self.desired_settings_revision));
                    out = Ok(Some(cancelled_pending_kill));
                    break;
                }
                FrameRead::Message(GuardMessage::Event { record }) => {
                    self.accept_event(record, false);
                }
                FrameRead::Message(GuardMessage::Heartbeat {
                    in_action: true, ..
                }) => {
                    // 動作進行中收到心跳時延長等待期限，不誤殺正在處理中的 guard。
                    deadline = (Instant::now() + Duration::from_secs(5)).min(hard_deadline);
                }
                FrameRead::Message(GuardMessage::Error { code, message }) => {
                    if code == "revision_gap" {
                        out = self.send_full_sync(&mut live, false).map(|()| Some(false));
                        break;
                    }
                    out = Err(anyhow!("守护程序拒绝配置（{code}）：{message}"));
                    break;
                }
                FrameRead::Message(_) | FrameRead::WouldBlock => continue,
                FrameRead::Eof => {
                    out = Err(anyhow!("等待配置确认时通道关闭"));
                    break;
                }
                FrameRead::Error(err) => {
                    out = Err(anyhow!("读取配置确认失败：{err}"));
                    break;
                }
            }
        }
        self.live = Some(live);
        out
    }

    fn send_and_wait_root_ack(&mut self, msg: HostMessage, revision: u64) -> Result<()> {
        let Some(mut live) = self.live.take() else {
            return Ok(());
        };
        if let Err(err) = write_frame(&mut live.channel, &msg) {
            self.live = Some(live);
            return Err(anyhow!("发送根变更失败：{err}"));
        }
        let started = Instant::now();
        let mut deadline = started + ACK_TIMEOUT;
        let hard_deadline = started + MAX_ACTION_ACK_WAIT;
        let mut out = Err(anyhow!("等待根变更确认超时"));
        while Instant::now() < deadline {
            match read_frame::<_, GuardMessage>(&mut live.channel) {
                FrameRead::Message(GuardMessage::RootAck {
                    revision: ack_rev,
                    active_roots,
                }) if ack_rev == revision => {
                    self.reported_active_roots = active_roots;
                    out = Ok(());
                    break;
                }
                FrameRead::Message(GuardMessage::Event { record }) => {
                    self.accept_event(record, false);
                }
                FrameRead::Message(GuardMessage::Heartbeat {
                    in_action: true, ..
                }) => {
                    // 動作進行中收到心跳時延長等待期限。
                    deadline = (Instant::now() + Duration::from_secs(5)).min(hard_deadline);
                }
                FrameRead::Message(GuardMessage::Error { code, message }) => {
                    if code == "revision_gap" {
                        out = self.send_full_sync(&mut live, false);
                        break;
                    }
                    out = Err(anyhow!("守护程序拒绝根变更（{code}）：{message}"));
                    break;
                }
                FrameRead::Message(_) | FrameRead::WouldBlock => continue,
                FrameRead::Eof => {
                    out = Err(anyhow!("等待根变更确认时通道关闭"));
                    break;
                }
                FrameRead::Error(err) => {
                    out = Err(anyhow!("读取根变更确认失败：{err}"));
                    break;
                }
            }
        }
        self.live = Some(live);
        out
    }

    fn poll_live(&mut self) {
        let Some(mut live) = self.live.take() else {
            return;
        };

        // 先檢查子程序是否已意外結束。
        if let Ok(Some(exit)) = live.child.try_wait() {
            self.reset_failures_if_stable(&live);
            drop(live);
            self.record_crash(format!("守护程序异常退出（{exit}）"));
            return;
        }

        if let Err(err) = self.retry_event(&mut live.channel, Instant::now()) {
            terminate_child_only(&mut live.child);
            self.record_crash(format!("回复事件确认失败：{err:#}"));
            return;
        }
        // 以 30ms poll 等待來自 guard 的事件或心跳，避免忙等。
        let mut pfd = libc::pollfd {
            fd: live.channel.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: 對本監督器持有的有效 socket 描述元呼叫 poll。
        let rc = unsafe { libc::poll(&mut pfd, 1, 30) };
        if rc <= 0 {
            self.live = Some(live);
            self.update_status(true, None);
            return;
        }

        let mut broken_reason: Option<String> = None;
        let mut need_resync = false;
        for _ in 0..32 {
            let mut check = libc::pollfd {
                fd: live.channel.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut check, 1, 0) };
            if ready <= 0 {
                break;
            }
            match read_frame::<_, GuardMessage>(&mut live.channel) {
                FrameRead::Message(GuardMessage::Event { record }) => {
                    self.accept_event(record, false);
                }
                FrameRead::Message(GuardMessage::Heartbeat { unacked_events, .. }) => {
                    self.live = Some(live);
                    self.update_status(true, Some(unacked_events));
                    return;
                }
                FrameRead::Message(GuardMessage::Error { code, message }) => {
                    crate::log_warn!("内存保护守护程序报告错误（{code}）：{message}");
                    if code == "revision_gap" {
                        need_resync = true;
                        break;
                    }
                }
                FrameRead::Message(_) => {}
                FrameRead::WouldBlock => break,
                FrameRead::Eof => {
                    broken_reason = Some("守护程序控制通道意外关闭".into());
                    break;
                }
                FrameRead::Error(err) => {
                    broken_reason = Some(format!("守护程序控制通道读取异常：{err}"));
                    break;
                }
            }
        }

        if need_resync {
            if let Err(err) = self.send_full_sync(&mut live, false) {
                broken_reason = Some(format!("漏序重同步失败：{err}"));
            }
        }

        if let Some(reason) = broken_reason {
            self.reset_failures_if_stable(&live);
            terminate_child_only(&mut live.child);
            self.record_crash(reason);
        } else {
            self.live = Some(live);
            self.update_status(true, None);
        }
    }

    /// 任何失敗路徑皆依 guard 已穩定存活的時間歸零連續崩潰計數。
    fn reset_failures_if_stable(&mut self, live: &LiveGuard) {
        if live.started_at.elapsed() >= self.config.restart_window {
            self.consecutive_failures = 0;
        }
    }

    fn handle_live_failure(&mut self, reason: &str) {
        if let Some(mut live) = self.live.take() {
            self.reset_failures_if_stable(&live);
            terminate_child_only(&mut live.child);
        }
        self.record_crash(reason.into());
    }

    /// 執行期崩潰改採指數退避持續重試（上限預設 5 分鐘），絕不永久停用；
    /// 事故期間被核心 OOM 結束後可持續按退避重新拉起。
    fn record_crash(&mut self, reason: String) {
        self.acknowledged = None;
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        let delay = self.backoff_for_attempt(self.consecutive_failures);
        if self.consecutive_failures >= self.config.degraded_threshold.max(1) {
            let msg = format!(
                "内存保护守护程序已连续异常退出 {} 次，将在 {} 毫秒后继续退避重试（最后原因：{reason}）",
                self.consecutive_failures,
                delay.as_millis()
            );
            crate::log_warn!("{msg}");
            self.degraded_reason = Some(msg);
        } else {
            crate::log_warn!(
                "内存保护守护程序异常退出（第 {} 次），将在 {} 毫秒后重启：{reason}",
                self.consecutive_failures,
                delay.as_millis()
            );
        }
        self.next_retry_at = Some(Instant::now() + delay);
        self.update_status(false, None);
    }

    fn backoff_for_attempt(&self, attempt: u32) -> Duration {
        let cap = self.config.max_backoff.max(Duration::from_millis(10));
        if self.config.restart_backoff.is_empty() {
            let exp = 1u64
                .checked_shl(attempt.saturating_sub(1).min(10))
                .unwrap_or(1024);
            return Duration::from_secs(2).saturating_mul(exp as u32).min(cap);
        }
        let idx = (attempt as usize).saturating_sub(1);
        if let Some(&d) = self.config.restart_backoff.get(idx) {
            return d.min(cap);
        }
        let last = *self.config.restart_backoff.last().unwrap();
        let extra_steps = (idx + 1 - self.config.restart_backoff.len()).min(10) as u32;
        last.saturating_mul(1u32.checked_shl(extra_steps).unwrap_or(1024))
            .min(cap)
    }

    fn stop_live_gracefully(&mut self) {
        // 只有已確認的 Off 可以在 guard 停止後保留設定版本。
        self.acknowledged = self
            .acknowledged
            .filter(|(mode, _)| *mode == GuardMode::Off);
        let Some(mut live) = self.live.take() else {
            self.update_status(false, None);
            return;
        };
        let _ = write_frame(&mut live.channel, &HostMessage::Shutdown);
        drop(live.channel);
        let deadline = Instant::now() + SHUTDOWN_WAIT;
        while Instant::now() < deadline {
            if let Ok(Some(_)) = live.child.try_wait() {
                self.update_status(false, None);
                return;
            }
            thread::sleep(Duration::from_millis(20));
        }
        terminate_child_only(&mut live.child);
        self.update_status(false, None);
    }
}

/// 先建立背景 stderr 轉記執行緒再 spawn guard；建立失敗回 `None`，呼叫端改用 `Stdio::inherit()`。
#[cfg(target_os = "linux")]
fn prepare_stderr_forwarder() -> Option<mpsc::SyncSender<std::process::ChildStderr>> {
    let (tx, rx) = mpsc::sync_channel::<std::process::ChildStderr>(1);
    match thread::Builder::new()
        .name("memory-guard-stderr".into())
        .spawn(move || {
            let Ok(stderr) = rx.recv() else {
                return;
            };
            forward_stderr_stream(stderr, STDERR_CAPTURE_LIMIT_BYTES, |line| {
                crate::log_warn!("内存保护守护程序：{line}");
            });
        }) {
        Ok(_) => Some(tx),
        Err(err) => {
            crate::log_warn!("无法创建内存保护日志转记线程，守护程序将直接继承标准错误输出：{err}");
            None
        }
    }
}

/// 有界轉記 stderr 串流；超過上限後記一則截斷提醒，並持續讀取丟棄直至 EOF，絕不提前關閉管線導致 EPIPE。
#[cfg(target_os = "linux")]
fn forward_stderr_stream<R: Read>(reader: R, limit_bytes: u64, mut on_line: impl FnMut(String)) {
    let mut reader = BufReader::new(reader);
    let mut buf = Vec::new();
    let mut captured: u64 = 0;
    loop {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) => break,
            Ok(n) => {
                captured = captured.saturating_add(n as u64);
                if buf.len() > STDERR_LINE_LIMIT_BYTES {
                    buf.truncate(STDERR_LINE_LIMIT_BYTES);
                }
                let line = String::from_utf8_lossy(&buf).trim().to_string();
                if !line.is_empty() {
                    on_line(line);
                }
                if captured >= limit_bytes {
                    on_line("标准错误输出已达上限，后续输出将丢弃（不再转记）".into());
                    // 關鍵：持續排空至真正 EOF，保持管線開啟，防止 guard 下次寫日誌觸發 EPIPE panic。
                    let _ = io::copy(&mut reader, &mut io::sink());
                    break;
                }
            }
            Err(_) => break,
        }
    }
}

/// 只在 `try_wait()` 明確回傳 `Ok(None)`（仍在運行）時才向該單一 guard 子程序送訊號。
#[cfg(target_os = "linux")]
fn terminate_child_only(child: &mut Child) {
    if !matches!(child.try_wait(), Ok(None)) {
        return;
    }
    // 僅對本監督器直接啟動且已確認仍在運行的單一 guard 子程序發送 SIGTERM（PID 0、1 不送，見 `system::process`）。
    let _ = crate::system::process::signal(child.id(), crate::system::process::Signal::Terminate);
    let deadline = Instant::now() + Duration::from_secs(1);
    while Instant::now() < deadline {
        if !matches!(child.try_wait(), Ok(None)) {
            return;
        }
        thread::sleep(Duration::from_millis(20));
    }
    if matches!(child.try_wait(), Ok(None)) {
        let _ = child.kill();
        let _ = child.wait();
    }
}

#[cfg(target_os = "linux")]
fn supervisor_loop(
    config: SupervisorConfig,
    rx: mpsc::Receiver<ControlCmd>,
    status: Arc<Mutex<SupervisorStatus>>,
    on_event: Arc<Mutex<Option<EventCallback>>>,
) {
    let mut rt = SupervisorRuntime::new(config, status, on_event);
    rt.ensure_started_if_needed();

    while !rt.stopping {
        // 優先排空所有控制命令。
        loop {
            match rx.try_recv() {
                Ok(cmd) => {
                    rt.handle_cmd(cmd);
                    if rt.stopping {
                        return;
                    }
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    rt.stopping = true;
                    rt.stop_live_gracefully();
                    return;
                }
            }
        }

        if rt.live.is_some() {
            rt.poll_live();
        } else {
            rt.ensure_started_if_needed();
            if rt.live.is_none() {
                // 無活動子程序且沒有重試排程（例如預設 Off 或已停用）時永久阻塞於 rx.recv()，不空轉 CPU。
                let received = if let Some(retry_at) = rt.next_retry_at {
                    let wait = retry_at
                        .saturating_duration_since(Instant::now())
                        .min(Duration::from_millis(100));
                    match rx.recv_timeout(wait) {
                        Ok(cmd) => Some(cmd),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => {
                            rt.stopping = true;
                            rt.stop_live_gracefully();
                            return;
                        }
                    }
                } else {
                    match rx.recv() {
                        Ok(cmd) => Some(cmd),
                        Err(mpsc::RecvError) => {
                            rt.stopping = true;
                            rt.stop_live_gracefully();
                            return;
                        }
                    }
                };
                if let Some(cmd) = received {
                    rt.handle_cmd(cmd);
                    if rt.stopping {
                        return;
                    }
                }
            }
        }
    }
}

#[cfg(all(test, target_os = "linux"))]
mod event_ack_tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn event_ack_waits_for_successful_storage_and_keeps_the_same_id_on_retry() {
        let (mut host, mut guard) = UnixStream::pair().unwrap();
        guard
            .set_read_timeout(Some(Duration::from_millis(30)))
            .unwrap();
        let saved = Arc::new(AtomicBool::new(false));
        let persisted = saved.clone();
        let observed = Arc::new(AtomicBool::new(false));
        let ran_observer = observed.clone();
        let on_event: EventCallback = Arc::new(move |_| {
            ran_observer.store(true, Ordering::Release);
            panic!("模拟观察回调异常");
        });
        let mut config = SupervisorConfig::new(PathBuf::new(), PathBuf::new());
        config.persist_event = Some(Arc::new(move |_, replay| {
            assert!(replay, "重试时应保留握手重播的标记");
            anyhow::ensure!(persisted.load(Ordering::Acquire), "模拟 SQLite 写入失败");
            Ok(())
        }));
        let mut runtime = SupervisorRuntime::new(
            config,
            Arc::new(Mutex::new(SupervisorStatus::default())),
            Arc::new(Mutex::new(Some(on_event))),
        );
        let record: EventRecord = serde_json::from_value(serde_json::json!({
            "eventId":"stable-event", "incidentId":"fixture", "stage":"notifyOnly", "bootId":"fixture",
            "atBoottimeMs":1, "atUnixMs":100, "totalBytes":100, "availableBytes":2, "lowWatermarkBytes":4,
        })).unwrap();
        runtime.accept_event(record, true);
        runtime.retry_event(&mut host, Instant::now()).unwrap();
        assert_eq!(runtime.pending_events.len(), 1);
        assert!(!observed.load(Ordering::Acquire));
        assert!(matches!(
            read_frame::<_, HostMessage>(&mut guard),
            FrameRead::WouldBlock
        ));
        saved.store(true, Ordering::Release);
        runtime
            .retry_event(&mut host, Instant::now() + EVENT_RETRY)
            .unwrap();
        assert!(runtime.pending_events.is_empty());
        assert!(observed.load(Ordering::Acquire));
        assert!(
            matches!(read_frame::<_, HostMessage>(&mut guard), FrameRead::Message(HostMessage::EventAck { event_id }) if event_id == "stable-event")
        );
    }

    #[test]
    fn real_ack_frames_advance_only_the_matching_settings_version() {
        let mut config = SupervisorConfig::new(PathBuf::new(), PathBuf::new());
        config.settings_revision = Some(7);
        config.mode = GuardMode::Notify;
        let (updated, mut updates) = tokio::sync::watch::channel(());
        config.on_status = Some(Arc::new(move || {
            updated.send_replace(());
        }));
        let status = Arc::new(Mutex::new(SupervisorStatus::default()));
        let mut runtime =
            SupervisorRuntime::new(config, status.clone(), Arc::new(Mutex::new(None)));
        let (channel, mut peer) = UnixStream::pair().unwrap();
        channel
            .set_read_timeout(Some(Duration::from_millis(100)))
            .unwrap();
        let mut live = LiveGuard {
            child: Command::new("/bin/true").spawn().unwrap(),
            channel,
            started_at: Instant::now(),
        };
        // 測試子程序不承載通道；先收屍，後續任何斷言失敗都不會留下程序。
        live.child.wait().unwrap();
        write_frame(
            &mut peer,
            &GuardMessage::SyncAck {
                revision: 1,
                effective_mode: GuardMode::Notify,
                active_roots: 2,
            },
        )
        .unwrap();
        runtime.send_full_sync(&mut live, true).unwrap();
        runtime.live = Some(live);
        runtime.update_status(true, None);
        assert!(updates.has_changed().unwrap());
        updates.borrow_and_update();
        assert_eq!(status.lock().unwrap().effective_settings_revision, Some(7));
        assert_eq!(status.lock().unwrap().active_roots, 2);

        runtime.desired_settings_revision = Some(8);
        write_frame(
            &mut peer,
            &GuardMessage::ConfigAck {
                revision: 2,
                effective_mode: GuardMode::Notify,
                cancelled_pending_kill: false,
            },
        )
        .unwrap();
        runtime
            .send_and_wait_config_ack(
                2,
                GuardMode::Notify,
                ThresholdConfig::default(),
                Duration::from_secs(1),
            )
            .unwrap();
        runtime.update_status(true, None);
        assert_eq!(status.lock().unwrap().effective_settings_revision, Some(8));

        runtime.desired_settings_revision = Some(9);
        write_frame(
            &mut peer,
            &GuardMessage::ConfigAck {
                revision: 2,
                effective_mode: GuardMode::Off,
                cancelled_pending_kill: false,
            },
        )
        .unwrap();
        let error = runtime
            .send_and_wait_config_ack(
                3,
                GuardMode::Off,
                ThresholdConfig::default(),
                Duration::from_millis(30),
            )
            .unwrap_err();
        assert!(error.to_string().contains("等待配置确认超时"));
        assert_eq!(runtime.acknowledged, Some((GuardMode::Notify, Some(8))));
        runtime.stop_live_gracefully();
        assert_eq!(status.lock().unwrap().effective_settings_revision, None);
        runtime.acknowledged = Some((GuardMode::Off, Some(10)));
        runtime.stop_live_gracefully();
        assert_eq!(status.lock().unwrap().effective_settings_revision, Some(10));
        runtime.record_crash("fixture".into());
        assert_eq!(status.lock().unwrap().effective_settings_revision, None);
    }

    #[test]
    fn a_missing_persist_callback_does_not_ack() {
        let (mut host, mut guard) = UnixStream::pair().unwrap();
        guard
            .set_read_timeout(Some(Duration::from_millis(30)))
            .unwrap();
        let config = SupervisorConfig::new(PathBuf::new(), PathBuf::new());
        let mut runtime = SupervisorRuntime::new(
            config,
            Arc::new(Mutex::new(SupervisorStatus::default())),
            Arc::new(Mutex::new(None)),
        );
        let record = serde_json::from_value(serde_json::json!({
            "eventId":"no-callback", "incidentId":"fixture", "stage":"notifyOnly", "bootId":"fixture",
            "atBoottimeMs":1, "atUnixMs":100, "totalBytes":100, "availableBytes":2, "lowWatermarkBytes":4,
        })).unwrap();
        runtime.accept_event(record, false);
        runtime.retry_event(&mut host, Instant::now()).unwrap();
        assert!(runtime.event_storage_failed);
        assert!(matches!(
            read_frame::<_, HostMessage>(&mut guard),
            FrameRead::WouldBlock
        ));
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn n1_stderr_forwarder_drains_after_limit_without_broken_pipe() {
        let (mut writer, reader) = UnixStream::pair().unwrap();
        let captured = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured_clone = Arc::clone(&captured);
        let handle = thread::spawn(move || {
            forward_stderr_stream(reader, 512, move |line| {
                captured_clone.lock().unwrap().push(line);
            });
        });

        // 寫入遠超 512 位元組上限（32 KiB）：若轉記執行緒提早關閉管線，這裡必定觸發 BrokenPipe。
        let line = "memory guard diagnostic log line padding 0123456789abcdef\n";
        for _ in 0..600 {
            writer
                .write_all(line.as_bytes())
                .expect("N1：超过日志上限后写入端绝不应收到 BrokenPipe");
        }
        drop(writer);
        handle.join().unwrap();

        let lines = captured.lock().unwrap();
        assert!(
            lines.len() < 30,
            "超过上限后不应继续无限转记，实际记录 {} 行",
            lines.len()
        );
        assert!(
            lines.iter().any(|l| l.contains("已达上限")),
            "超过上限时应输出一条截断提醒：{lines:?}"
        );
    }

    #[test]
    fn off_mode_never_spawns_guard_process() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = SupervisorConfig::new(
            dir.path().to_path_buf(),
            dir.path().join("non-existent-binary-must-not-run"),
        );
        // 預設 mode 為 Off：即使執行檔不存在也不啟動 guard、不報環境錯誤。
        assert_eq!(cfg.mode, GuardMode::Off);
        let sup = GuardSupervisor::start(cfg);
        thread::sleep(Duration::from_millis(80));
        let st = sup.status();
        assert!(!st.running);
        assert!(st.guard_pid.is_none());
        assert!(st.disabled_reason.is_none());
        sup.shutdown();
    }
}
