//! 記憶體保護守護程序（`tap-code-server guard`）的監測迴圈與步驟②解耦介面。
//!
//! - 以 [`TargetBackend`] trait 抽象「登記根、帶預算選對象、分階段結束」，步驟③不依賴步驟②具體實作；
//!   測試可注入假實作或受控小程序，整合時由步驟②的 `targets.rs` 實作接入。
//! - 每秒取一次樣本交給 [`MemoryGuardPolicy`]；達標時才掃描候選；同步未完成、通道中斷、漏序、設定關閉、
//!   收到 `Shutdown`、父程序退出或重讀樣本／水位不可用時立即停止發送任何訊號（包含待升級的 SIGKILL）。
//! - 同步完成且控制通道仍連線時，後端僅回應緩慢不阻斷
//!   guard 繼續動作（機器高壓抖動時後端本身可能卡住，送訊號前仍重驗身分與最新水位）；通道中斷才停止。
//! - 預設不呼叫 `mlockall`、不設即時排程、不調整 nice 或 OOMScoreAdjust，不開 SQLite，不連網。

use super::{
    policy::{Decision, MemoryGuardPolicy, Sample, Thresholds, TriggerPath},
    protocol::{
        read_frame, sanitize_process_name, write_frame, EventRecord, EventStage, FrameRead,
        GuardMessage, GuardMode, GuardRootKind, HostMessage, RootDescriptor, MAX_SYNC_ROOTS,
        PROTOCOL_VERSION,
    },
    store::{
        load_policy_state, save_policy_state, EventLog, EventStoreError, GuardLock, LockError,
        MAX_UNACKED_EVENTS,
    },
    targets,
};
use anyhow::{anyhow, bail, Result};
use std::{
    collections::{HashMap, VecDeque},
    io,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[cfg(unix)]
use std::os::unix::{
    io::{AsRawFd, FromRawFd},
    net::UnixStream,
};

/// 預設單次掃描預算（對齊方案與步驟② `targets.rs`：最多 2048 個程序、最大祖先深度 48）。
pub const DEFAULT_SCAN_MAX_PROCESSES: usize = 2048;
pub const DEFAULT_SCAN_MAX_DEPTH: usize = 48;
/// 預設監測採樣間隔（1 秒）。
pub const DEFAULT_TICK_MS: u64 = 1000;
/// 一次完整自動動作最少須預留的事件槽位數（Intent、TermSent、KillSent、最終結果共 4 筆）。
pub const MIN_ACTION_EVENT_SLOTS: usize = 4;
/// 控制通道寫入逾時，防止後端卡死時無限阻塞守護程序。
const CHANNEL_WRITE_TIMEOUT: Duration = Duration::from_secs(2);
/// 控制通道單次底層讀取逾時（搭配 `read_frame` 內部 5 秒半框期限，容忍高壓抖動）。
const CHANNEL_READ_TIMEOUT: Duration = Duration::from_millis(200);
/// 動作進行中向監督端發送 `in_action: true` 心跳的間隔。
const IN_ACTION_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(1);

/// 掃描候選時的硬性資源預算；超出預算時整次掃描放棄、不執行動作。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ScanBudget {
    pub max_processes: usize,
    pub max_depth: usize,
}

impl Default for ScanBudget {
    fn default() -> Self {
        Self {
            max_processes: DEFAULT_SCAN_MAX_PROCESSES,
            max_depth: DEFAULT_SCAN_MAX_DEPTH,
        }
    }
}

/// 經步驟②驗證選出的單一候選目標摘要（不含命令列參數、環境或憑據）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SelectedTarget {
    pub root_id: String,
    pub session_id: String,
    pub pid: u32,
    pub start_ticks: u64,
    pub process_name: String,
    pub rss_bytes: u64,
}

/// 選對象失敗或放棄原因（與步驟② `targets::NoTarget` 一一對應）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectError {
    NoVerifiedRoot,
    ScanBudgetExceeded,
    IdentityUnavailable,
    UnknownBranch,
    NoEligibleWork,
}

impl SelectError {
    pub fn as_detail(self) -> &'static str {
        match self {
            Self::NoVerifiedRoot => "noVerifiedRoot",
            Self::ScanBudgetExceeded => "scanBudgetExceeded",
            Self::IdentityUnavailable => "identityUnavailable",
            Self::UnknownBranch => "unknownBranch",
            Self::NoEligibleWork => "noEligibleWork",
        }
    }
}

/// 結束目標時的訊號階段。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndSignal {
    Term,
    Kill,
}

/// 結束目標後的最終結果（與步驟② `targets::Outcome` 對齊）。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndOutcome {
    /// 送 TERM 前授權核對未通過（或目標已先退出／身分變化／水位不可用），未送出訊號。
    Skipped,
    /// 送出 SIGTERM 後確認退出。
    ExitedAfterTerm,
    /// 送出 SIGKILL 後確認退出。
    ExitedAfterKill,
    /// 送出 SIGTERM 後等待升級期間被撤權、關閉、根變更、失聯、TermSent 寫檔失敗、水位不可用或壓力緩解，取消 SIGKILL。
    CancelledBeforeKill,
    /// 送出訊號並等待逾時後仍未確認目標退出。
    ExitUnconfirmed,
}

/// 結束流程中供步驟②回呼的授權檢查與階段落盤掛鉤。
pub trait ActionHooks {
    /// 送出 TERM（`for_kill == false`）或升級送出 KILL（`for_kill == true`）前即時核對授權：
    /// 內部會即時排空控制通道並於必要時回報動作心跳，確認同步有效、通道暢通、模式為 Auto、
    /// 目標根未被撤銷、非停機、新鮮樣本與水位有效且壓力尚未解除；升級 KILL 前額外確認
    /// `TermSent` 已成功落盤且未因關閉或根變更取消升級。回傳 `false` 時呼叫端必須立刻中止送訊號。
    fn is_authorized(&mut self, root_id: &str, for_kill: bool) -> bool;

    /// 紀錄訊號已送出（`Term`／`Kill`），立即寫入事件檔並上報通道；
    /// 送出 `Term` 時同步啟動 60 秒冷卻並計入 10 分鐘預算。
    fn on_signal_sent(&mut self, signal: EndSignal);
}

/// 步驟②（`targets.rs`）接入步驟③監測迴圈的邊界介面。
pub trait TargetBackend {
    /// 登記一個由後端核對過身分的根程序（全量同步或增量新增時呼叫）。
    fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError>;

    /// 撤銷一個根程序登記（會話結束或換代時呼叫）。
    fn revoke(&mut self, root_id: &str);

    /// 清空全部根登記（重新全量同步或失聯停權時呼叫）。
    fn clear_roots(&mut self);

    /// 目前已登記且有效的根數量。
    fn active_root_count(&self) -> usize;

    /// 依掃描預算選出單一合格且 RSS 達標的高用量工作程序；超出預算或無合格對象回傳 `Err`。
    fn select(&mut self, budget: ScanBudget) -> Result<SelectedTarget, SelectError>;

    /// 對已選出目標執行分階段結束（TERM → 等待 → 再驗授權 → KILL），不接受任意裸 PID。
    fn end(
        &mut self,
        target: &SelectedTarget,
        hooks: &mut dyn ActionHooks,
    ) -> io::Result<EndOutcome>;
}

/// 步驟③獨立運行時的預設空實作：只維護根清單，不發送任何訊號。
#[derive(Default)]
pub struct NoopTargetBackend {
    roots: HashMap<String, RootDescriptor>,
}

impl TargetBackend for NoopTargetBackend {
    fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
        self.roots.insert(root.root_id.clone(), root);
        Ok(())
    }

    fn revoke(&mut self, root_id: &str) {
        self.roots.remove(root_id);
    }

    fn clear_roots(&mut self) {
        self.roots.clear();
    }

    fn active_root_count(&self) -> usize {
        self.roots.len()
    }

    fn select(&mut self, budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
        if self.roots.len() > budget.max_processes {
            return Err(SelectError::ScanBudgetExceeded);
        }
        if self.roots.is_empty() {
            return Err(SelectError::NoVerifiedRoot);
        }
        Err(SelectError::NoEligibleWork)
    }

    fn end(
        &mut self,
        _target: &SelectedTarget,
        _hooks: &mut dyn ActionHooks,
    ) -> io::Result<EndOutcome> {
        Ok(EndOutcome::Skipped)
    }
}

/// 將步驟②已核驗的 [`targets::Root`] 轉為控制通道傳輸的 [`RootDescriptor`]（`payload` 攜帶完整啟動證據）。
pub fn root_to_descriptor(root: &targets::Root) -> RootDescriptor {
    let kind = match root.kind {
        targets::RootKind::Cli => GuardRootKind::Cli,
        targets::RootKind::Terminal => GuardRootKind::Terminal,
        targets::RootKind::Protected => GuardRootKind::Protected,
    };
    RootDescriptor {
        root_id: root.startup.session_id.clone(),
        session_id: root.startup.session_id.clone(),
        owner_session_id: root.owner_session_id.clone(),
        run_generation: root.startup.run_generation.to_string(),
        boot_id: root.startup.boot_id.to_string(),
        pid: root.startup.identity.pid,
        start_ticks: root.startup.identity.start_ticks,
        kind,
        agent: root.agent.clone(),
        version: root.version.clone(),
        payload: serde_json::to_value(root).ok(),
    }
}

/// 將控制通道收到的 [`RootDescriptor`] 還原並核對為步驟② [`targets::Root`]；缺證據或摘要不符一律拒絕。
pub fn descriptor_to_root(desc: &RootDescriptor) -> Option<targets::Root> {
    let payload = desc.payload.as_ref()?;
    let root: targets::Root = serde_json::from_value(payload.clone()).ok()?;
    let expected_kind = match root.kind {
        targets::RootKind::Cli => GuardRootKind::Cli,
        targets::RootKind::Terminal => GuardRootKind::Terminal,
        targets::RootKind::Protected => GuardRootKind::Protected,
    };
    let matches_summary = root.startup.session_id == desc.root_id
        && root.startup.session_id == desc.session_id
        && root.owner_session_id == desc.owner_session_id
        && root.startup.run_generation.to_string() == desc.run_generation
        && root.startup.boot_id.to_string() == desc.boot_id
        && root.startup.identity.pid == desc.pid
        && root.startup.identity.start_ticks == desc.start_ticks
        && expected_kind == desc.kind;
    matches_summary.then_some(root)
}

fn map_no_target(err: targets::NoTarget) -> SelectError {
    match err {
        targets::NoTarget::NoVerifiedRoot => SelectError::NoVerifiedRoot,
        targets::NoTarget::ScanBudget => SelectError::ScanBudgetExceeded,
        targets::NoTarget::IdentityUnavailable => SelectError::IdentityUnavailable,
        targets::NoTarget::UnknownBranch => SelectError::UnknownBranch,
        targets::NoTarget::NoEligibleWork => SelectError::NoEligibleWork,
    }
}

struct HooksAuthority<'a> {
    hooks: &'a mut dyn ActionHooks,
}

impl targets::Authority for HooksAuthority<'_> {
    fn authorized<T>(&mut self, root: &targets::Root, send: impl FnOnce() -> T) -> Option<T> {
        self.authorized_for(root, targets::Signal::Term, send)
    }

    fn authorized_for<T>(
        &mut self,
        root: &targets::Root,
        signal: targets::Signal,
        send: impl FnOnce() -> T,
    ) -> Option<T> {
        let for_kill = matches!(signal, targets::Signal::Kill);
        if self.hooks.is_authorized(&root.startup.session_id, for_kill) {
            Some(send())
        } else {
            None
        }
    }

    fn on_signal_sent(&mut self, _root: &targets::Root, signal: targets::Signal) {
        let mapped = match signal {
            targets::Signal::Term => EndSignal::Term,
            targets::Signal::Kill => EndSignal::Kill,
        };
        self.hooks.on_signal_sent(mapped);
    }

    fn wait_slice(&self) -> Option<Duration> {
        Some(Duration::from_millis(200))
    }

    fn continue_waiting_for_kill(&mut self, root: &targets::Root) -> bool {
        self.hooks.is_authorized(&root.startup.session_id, true)
    }
}

/// 接入步驟②（`targets.rs` 的 `register`／`select`／`end`）的正式實作；
/// 正式環境使用 `TargetsBackend::linux()`，測試可注入自訂 `Processes` 與 `Evidence`。
pub struct TargetsBackend<P: targets::Processes, E: targets::Evidence> {
    os: P,
    evidence: E,
    roots: Vec<targets::RegisteredRoot<P::Handle>>,
    pending_target: Option<targets::Target>,
}

impl<P: targets::Processes, E: targets::Evidence> TargetsBackend<P, E> {
    pub fn new(os: P, evidence: E) -> Self {
        Self {
            os,
            evidence,
            roots: Vec::new(),
            pending_target: None,
        }
    }
}

#[cfg(target_os = "linux")]
impl TargetsBackend<crate::system::guard::Linux, targets::NoEvidence> {
    /// Linux 正式守護程序使用的步驟②實作（真實 `/proc` 身分核對與 `pidfd` 送訊號）。
    pub fn linux() -> Self {
        Self::new(crate::system::guard::Linux, targets::NoEvidence)
    }
}

impl<P: targets::Processes, E: targets::Evidence> TargetBackend for TargetsBackend<P, E> {
    fn register(&mut self, desc: RootDescriptor) -> Result<(), SelectError> {
        let Some(root) = descriptor_to_root(&desc) else {
            return Err(SelectError::NoVerifiedRoot);
        };
        self.revoke(&desc.root_id);
        let registered = targets::register(&mut self.os, root).map_err(map_no_target)?;
        self.roots.push(registered);
        Ok(())
    }

    fn revoke(&mut self, root_id: &str) {
        self.roots
            .retain(|registered| registered.root().startup.session_id != root_id);
        if self
            .pending_target
            .as_ref()
            .is_some_and(|t| t.root().startup.session_id == root_id)
        {
            self.pending_target = None;
        }
    }

    fn clear_roots(&mut self) {
        self.roots.clear();
        self.pending_target = None;
    }

    fn active_root_count(&self) -> usize {
        self.roots.len()
    }

    fn select(&mut self, budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
        self.pending_target = None;
        if self.roots.len() > budget.max_processes {
            return Err(SelectError::ScanBudgetExceeded);
        }
        let (selection, diagnostics) =
            targets::select_with_diagnostics(&mut self.os, &self.roots, &self.evidence);
        for item in diagnostics {
            crate::log_info!(
                "内存保护会话仅提醒：session={} agent={:?} version={:?} reason={:?}",
                item.session_id,
                item.agent,
                item.version,
                item.reason
            );
        }
        let target = selection.map_err(map_no_target)?;
        let summary = SelectedTarget {
            root_id: target.root().startup.session_id.clone(),
            session_id: target.root().owner_session_id.clone(),
            pid: target.process().pid,
            start_ticks: target.process().start_ticks,
            process_name: target.process().exe.clone(),
            rss_bytes: target.rss,
        };
        self.pending_target = Some(target);
        Ok(summary)
    }

    fn end(
        &mut self,
        target: &SelectedTarget,
        hooks: &mut dyn ActionHooks,
    ) -> io::Result<EndOutcome> {
        let Some(full_target) = self.pending_target.take() else {
            return Ok(EndOutcome::Skipped);
        };
        if full_target.root().startup.session_id != target.root_id
            || full_target.process().pid != target.pid
            || full_target.process().start_ticks != target.start_ticks
        {
            return Ok(EndOutcome::Skipped);
        }
        let mut authority = HooksAuthority { hooks };
        let outcome = targets::end(
            &mut self.os,
            &self.roots,
            &full_target,
            &self.evidence,
            &mut authority,
        )?;
        Ok(match outcome {
            targets::Outcome::Skipped => EndOutcome::Skipped,
            targets::Outcome::ExitedAfterTerm => EndOutcome::ExitedAfterTerm,
            targets::Outcome::ExitedAfterKill => EndOutcome::ExitedAfterKill,
            targets::Outcome::TermOnly => EndOutcome::CancelledBeforeKill,
            targets::Outcome::ExitUnconfirmed => EndOutcome::ExitUnconfirmed,
        })
    }
}

/// 樣本與時鐘來源抽象（正式環境讀 Linux `/proc` 與 `CLOCK_BOOTTIME`，測試注入假樣本）。
pub trait SampleSource {
    fn boot_id(&self) -> Option<String>;
    fn now(&self) -> Option<Duration>;
    fn sample(&mut self) -> Option<Sample>;
    fn unix_ms(&self) -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0)
    }
}

/// 正式環境唯讀系統樣本來源。
#[derive(Default)]
pub struct SystemSampleSource;

impl SampleSource for SystemSampleSource {
    fn boot_id(&self) -> Option<String> {
        super::current_boot_id()
    }

    fn now(&self) -> Option<Duration> {
        crate::system::boottime()
    }

    fn sample(&mut self) -> Option<Sample> {
        super::read_system_sample_now().ok()
    }
}

static STOP_SIGNAL: AtomicBool = AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn handle_stop_signal(_sig: libc::c_int) {
    STOP_SIGNAL.store(true, Ordering::SeqCst);
}

#[cfg(unix)]
fn install_signal_and_parent_guard(expected_parent_pid: Option<u32>) -> Result<()> {
    STOP_SIGNAL.store(false, Ordering::SeqCst);
    // SAFETY: 註冊僅寫入原子旗標的極簡訊號處理器，並於 Linux 設 PR_SET_PDEATHSIG 防孤兒。
    unsafe {
        libc::signal(
            libc::SIGTERM,
            handle_stop_signal as *const () as libc::sighandler_t,
        );
        libc::signal(
            libc::SIGINT,
            handle_stop_signal as *const () as libc::sighandler_t,
        );
    }
    #[cfg(target_os = "linux")]
    if let Some(parent) = expected_parent_pid {
        // SAFETY: PR_SET_PDEATHSIG 在父程序終止時向本程序送 SIGTERM。
        let rc = unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) };
        if rc != 0 {
            bail!("设置父进程退出通知失败：{}", io::Error::last_os_error());
        }
        // 消除 fork 後、prctl 前父程序已死的競態：立刻重驗目前父 PID。
        let current_ppid = unsafe { libc::getppid() };
        if current_ppid <= 0 || current_ppid as u32 != parent {
            bail!("父进程已退出，守护程序立即收敛退出");
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = expected_parent_pid;
    Ok(())
}

#[cfg(unix)]
fn parent_still_matches(expected_parent_pid: Option<u32>) -> bool {
    let Some(expected) = expected_parent_pid else {
        return true;
    };
    // SAFETY: getppid 為無副作用的系統查詢。
    let current = unsafe { libc::getppid() };
    current > 0 && current as u32 == expected
}

/// 動作進行中收到的根清單變更佇列項目（`end()` 結束後立刻依序補套用到 `TargetBackend`）。
#[cfg(unix)]
enum PendingRootOp {
    ReplaceAll(Vec<RootDescriptor>),
    Register(RootDescriptor),
    Revoke(String),
}

/// 分段全量同步接收暫存（`SyncBegin` → `SyncRootsChunk` → `SyncEnd`）。
#[cfg(unix)]
struct PendingChunkedSync {
    revision: u64,
    mode: GuardMode,
    thresholds: Thresholds,
    expected_total: usize,
    roots: Vec<RootDescriptor>,
}

/// 守護程序與 `TargetBackend` 分離的控制狀態（讓 `ActionHooks` 只借用控制狀態，不拿走 backend）。
#[cfg(unix)]
struct GuardCore<S: SampleSource> {
    data_dir: PathBuf,
    channel: UnixStream,
    expected_parent_pid: Option<u32>,
    _lock: GuardLock,
    events: Option<EventLog>,
    policy: MemoryGuardPolicy,
    saved_incident: Option<u64>,
    boot_id: String,
    active_roots: HashMap<String, RootDescriptor>,
    pending_root_ops: VecDeque<PendingRootOp>,
    pending_sync: Option<PendingChunkedSync>,
    synced: bool,
    hello_done: bool,
    revision: u64,
    mode: GuardMode,
    channel_broken: bool,
    shutdown_requested: bool,
    in_action: bool,
    /// 動作開始時鎖定選中目標所屬根的 `(root_id, pid, start_ticks, run_generation)`，
    /// 送 TERM 或升級 KILL 前若同根換代或變更，立即拒絕放行。
    action_root_snapshot: Option<(String, u32, u64, String)>,
    waiting_for_kill: bool,
    cancelled_pending_kill: bool,
    term_persisted: bool,
    scan_budget: ScanBudget,
    tick_interval: Duration,
    last_heartbeat: Instant,
    source: S,
}

#[cfg(unix)]
impl<S: SampleSource> GuardCore<S> {
    fn open(
        data_dir: PathBuf,
        channel: UnixStream,
        expected_parent_pid: Option<u32>,
        tick_interval: Duration,
        source: S,
    ) -> Result<Self> {
        let lock = GuardLock::try_acquire(&data_dir).map_err(|err| {
            let code = match err {
                LockError::AlreadyLocked => "already_locked",
                LockError::Io(_) => "lock_failed",
            };
            // 搶鎖失敗時盡量經通道通知監督端，讓具體原因寫入後端日誌。
            let mut ch = channel.try_clone().ok();
            if let Some(sock) = ch.as_mut() {
                let _ = sock.set_write_timeout(Some(Duration::from_millis(300)));
                let _ = write_frame(
                    sock,
                    &GuardMessage::Error {
                        code: code.into(),
                        message: err.to_string(),
                    },
                );
            }
            anyhow!("{err}")
        })?;
        let _ = channel.set_read_timeout(Some(CHANNEL_READ_TIMEOUT));
        let _ = channel.set_write_timeout(Some(CHANNEL_WRITE_TIMEOUT));

        let events = match EventLog::open(&data_dir) {
            Ok(log) => Some(log),
            Err(err) => {
                crate::log_warn!("内存保护事件文件打开失败，将仅提醒不执行自动动作：{err}");
                None
            }
        };

        let boot_id = source.boot_id().unwrap_or_default();
        let now = source.now().unwrap_or(Duration::ZERO);
        let mut policy = MemoryGuardPolicy::with_defaults();
        match load_policy_state(&data_dir) {
            Ok(Some(saved)) => {
                let outcome = policy.restore_state(&saved, &boot_id, now);
                crate::log_info!("内存保护状态已恢复：{outcome:?}");
            }
            Ok(None) => {}
            Err(err) => {
                // 狀態檔損壞、版本不符或讀不到時採保守策略：
                // 預算視為已用完、冷卻視為剛開始，須連續恢復後才解除。
                policy.enter_conservative_unknown(now);
                crate::log_warn!(
                    "内存保护状态文件读取失败，本次已按保守策略启动（冷却 60 秒且预算视为已用完，直至恢复）：{err}"
                );
            }
        }

        Ok(Self {
            data_dir,
            channel,
            expected_parent_pid,
            _lock: lock,
            events,
            saved_incident: None,
            policy,
            boot_id,
            active_roots: HashMap::new(),
            pending_root_ops: VecDeque::new(),
            pending_sync: None,
            synced: false,
            hello_done: false,
            revision: 0,
            mode: GuardMode::Off,
            channel_broken: false,
            shutdown_requested: false,
            in_action: false,
            action_root_snapshot: None,
            waiting_for_kill: false,
            cancelled_pending_kill: false,
            term_persisted: false,
            scan_budget: ScanBudget::default(),
            tick_interval: tick_interval.max(Duration::from_millis(10)),
            last_heartbeat: Instant::now(),
            source,
        })
    }

    fn should_stop(&self) -> bool {
        self.shutdown_requested
            || self.channel_broken
            || STOP_SIGNAL.load(Ordering::SeqCst)
            || !parent_still_matches(self.expected_parent_pid)
    }

    fn poll_control_readable(&self, timeout_ms: i32) -> bool {
        let mut pfd = libc::pollfd {
            fd: self.channel.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: 對本物件持有的有效 socket 描述元執行單一 pollfd 查詢。
        let rc = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        rc > 0
            && (pfd.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0
    }

    fn drain_control(&mut self) {
        for _ in 0..128 {
            if !self.poll_control_readable(0) {
                break;
            }
            match read_frame::<_, HostMessage>(&mut self.channel) {
                FrameRead::Message(msg) => self.handle_host_message(msg),
                FrameRead::WouldBlock => break,
                FrameRead::Eof => {
                    self.mark_channel_broken("control channel closed");
                    break;
                }
                FrameRead::Error(err) => {
                    self.mark_channel_broken(&format!("control channel error: {err}"));
                    break;
                }
            }
            if self.shutdown_requested || self.channel_broken {
                break;
            }
        }
    }

    fn mark_channel_broken(&mut self, reason: &str) {
        if !self.channel_broken {
            crate::log_warn!("内存保护控制通道中断，立即停止发送信号：{reason}");
        }
        self.channel_broken = true;
        self.synced = false;
        self.mode = GuardMode::Off;
        if self.in_action || self.waiting_for_kill {
            self.cancelled_pending_kill = true;
        }
    }

    fn send_msg(&mut self, msg: &GuardMessage) -> bool {
        if self.channel_broken {
            return false;
        }
        match write_frame(&mut self.channel, msg) {
            Ok(()) => true,
            Err(err) => {
                self.mark_channel_broken(&format!("send failed: {err}"));
                false
            }
        }
    }

    fn apply_full_sync(
        &mut self,
        revision: u64,
        mode: GuardMode,
        parsed: Thresholds,
        roots: Vec<RootDescriptor>,
    ) {
        if let Err(err) = self.policy.update_thresholds(parsed) {
            self.synced = false;
            let _ = self.send_msg(&GuardMessage::Error {
                code: "invalid_thresholds".into(),
                message: err.into(),
            });
            return;
        }
        self.active_roots.clear();
        for root in &roots {
            self.active_roots.insert(root.root_id.clone(), root.clone());
        }
        self.pending_root_ops
            .push_back(PendingRootOp::ReplaceAll(roots));
        self.revision = revision;
        self.mode = mode;
        self.synced = true;
        // 動作期間只要全量同步或模式切 Off，保守取消此次待升級的 SIGKILL。
        if self.in_action || (mode != GuardMode::Auto && self.waiting_for_kill) {
            self.cancelled_pending_kill = true;
        }
        let active_roots = self.active_roots.len();
        let _ = self.send_msg(&GuardMessage::SyncAck {
            revision,
            effective_mode: self.mode,
            active_roots,
        });
    }

    fn handle_host_message(&mut self, msg: HostMessage) {
        match msg {
            HostMessage::Hello {
                version,
                host_pid,
                boot_id,
            } => {
                if version != PROTOCOL_VERSION {
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "version_mismatch".into(),
                        message: format!("不支持的控制通道版本 {version}"),
                    });
                    self.mark_channel_broken("protocol version mismatch");
                    return;
                }
                if let Some(expected) = self.expected_parent_pid {
                    if host_pid != expected {
                        let _ = self.send_msg(&GuardMessage::Error {
                            code: "parent_mismatch".into(),
                            message: "控制端进程身份不匹配".into(),
                        });
                        self.mark_channel_broken("parent pid mismatch");
                        return;
                    }
                }
                if self.boot_id.is_empty() && !boot_id.is_empty() {
                    self.boot_id = boot_id;
                }
                self.hello_done = true;
                let ready = GuardMessage::Ready {
                    version: PROTOCOL_VERSION,
                    guard_pid: std::process::id(),
                    boot_id: self.boot_id.clone(),
                    effective_revision: self.revision,
                    effective_mode: self.mode,
                };
                if self.send_msg(&ready) {
                    // 握手後重送前次尚未收到 ACK 的持久化事件（只上報紀錄，絕不從磁碟自動重播訊號）。
                    self.replay_unacked_events();
                }
            }
            HostMessage::SyncSnapshot {
                revision,
                mode,
                thresholds,
                roots,
            } => {
                if !self.hello_done {
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "hello_required".into(),
                        message: "同步前必须先完成版本握手".into(),
                    });
                    return;
                }
                if roots.len() > MAX_SYNC_ROOTS {
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "too_many_roots".into(),
                        message: "根清单超出上限".into(),
                    });
                    return;
                }
                self.pending_sync = None;
                self.apply_full_sync(revision, mode, thresholds.into(), roots);
            }
            HostMessage::SyncBegin {
                revision,
                mode,
                thresholds,
                total_roots,
            } => {
                if !self.hello_done {
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "hello_required".into(),
                        message: "同步前必须先完成版本握手".into(),
                    });
                    return;
                }
                if total_roots > MAX_SYNC_ROOTS {
                    self.synced = false;
                    self.pending_sync = None;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "too_many_roots".into(),
                        message: "根清单超出上限".into(),
                    });
                    return;
                }
                let parsed: Thresholds = thresholds.into();
                if let Err(err) = parsed.validate() {
                    self.synced = false;
                    self.pending_sync = None;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "invalid_thresholds".into(),
                        message: err.into(),
                    });
                    return;
                }
                // 分段同步期間維持未同步並取消待升級訊號，直至 SyncEnd 完成核對。
                self.synced = false;
                if self.in_action || self.waiting_for_kill {
                    self.cancelled_pending_kill = true;
                }
                self.pending_sync = Some(PendingChunkedSync {
                    revision,
                    mode,
                    thresholds: parsed,
                    expected_total: total_roots,
                    roots: Vec::with_capacity(total_roots),
                });
            }
            HostMessage::SyncRootsChunk { revision, roots } => {
                let Some(sync) = self.pending_sync.as_mut() else {
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "sync_not_started".into(),
                        message: "收到根清单分段但尚未开始全量同步".into(),
                    });
                    return;
                };
                if sync.revision != revision {
                    self.pending_sync = None;
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "sync_revision_mismatch".into(),
                        message: "全量同步分段版本不一致".into(),
                    });
                    return;
                }
                if sync.roots.len().saturating_add(roots.len()) > sync.expected_total
                    || sync.roots.len().saturating_add(roots.len()) > MAX_SYNC_ROOTS
                {
                    self.pending_sync = None;
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "too_many_roots".into(),
                        message: "分段同步根清单数量超出声明上限".into(),
                    });
                    return;
                }
                sync.roots.extend(roots);
            }
            HostMessage::SyncEnd { revision } => {
                let Some(sync) = self.pending_sync.take() else {
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "sync_not_started".into(),
                        message: "收到全量同步结束但尚未开始同步".into(),
                    });
                    return;
                };
                if sync.revision != revision || sync.roots.len() != sync.expected_total {
                    self.synced = false;
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "sync_incomplete".into(),
                        message: "全量同步分段数量或版本不匹配".into(),
                    });
                    return;
                }
                self.apply_full_sync(sync.revision, sync.mode, sync.thresholds, sync.roots);
            }
            HostMessage::SetConfig {
                revision,
                mode,
                thresholds,
            } => {
                // O11：關閉請求先立即停用模式與待升級 KILL，再檢查版本與門檻。
                let mut cancelled = false;
                if mode == GuardMode::Off {
                    self.mode = GuardMode::Off;
                    if self.in_action || self.waiting_for_kill {
                        self.cancelled_pending_kill = true;
                        cancelled = true;
                    }
                }
                if !self.check_incremental_revision(revision) {
                    return;
                }
                let parsed: Thresholds = thresholds.into();
                if let Err(err) = self.policy.update_thresholds(parsed) {
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "invalid_thresholds".into(),
                        message: err.into(),
                    });
                    return;
                }
                self.revision = revision;
                self.mode = mode;
                if mode != GuardMode::Auto && (self.in_action || self.waiting_for_kill) {
                    self.cancelled_pending_kill = true;
                    cancelled = true;
                }
                let _ = self.send_msg(&GuardMessage::ConfigAck {
                    revision,
                    effective_mode: self.mode,
                    cancelled_pending_kill: cancelled,
                });
            }
            HostMessage::UpsertRoot { revision, root } => {
                if !self.check_incremental_revision(revision) {
                    return;
                }
                if !self.active_roots.contains_key(&root.root_id)
                    && self.active_roots.len() >= MAX_SYNC_ROOTS
                {
                    self.synced = false;
                    if self.in_action || self.waiting_for_kill {
                        self.cancelled_pending_kill = true;
                    }
                    let _ = self.send_msg(&GuardMessage::Error {
                        code: "too_many_roots".into(),
                        message: "根清单超出上限".into(),
                    });
                    return;
                }
                self.revision = revision;
                self.active_roots.insert(root.root_id.clone(), root.clone());
                self.pending_root_ops
                    .push_back(PendingRootOp::Register(root));
                // 動作期間只要根清單有變，保守取消此次 KILL 升級。
                if self.in_action || self.waiting_for_kill {
                    self.cancelled_pending_kill = true;
                }
                let active_roots = self.active_roots.len();
                let _ = self.send_msg(&GuardMessage::RootAck {
                    revision,
                    active_roots,
                });
            }
            HostMessage::RevokeRoot { revision, root_id } => {
                if !self.check_incremental_revision(revision) {
                    return;
                }
                self.revision = revision;
                self.active_roots.remove(&root_id);
                self.pending_root_ops
                    .push_back(PendingRootOp::Revoke(root_id));
                // 動作期間只要根清單有變，保守取消此次 KILL 升級。
                if self.in_action || self.waiting_for_kill {
                    self.cancelled_pending_kill = true;
                }
                let active_roots = self.active_roots.len();
                let _ = self.send_msg(&GuardMessage::RootAck {
                    revision,
                    active_roots,
                });
            }
            HostMessage::EventAck { event_id } => {
                if let Some(log) = self.events.as_mut() {
                    if let Err(err) = log.ack(&event_id) {
                        crate::log_warn!("确认事件写入失败：{err}");
                    }
                }
            }
            HostMessage::Shutdown => {
                self.shutdown_requested = true;
                self.synced = false;
                self.mode = GuardMode::Off;
                if self.in_action || self.waiting_for_kill {
                    self.cancelled_pending_kill = true;
                }
            }
        }
    }

    fn check_incremental_revision(&mut self, revision: u64) -> bool {
        if !self.synced || revision != self.revision.saturating_add(1) {
            // 漏序立即失權並取消待升級訊號，要求後端重新全量同步。
            self.synced = false;
            if self.in_action || self.waiting_for_kill {
                self.cancelled_pending_kill = true;
            }
            let _ = self.send_msg(&GuardMessage::Error {
                code: "revision_gap".into(),
                message: format!(
                    "配置或根清单版本漏序（期望 {}，收到 {}），已暂停动作等待全量同步",
                    self.revision.saturating_add(1),
                    revision
                ),
            });
            return false;
        }
        true
    }

    fn replay_unacked_events(&mut self) {
        let pending = self
            .events
            .as_ref()
            .map(EventLog::unacked)
            .unwrap_or_default();
        for record in pending {
            if !self.send_msg(&GuardMessage::Event { record }) {
                break;
            }
        }
    }

    fn send_heartbeat(&mut self) {
        let at_ms = self
            .source
            .now()
            .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
            .unwrap_or(0);
        let unacked_events = self
            .events
            .as_ref()
            .map(EventLog::unacked_count)
            .unwrap_or(0);
        let _ = self.send_msg(&GuardMessage::Heartbeat {
            at_boottime_ms: at_ms,
            effective_revision: self.revision,
            effective_mode: self.mode,
            unacked_events,
            in_action: self.in_action,
        });
        self.last_heartbeat = Instant::now();
    }

    fn emit_storage_unavailable(
        &mut self,
        at: Duration,
        incident_num: u64,
        path: TriggerPath,
        wm: Option<super::policy::Watermarks>,
        reason: String,
    ) {
        // 事件檔不可寫／槽位不足採跨事故 5 分鐘限速（並同步啟動掃描退避）。
        if self.policy.record_storage_unavailable(at) {
            let rec = self.build_event(
                incident_num,
                None,
                EventStage::StorageUnavailable,
                at,
                Some(path),
                wm,
                None,
                None,
                Some(reason),
            );
            let _ = self.send_msg(&GuardMessage::Event { record: rec });
        }
        self.persist_policy_state();
    }

    fn persist_event_strict(&mut self, record: EventRecord) -> Result<(), EventStoreError> {
        let Some(log) = self.events.as_mut() else {
            return Err(EventStoreError::Io(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "event log unavailable",
            )));
        };
        log.append(record)
    }

    fn persist_and_emit(&mut self, record: EventRecord) -> bool {
        let persisted = match self.persist_event_strict(record.clone()) {
            Ok(()) => true,
            Err(err) => {
                crate::log_warn!("写入内存保护事件失败，改为直接通过通道提醒：{err}");
                false
            }
        };
        let _ = self.send_msg(&GuardMessage::Event { record });
        persisted
    }

    fn persist_policy_state(&self) {
        let now = self.source.now().unwrap_or(Duration::ZERO);
        let state = self.policy.export_state(self.boot_id.clone(), now);
        if let Err(err) = save_policy_state(&self.data_dir, &state) {
            crate::log_warn!("保存内存保护状态失败：{err}");
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_event(
        &self,
        incident_num: u64,
        action_id: Option<String>,
        stage: EventStage,
        at: Duration,
        path: Option<TriggerPath>,
        wm: Option<super::policy::Watermarks>,
        target: Option<&SelectedTarget>,
        after_kill: Option<bool>,
        detail: Option<String>,
    ) -> EventRecord {
        let boot = if self.boot_id.is_empty() {
            "unknown-boot"
        } else {
            self.boot_id.as_str()
        };
        let (total_bytes, available_bytes, low_watermark_bytes) = wm
            .map(|w| (w.total, w.available, w.low))
            .unwrap_or((0, 0, 0));
        EventRecord {
            event_id: uuid::Uuid::new_v4().to_string(),
            incident_id: format!("{boot}:{incident_num}"),
            action_id,
            stage,
            boot_id: self.boot_id.clone(),
            at_boottime_ms: u64::try_from(at.as_millis()).unwrap_or(u64::MAX),
            at_unix_ms: self.source.unix_ms(),
            trigger_path: path.map(|p| trigger_path_name(p).to_string()),
            total_bytes,
            available_bytes,
            low_watermark_bytes,
            session_id: target.map(|t| t.session_id.clone()),
            pid: target.map(|t| t.pid),
            start_ticks: target.map(|t| t.start_ticks),
            process_name: target.map(|t| sanitize_process_name(&t.process_name)),
            rss_bytes: target.map(|t| t.rss_bytes),
            after_kill,
            detail,
        }
    }
}

/// 守護程序主狀態機與迴圈執行器（可在子程序或整合測試中直接驅動）。
#[cfg(unix)]
pub struct GuardRunner<S: SampleSource, B: TargetBackend> {
    core: GuardCore<S>,
    backend: B,
}

#[cfg(unix)]
impl<S: SampleSource, B: TargetBackend> GuardRunner<S, B> {
    /// 建立守護程序執行器：先搶單例鎖、開啟定長事件檔、載入並還原跨重啟狀態。
    pub fn open(
        data_dir: PathBuf,
        channel: UnixStream,
        expected_parent_pid: Option<u32>,
        tick_interval: Duration,
        source: S,
        backend: B,
    ) -> Result<Self> {
        let core = GuardCore::open(
            data_dir,
            channel,
            expected_parent_pid,
            tick_interval,
            source,
        )?;
        Ok(Self { core, backend })
    }

    pub fn with_scan_budget(mut self, budget: ScanBudget) -> Self {
        self.core.scan_budget = budget;
        self
    }

    pub fn backend(&self) -> &B {
        &self.backend
    }

    pub fn active_root_ids(&self) -> Vec<String> {
        let mut ids: Vec<String> = self.core.active_roots.keys().cloned().collect();
        ids.sort();
        ids
    }

    pub fn should_stop(&self) -> bool {
        self.core.should_stop()
    }

    /// 執行完整守護迴圈直至停機、通道中斷或父程序退出。
    pub fn run(&mut self) -> Result<()> {
        let mut next_tick = Instant::now();
        while !self.should_stop() {
            self.drain_control();
            if self.should_stop() {
                break;
            }
            let now_inst = Instant::now();
            if now_inst >= next_tick {
                self.tick_once();
                next_tick = Instant::now() + self.core.tick_interval;
                if self.core.hello_done
                    && self.core.last_heartbeat.elapsed() >= Duration::from_secs(5)
                {
                    self.core.send_heartbeat();
                }
            } else {
                let wait_ms = (next_tick - now_inst)
                    .min(Duration::from_millis(50))
                    .as_millis()
                    .min(50) as i32;
                let _ = self.core.poll_control_readable(wait_ms.max(1));
            }
        }
        self.core.persist_policy_state();
        Ok(())
    }

    /// 排空所有已抵達的控制訊息並立刻將待套用的根變更同步至 `TargetBackend`。
    pub fn drain_control(&mut self) {
        self.core.drain_control();
        self.flush_pending_root_ops();
    }

    fn flush_pending_root_ops(&mut self) {
        while let Some(op) = self.core.pending_root_ops.pop_front() {
            match op {
                PendingRootOp::ReplaceAll(roots) => {
                    self.backend.clear_roots();
                    for root in roots {
                        let root_id = root.root_id.clone();
                        if self.backend.register(root).is_err() {
                            self.core.active_roots.remove(&root_id);
                        }
                    }
                }
                PendingRootOp::Register(root) => {
                    let root_id = root.root_id.clone();
                    if self.backend.register(root).is_err() {
                        self.core.active_roots.remove(&root_id);
                    }
                }
                PendingRootOp::Revoke(root_id) => {
                    self.backend.revoke(&root_id);
                }
            }
        }
    }

    /// 執行單次採樣與監測決策（供正式迴圈與單元／整合測試呼叫）。
    pub fn tick_once(&mut self) {
        self.flush_pending_root_ops();
        if !self.core.synced
            || self.core.mode == GuardMode::Off
            || self.core.channel_broken
            || self.core.shutdown_requested
        {
            return;
        }
        let Some(sample) = self.core.source.sample() else {
            return;
        };
        let obs = self.core.policy.evaluate(sample);
        let wm = obs.watermarks;

        // 先保存事故編號，避免在第一筆事件與 TERM 之間重啟時重用已發布的號碼。
        if obs.incident_active && self.core.saved_incident != Some(obs.incident_id) {
            let mut state = self
                .core
                .policy
                .export_state(self.core.boot_id.clone(), sample.at);
            let pending_notice = matches!(
                obs.decision,
                Decision::NotifyOnly {
                    first_in_incident: true,
                    ..
                }
            );
            if pending_notice {
                // 此次只預留號碼；提醒尚未發出，重啟後仍須能補送。
                state.budget_notified = false;
            }
            if let Err(err) = save_policy_state(&self.core.data_dir, &state) {
                if pending_notice {
                    self.core.policy.retry_budget_notice();
                }
                crate::log_warn!("无法保存内存保护事故编号，本次不执行动作：{err}");
                return;
            }
            self.core.saved_incident = Some(obs.incident_id);
        }

        match obs.decision {
            Decision::WouldAct { path, .. } => match self.core.mode {
                GuardMode::Off => {}
                GuardMode::Notify => {
                    // 「仅提醒」模式走 evaluate + record_notify_only，
                    // 跨事故 5 分鐘只提醒一次，絕不掃描候選或消耗自動動作預算。
                    if self.core.policy.record_notify_only(sample.at) {
                        let rec = self.core.build_event(
                            obs.incident_id,
                            None,
                            EventStage::NotifyOnly,
                            sample.at,
                            Some(path),
                            wm,
                            None,
                            None,
                            Some("notifyOnlyMode".into()),
                        );
                        self.core.persist_and_emit(rec);
                    }
                    self.core.persist_policy_state();
                }
                GuardMode::Auto => {
                    self.handle_auto_trigger(sample.at, obs.incident_id, path, wm);
                }
            },
            Decision::NotifyOnly {
                path,
                first_in_incident,
                ..
            } => {
                // 預算用盡提醒亦受跨事故 5 分鐘冷卻節流。
                if first_in_incident
                    && self
                        .core
                        .policy
                        .should_emit_budget_exhausted_notify(sample.at)
                {
                    let rec = self.core.build_event(
                        obs.incident_id,
                        None,
                        EventStage::NotifyOnly,
                        sample.at,
                        Some(path),
                        wm,
                        None,
                        None,
                        Some("actionBudgetExhausted".into()),
                    );
                    self.core.persist_and_emit(rec);
                    self.core.persist_policy_state();
                }
            }
            Decision::Recovered => {
                self.core.persist_policy_state();
            }
            _ => {}
        }
    }

    fn handle_auto_trigger(
        &mut self,
        at: Duration,
        incident_num: u64,
        path: TriggerPath,
        wm: Option<super::policy::Watermarks>,
    ) {
        // 動作前至少保留 4 格未確認事件槽位（Intent、TermSent、KillSent、最終結果），不足時只提醒不動作。
        let storage_err = match self.core.events.as_ref() {
            None => Some("eventStoreUnavailable".to_string()),
            Some(log) if log.unacked_count() >= MAX_UNACKED_EVENTS => {
                Some("eventStoreFull".to_string())
            }
            Some(log) if log.free_slots() < MIN_ACTION_EVENT_SLOTS => {
                Some("eventStoreInsufficientSlots".to_string())
            }
            Some(_) => None,
        };
        if let Some(reason) = storage_err {
            self.core
                .emit_storage_unavailable(at, incident_num, path, wm, reason);
            return;
        }

        let target = match self.backend.select(self.core.scan_budget) {
            Ok(target) => target,
            Err(err) => {
                // 新事故照常掃描，但 5 分鐘內不重複發送「無候選」提醒。
                let should_notify = self.core.policy.record_no_candidate(at);
                if should_notify {
                    let rec = self.core.build_event(
                        incident_num,
                        None,
                        EventStage::NoCandidate,
                        at,
                        Some(path),
                        wm,
                        None,
                        None,
                        Some(err.as_detail().into()),
                    );
                    self.core.persist_and_emit(rec);
                }
                self.core.persist_policy_state();
                return;
            }
        };

        let action_id = uuid::Uuid::new_v4().to_string();
        let intent = self.core.build_event(
            incident_num,
            Some(action_id.clone()),
            EventStage::Intent,
            at,
            Some(path),
            wm,
            Some(&target),
            None,
            None,
        );
        // 必須先成功落盤意圖再發送訊號；寫不進去時只提醒、不動作。
        if let Err(err) = self.core.persist_event_strict(intent.clone()) {
            self.core.emit_storage_unavailable(
                at,
                incident_num,
                path,
                wm,
                format!("writeIntentFailed:{err}"),
            );
            return;
        }
        let _ = self.core.send_msg(&GuardMessage::Event { record: intent });

        // 動作期間保持 backend 原位，只把 GuardCore 借給 ActionHooks，並鎖定目標根的當下世代快照；
        // 期間抵達的根變更排進 pending_root_ops 並保守取消 TERM／KILL，動作結束後立刻補做。
        self.core.in_action = true;
        self.core.action_root_snapshot = self.core.active_roots.get(&target.root_id).map(|root| {
            (
                root.root_id.clone(),
                root.pid,
                root.start_ticks,
                root.run_generation.clone(),
            )
        });
        self.core.waiting_for_kill = false;
        self.core.cancelled_pending_kill = false;
        self.core.term_persisted = false;
        let mut term_committed = false;
        let mut kill_sent = false;
        let end_res = {
            let mut hooks = RunnerHooks {
                core: &mut self.core,
                incident_num,
                action_id: &action_id,
                path,
                wm,
                target: &target,
                term_committed: &mut term_committed,
                kill_sent: &mut kill_sent,
            };
            self.backend.end(&target, &mut hooks)
        };
        self.core.in_action = false;
        self.core.action_root_snapshot = None;
        self.core.waiting_for_kill = false;
        self.core.cancelled_pending_kill = false;
        self.core.term_persisted = false;
        // 動作結束後立刻補做期間排隊的所有根變更，確保 backend 與 active_roots 一致。
        self.flush_pending_root_ops();

        let now = self.core.source.now().unwrap_or(at);
        match end_res {
            Ok(EndOutcome::ExitedAfterTerm) => {
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::Exited,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    Some(false),
                    None,
                );
                self.core.persist_and_emit(rec);
            }
            Ok(EndOutcome::ExitedAfterKill) => {
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::Exited,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    Some(true),
                    None,
                );
                self.core.persist_and_emit(rec);
            }
            Ok(EndOutcome::CancelledBeforeKill) => {
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::Cancelled,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    None,
                    Some("cancelledBeforeKill".into()),
                );
                self.core.persist_and_emit(rec);
            }
            Ok(EndOutcome::ExitUnconfirmed) => {
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::ExitUnconfirmed,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    Some(kill_sent),
                    None,
                );
                self.core.persist_and_emit(rec);
            }
            Ok(EndOutcome::Skipped) => {
                // 送 TERM 前未通過核對時記動作退避（5 分鐘），防止每秒重掃與寫爆事件檔。
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::Cancelled,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    None,
                    Some("skippedBeforeTerm".into()),
                );
                self.core.persist_and_emit(rec);
                if !term_committed {
                    self.core.policy.record_action_failure(now);
                }
            }
            Err(err) => {
                let rec = self.core.build_event(
                    incident_num,
                    Some(action_id),
                    EventStage::Failed,
                    now,
                    Some(path),
                    wm,
                    Some(&target),
                    None,
                    Some(err.to_string()),
                );
                self.core.persist_and_emit(rec);
                if !term_committed {
                    self.core.policy.record_action_failure(now);
                }
            }
        }
        self.core.persist_policy_state();
    }
}

#[cfg(unix)]
struct RunnerHooks<'a, S: SampleSource> {
    core: &'a mut GuardCore<S>,
    incident_num: u64,
    action_id: &'a str,
    path: TriggerPath,
    wm: Option<super::policy::Watermarks>,
    target: &'a SelectedTarget,
    term_committed: &'a mut bool,
    kill_sent: &'a mut bool,
}

#[cfg(unix)]
impl<S: SampleSource> ActionHooks for RunnerHooks<'_, S> {
    fn is_authorized(&mut self, root_id: &str, for_kill: bool) -> bool {
        // 動作期間即時排空控制通道並於必要時回報 in_action 心跳，防止監督端誤判逾時。
        self.core.drain_control();
        if self.core.hello_done
            && !self.core.channel_broken
            && self.core.last_heartbeat.elapsed() >= IN_ACTION_HEARTBEAT_INTERVAL
        {
            self.core.send_heartbeat();
        }
        if self.core.should_stop()
            || !self.core.synced
            || self.core.mode != GuardMode::Auto
            || self.core.cancelled_pending_kill
        {
            if for_kill {
                self.core.cancelled_pending_kill = true;
            }
            return false;
        }
        // 送 TERM 與升級 KILL 前皆核對該根仍存在，且 pid／start_ticks／run_generation 與動作開始時一致。
        let Some(current_root) = self.core.active_roots.get(root_id) else {
            if for_kill {
                self.core.cancelled_pending_kill = true;
            }
            return false;
        };
        if let Some((snap_id, snap_pid, snap_ticks, snap_gen)) = &self.core.action_root_snapshot {
            if snap_id != root_id
                || current_root.pid != *snap_pid
                || current_root.start_ticks != *snap_ticks
                || current_root.run_generation != *snap_gen
            {
                self.core.cancelled_pending_kill = true;
                return false;
            }
        }
        if for_kill && !self.core.term_persisted {
            // TermSent 未成功寫入事件檔時，禁止升級 SIGKILL。
            return false;
        }

        // 送 TERM 前與升級 KILL 前皆重讀新鮮樣本與主機水位；讀不到樣本或水位無效一律拒絕放行。
        let Some(sample) = self.core.source.sample() else {
            if for_kill {
                self.core.cancelled_pending_kill = true;
            }
            return false;
        };
        let Some((total, available)) = sample.memory.filter(|&(t, a)| t > 0 && a <= t) else {
            if for_kill {
                self.core.cancelled_pending_kill = true;
            }
            return false;
        };
        let thresholds = self.core.policy.thresholds();
        let wm = thresholds.watermarks(total, available);
        let psi_high = sample.pressure.is_some_and(|p| {
            p.some_avg10 >= thresholds.pressure_some_avg10
                || p.full_avg10 >= thresholds.pressure_full_avg10
        });
        if wm.available > wm.high && !psi_high {
            if for_kill {
                self.core.cancelled_pending_kill = true;
            }
            return false;
        }
        true
    }

    fn on_signal_sent(&mut self, signal: EndSignal) {
        let now = self.core.source.now().unwrap_or(Duration::ZERO);
        match signal {
            EndSignal::Term => {
                *self.term_committed = true;
                self.core.waiting_for_kill = true;
                self.core.policy.commit_action(now);
                self.core.persist_policy_state();
                let rec = self.core.build_event(
                    self.incident_num,
                    Some(self.action_id.to_string()),
                    EventStage::TermSent,
                    now,
                    Some(self.path),
                    self.wm,
                    Some(self.target),
                    None,
                    None,
                );
                // 若 TermSent 寫入事件檔失敗，標記禁止升級 SIGKILL。
                let persisted = self.core.persist_and_emit(rec);
                self.core.term_persisted = persisted;
                if !persisted {
                    self.core.cancelled_pending_kill = true;
                    crate::log_warn!("TermSent 写入事件文件失败，本次动作不再升级为 SIGKILL");
                }
            }
            EndSignal::Kill => {
                *self.kill_sent = true;
                self.core.waiting_for_kill = false;
                let rec = self.core.build_event(
                    self.incident_num,
                    Some(self.action_id.to_string()),
                    EventStage::KillSent,
                    now,
                    Some(self.path),
                    self.wm,
                    Some(self.target),
                    Some(true),
                    None,
                );
                self.core.persist_and_emit(rec);
            }
        }
    }
}

fn trigger_path_name(path: TriggerPath) -> &'static str {
    match path {
        TriggerPath::CriticalLowAvailable => "criticalLowAvailable",
        TriggerPath::SustainedPressure => "sustainedPressure",
        TriggerPath::LowAvailable => "lowAvailable",
    }
}

/// 隔離演練專用的 cgroup v2 樣本與委派葉 cgroup 證據（僅 `--features memory-guard-drill` 編譯）。
///
/// 從 `TAP_CODE_MEMORY_GUARD_DRILL_CGROUP` 指定的臨時 cgroup 讀取 Linux 核心真實的
/// `memory.max`、`memory.current` 與 `memory.pressure`（PSI），不製造主機全域壓力；
/// 正式建置不啟用此 feature，完全不編譯本模組。
#[cfg(all(target_os = "linux", feature = "memory-guard-drill"))]
mod drill {
    use super::{targets, Sample, SampleSource, SystemSampleSource};
    use crate::system::MemoryPressure;
    use std::{
        fs::{self, OpenOptions},
        io::{Read, Write},
        path::{Path, PathBuf},
        time::Duration,
    };

    const SMALL_READ_LIMIT: usize = 4096;

    fn read_small(path: &Path) -> Option<String> {
        let mut text = String::new();
        fs::File::open(path)
            .ok()?
            .take((SMALL_READ_LIMIT + 1) as u64)
            .read_to_string(&mut text)
            .ok()?;
        (text.len() <= SMALL_READ_LIMIT).then_some(text)
    }

    fn parse_psi_avg10(line: &str) -> Option<f64> {
        line.split_whitespace()
            .find_map(|tok| tok.strip_prefix("avg10="))?
            .parse::<f64>()
            .ok()
            .filter(|v| v.is_finite() && (0.0..=100.0).contains(v))
    }

    fn read_cgroup_pressure(dir: &Path) -> Option<MemoryPressure> {
        let text = read_small(&dir.join("memory.pressure"))?;
        let mut some = None;
        let mut full = None;
        for line in text.lines() {
            if line.starts_with("some ") {
                some = parse_psi_avg10(line);
            } else if line.starts_with("full ") {
                full = parse_psi_avg10(line);
            }
        }
        Some(MemoryPressure {
            some_avg10: some?,
            full_avg10: full?,
        })
    }

    pub struct DrillSampleSource {
        cgroup_dir: Option<PathBuf>,
        sample_log: Option<PathBuf>,
    }

    impl DrillSampleSource {
        pub fn from_env() -> Self {
            let cgroup_dir = std::env::var_os("TAP_CODE_MEMORY_GUARD_DRILL_CGROUP")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from);
            let sample_log = std::env::var_os("TAP_CODE_MEMORY_GUARD_DRILL_SAMPLE_LOG")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from);
            Self {
                cgroup_dir,
                sample_log,
            }
        }

        fn log_sample(&self, sample: Sample) {
            let Some(path) = &self.sample_log else {
                return;
            };
            let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) else {
                return;
            };
            let (total, available) = sample.memory.unwrap_or((0, 0));
            let some = sample.pressure.map(|p| p.some_avg10);
            let full = sample.pressure.map(|p| p.full_avg10);
            let line = serde_json::json!({
                "atUnixMs": self.unix_ms(),
                "atBoottimeMs": u64::try_from(sample.at.as_millis()).unwrap_or(u64::MAX),
                "totalBytes": total,
                "availableBytes": available,
                "psiSomeAvg10": some,
                "psiFullAvg10": full,
            });
            let _ = writeln!(file, "{line}");
        }
    }

    impl SampleSource for DrillSampleSource {
        fn boot_id(&self) -> Option<String> {
            SystemSampleSource.boot_id()
        }

        fn now(&self) -> Option<Duration> {
            SystemSampleSource.now()
        }

        fn sample(&mut self) -> Option<Sample> {
            let Some(dir) = &self.cgroup_dir else {
                return SystemSampleSource.sample();
            };
            let at = self.now()?;
            let total = read_small(&dir.join("memory.max"))?
                .trim()
                .parse::<u64>()
                .ok()?;
            let current = read_small(&dir.join("memory.current"))?
                .trim()
                .parse::<u64>()
                .ok()?;
            let available = total.saturating_sub(current);
            let pressure = read_cgroup_pressure(dir);
            let sample = Sample {
                at,
                memory: Some((total, available)),
                pressure,
            };
            self.log_sample(sample);
            Some(sample)
        }
    }

    pub struct DrillEvidence {
        expected_cgroup: Option<String>,
    }

    impl DrillEvidence {
        pub fn from_env() -> Self {
            let expected_cgroup = std::env::var("TAP_CODE_MEMORY_GUARD_DRILL_CGROUP")
                .ok()
                .and_then(|raw| {
                    let rel = raw.strip_prefix("/sys/fs/cgroup")?;
                    let trimmed = rel.trim_end_matches('/');
                    (!trimmed.is_empty()).then(|| format!("0::{trimmed}"))
                });
            Self { expected_cgroup }
        }
    }

    impl targets::Evidence for DrillEvidence {
        fn launch(
            &self,
            _root: &targets::Root,
            _parent: &targets::Identity,
            _child: &targets::Identity,
        ) -> crate::harness::cli::LaunchEvidence {
            crate::harness::cli::LaunchEvidence::Unknown
        }

        fn delegated_leaf(&self, _root: &targets::Root, cgroup: &str) -> bool {
            self.expected_cgroup
                .as_deref()
                .is_some_and(|expected| expected == cgroup)
        }
    }
}

/// `tap-code-server guard` 隱藏子命令入口（同步執行、不建立 Tokio runtime、不開 SQLite、不連網）。
pub fn run_cli(
    data_dir: &Path,
    control_fd: i32,
    parent_pid: Option<u32>,
    tick_ms: u64,
) -> Result<()> {
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (data_dir, control_fd, parent_pid, tick_ms);
        bail!("当前平台暂不支持内存保护守护程序");
    }
    #[cfg(target_os = "linux")]
    {
        if control_fd < 0 {
            bail!("无效的控制通道文件描述符");
        }
        if let Err(err) = install_signal_and_parent_guard(parent_pid) {
            crate::log_warn!("内存保护守护程序启动检查失败：{err}");
            return Err(err);
        }
        // SAFETY: control_fd 由後端經 UnixStream::pair 傳入，生命週期由本子程序獨占。
        let channel = unsafe { UnixStream::from_raw_fd(control_fd) };
        #[cfg(feature = "memory-guard-drill")]
        let mut runner = match GuardRunner::open(
            data_dir.to_path_buf(),
            channel,
            parent_pid,
            Duration::from_millis(tick_ms.max(10)),
            drill::DrillSampleSource::from_env(),
            TargetsBackend::new(
                crate::system::guard::Linux,
                drill::DrillEvidence::from_env(),
            ),
        ) {
            Ok(runner) => runner,
            Err(err) => {
                crate::log_warn!("内存保护守护程序初始化失败：{err}");
                return Err(err);
            }
        };
        #[cfg(not(feature = "memory-guard-drill"))]
        let mut runner = match GuardRunner::open(
            data_dir.to_path_buf(),
            channel,
            parent_pid,
            Duration::from_millis(tick_ms.max(10)),
            SystemSampleSource,
            TargetsBackend::linux(),
        ) {
            Ok(runner) => runner,
            Err(err) => {
                crate::log_warn!("内存保护守护程序初始化失败：{err}");
                return Err(err);
            }
        };
        runner.run()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::memory_guard::{
        protocol::{GuardRootKind, ThresholdConfig, MAX_FRAME_BYTES, SYNC_CHUNK_TARGET_BYTES},
        store::{guard_dir, STATE_FILE_NAME},
    };
    use std::fs;

    const GIB: u64 = 1024 * 1024 * 1024;
    const MIB: u64 = 1024 * 1024;

    struct FakeSource {
        boot_id: String,
        samples: VecDeque<Option<Sample>>,
        last_at: Duration,
    }

    impl FakeSource {
        fn from_samples(boot_id: &str, samples: Vec<Sample>) -> Self {
            Self {
                boot_id: boot_id.into(),
                samples: samples.into_iter().map(Some).collect(),
                last_at: Duration::ZERO,
            }
        }

        fn from_options(boot_id: &str, samples: Vec<Option<Sample>>) -> Self {
            Self {
                boot_id: boot_id.into(),
                samples: samples.into(),
                last_at: Duration::ZERO,
            }
        }
    }

    impl SampleSource for FakeSource {
        fn boot_id(&self) -> Option<String> {
            Some(self.boot_id.clone())
        }

        fn now(&self) -> Option<Duration> {
            Some(self.last_at)
        }

        fn sample(&mut self) -> Option<Sample> {
            let next = self.samples.pop_front()?;
            if let Some(s) = next {
                self.last_at = s.at;
            }
            next
        }
    }

    struct CountingBackend {
        select_calls: usize,
        end_calls: usize,
        result: Result<SelectedTarget, SelectError>,
        end_outcome: EndOutcome,
        roots: HashMap<String, RootDescriptor>,
    }

    impl CountingBackend {
        fn with_error(err: SelectError) -> Self {
            Self {
                select_calls: 0,
                end_calls: 0,
                result: Err(err),
                end_outcome: EndOutcome::ExitedAfterTerm,
                roots: HashMap::new(),
            }
        }

        fn with_skipped(target: SelectedTarget) -> Self {
            Self {
                select_calls: 0,
                end_calls: 0,
                result: Ok(target),
                end_outcome: EndOutcome::Skipped,
                roots: HashMap::new(),
            }
        }
    }

    impl TargetBackend for CountingBackend {
        fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
            self.roots.insert(root.root_id.clone(), root);
            Ok(())
        }

        fn revoke(&mut self, root_id: &str) {
            self.roots.remove(root_id);
        }

        fn clear_roots(&mut self) {
            self.roots.clear();
        }

        fn active_root_count(&self) -> usize {
            self.roots.len()
        }

        fn select(&mut self, _budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
            self.select_calls += 1;
            self.result.clone()
        }

        fn end(
            &mut self,
            _target: &SelectedTarget,
            _hooks: &mut dyn ActionHooks,
        ) -> io::Result<EndOutcome> {
            self.end_calls += 1;
            Ok(self.end_outcome)
        }
    }

    fn low_sample(sec: u64, avail_mib: u64) -> Sample {
        Sample {
            at: Duration::from_secs(sec),
            memory: Some((6 * GIB, avail_mib * MIB)),
            pressure: None,
        }
    }

    fn make_root(id: &str, payload: Option<serde_json::Value>) -> RootDescriptor {
        RootDescriptor {
            root_id: id.into(),
            session_id: format!("sess-{id}"),
            owner_session_id: format!("sess-{id}"),
            run_generation: "gen-1".into(),
            boot_id: "boot-test".into(),
            pid: 1000,
            start_ticks: 55,
            kind: GuardRootKind::Cli,
            agent: Some("claude".into()),
            version: None,
            payload,
        }
    }

    fn handshake_and_sync<B: TargetBackend>(
        host: &mut UnixStream,
        runner: &mut GuardRunner<FakeSource, B>,
        mode: GuardMode,
    ) {
        write_frame(
            host,
            &HostMessage::Hello {
                version: PROTOCOL_VERSION,
                host_pid: std::process::id(),
                boot_id: "boot-test".into(),
            },
        )
        .unwrap();
        runner.drain_control();
        match read_frame::<_, GuardMessage>(host) {
            FrameRead::Message(GuardMessage::Ready { .. }) => {}
            other => panic!("expected Ready, got {other:?}"),
        }

        write_frame(
            host,
            &HostMessage::SyncSnapshot {
                revision: 1,
                mode,
                thresholds: ThresholdConfig::default(),
                roots: vec![make_root("root-1", None)],
            },
        )
        .unwrap();
        runner.drain_control();
        match read_frame::<_, GuardMessage>(host) {
            FrameRead::Message(GuardMessage::SyncAck { revision: 1, .. }) => {}
            other => panic!("expected SyncAck, got {other:?}"),
        }
    }

    fn drain_host_events(host: &mut UnixStream) -> Vec<EventRecord> {
        let _ = host.set_read_timeout(Some(Duration::from_millis(30)));
        let mut out = Vec::new();
        while let FrameRead::Message(msg) = read_frame::<_, GuardMessage>(host) {
            if let GuardMessage::Event { record } = msg {
                out.push(record);
            }
        }
        out
    }

    #[test]
    fn s6_notify_mode_throttles_across_incidents_within_5_minutes() {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let mut samples = Vec::new();
        // 事故 1：10..=13s 達標 -> 發出第 1 筆 NotifyOnly。
        for s in 10..=13 {
            samples.push(low_sample(s, 150));
        }
        // 恢復 30 秒：14..=45s。
        for s in 14..=45 {
            samples.push(low_sample(s, 2500));
        }
        // 事故 2（距第 1 筆提醒不足 5 分鐘）：46..=49s 達標 -> 不重複發 NotifyOnly。
        for s in 46..=49 {
            samples.push(low_sample(s, 150));
        }

        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            CountingBackend::with_error(SelectError::NoEligibleWork),
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Notify);
        while !runner.core.source.samples.is_empty() {
            runner.tick_once();
        }

        let events = drain_host_events(&mut host);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].stage, EventStage::NotifyOnly);
        assert_eq!(events[0].detail.as_deref(), Some("notifyOnlyMode"));
        assert_eq!(runner.backend.select_calls, 0);
        assert_eq!(runner.backend.end_calls, 0);
    }

    #[test]
    fn r1_no_candidate_rescans_on_new_incident_but_suppresses_repeat_notify_within_5_min() {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let mut samples = Vec::new();
        for s in 10..=13 {
            samples.push(low_sample(s, 150));
        }
        for s in 14..=45 {
            samples.push(low_sample(s, 2500));
        }
        for s in 46..=49 {
            samples.push(low_sample(s, 150));
        }

        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            CountingBackend::with_error(SelectError::NoEligibleWork),
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
        while !runner.core.source.samples.is_empty() {
            runner.tick_once();
        }

        let events = drain_host_events(&mut host);
        assert_eq!(runner.backend.select_calls, 2);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].stage, EventStage::NoCandidate);
    }

    #[test]
    fn s1_skipped_outcome_enters_backoff_without_rescanning_every_second() {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let samples: Vec<Sample> = (10..=25).map(|s| low_sample(s, 150)).collect();
        let target = SelectedTarget {
            root_id: "root-1".into(),
            session_id: "sess-1".into(),
            pid: 9999,
            start_ticks: 1,
            process_name: "worker".into(),
            rss_bytes: 512 * MIB,
        };
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            CountingBackend::with_skipped(target),
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
        for _ in 0..14 {
            runner.tick_once();
        }
        assert_eq!(
            runner.backend.select_calls, 1,
            "Skipped 之后应进入退避，10 个 tick 内只能扫描 1 次"
        );
        assert_eq!(runner.backend.end_calls, 1);
    }

    #[test]
    fn m2_unreadable_sample_or_memory_before_kill_cancels_escalation() {
        struct EscalationCheckBackend {
            roots: HashMap<String, RootDescriptor>,
            target: SelectedTarget,
            kill_sent: bool,
        }

        impl TargetBackend for EscalationCheckBackend {
            fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
                self.roots.insert(root.root_id.clone(), root);
                Ok(())
            }
            fn revoke(&mut self, root_id: &str) {
                self.roots.remove(root_id);
            }
            fn clear_roots(&mut self) {
                self.roots.clear();
            }
            fn active_root_count(&self) -> usize {
                self.roots.len()
            }
            fn select(&mut self, _budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
                Ok(self.target.clone())
            }
            fn end(
                &mut self,
                target: &SelectedTarget,
                hooks: &mut dyn ActionHooks,
            ) -> io::Result<EndOutcome> {
                if !hooks.is_authorized(&target.root_id, false) {
                    return Ok(EndOutcome::Skipped);
                }
                hooks.on_signal_sent(EndSignal::Term);
                if !hooks.is_authorized(&target.root_id, true) {
                    return Ok(EndOutcome::CancelledBeforeKill);
                }
                self.kill_sent = true;
                hooks.on_signal_sent(EndSignal::Kill);
                Ok(EndOutcome::ExitedAfterKill)
            }
        }

        // 測試兩種缺口：KILL 前 sample() 回 None，以及 sample().memory 回 None。
        for missing_sample in [
            None,
            Some(Sample {
                at: Duration::from_secs(14),
                memory: None,
                pressure: None,
            }),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let (mut host, guard_sock) = UnixStream::pair().unwrap();
            let samples = vec![
                Some(low_sample(10, 150)),
                Some(low_sample(11, 150)),
                Some(low_sample(12, 150)),
                Some(low_sample(13, 150)), // 觸發 WouldAct
                Some(low_sample(13, 150)), // 送 TERM 前新鮮水位檢查通過
                missing_sample,            // 升級 KILL 前讀不到樣本或水位 -> 必須取消
            ];
            let target = SelectedTarget {
                root_id: "root-1".into(),
                session_id: "sess-1".into(),
                pid: 4242,
                start_ticks: 9,
                process_name: "worker".into(),
                rss_bytes: 512 * MIB,
            };
            let backend = EscalationCheckBackend {
                roots: HashMap::new(),
                target,
                kill_sent: false,
            };
            let mut runner = GuardRunner::open(
                dir.path().to_path_buf(),
                guard_sock,
                None,
                Duration::from_millis(100),
                FakeSource::from_options("boot-test", samples),
                backend,
            )
            .unwrap();

            handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
            for _ in 0..4 {
                runner.tick_once();
            }
            let events = drain_host_events(&mut host);
            assert!(!runner.backend.kill_sent);
            assert!(events.iter().any(|e| e.stage == EventStage::TermSent));
            assert!(events.iter().any(|e| {
                e.stage == EventStage::Cancelled
                    && e.detail.as_deref() == Some("cancelledBeforeKill")
            }));
            assert!(!events.iter().any(|e| e.stage == EventStage::KillSent));
        }
    }

    #[test]
    fn s7_corrupt_state_file_starts_conservatively_with_cooldown_and_exhausted_budget() {
        let dir = tempfile::tempdir().unwrap();
        let gdir = guard_dir(dir.path());
        fs::create_dir_all(&gdir).unwrap();
        fs::write(gdir.join(STATE_FILE_NAME), b"{corrupt json").unwrap();

        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        // t=10..=15 應受 60 秒保守冷卻阻擋，之後 t=70..=75 預算視為已用完轉只提醒，絕不掃描動作。
        let mut samples = Vec::new();
        for s in 10..=15 {
            samples.push(low_sample(s, 150));
        }
        for s in 70..=75 {
            samples.push(low_sample(s, 150));
        }
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            CountingBackend::with_error(SelectError::NoEligibleWork),
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
        while !runner.core.source.samples.is_empty() {
            runner.tick_once();
        }
        let events = drain_host_events(&mut host);
        assert_eq!(runner.backend.select_calls, 0);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].stage, EventStage::NotifyOnly);
        assert_eq!(events[0].detail.as_deref(), Some("actionBudgetExhausted"));
    }

    #[test]
    fn s8_chunked_sync_handles_256_roots_with_large_evidence_within_frame_cap() {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", vec![]),
            CountingBackend::with_error(SelectError::NoEligibleWork),
        )
        .unwrap();

        write_frame(
            &mut host,
            &HostMessage::Hello {
                version: PROTOCOL_VERSION,
                host_pid: std::process::id(),
                boot_id: "boot-test".into(),
            },
        )
        .unwrap();
        runner.drain_control();
        assert!(matches!(
            read_frame::<_, GuardMessage>(&mut host),
            FrameRead::Message(GuardMessage::Ready { .. })
        ));

        // 構造 256 筆每筆攜帶約 1 KiB StartupRoot 證據的根清單。
        let evidence = serde_json::json!({
            "exe": "/usr/local/bin/claude-code-binary-example",
            "cgroup": "/system.slice/tap-code.service/session-very-long-name",
            "mntNs": 4026531840u64,
            "pidNs": 4026531836u64,
            "uid": 1000u32,
            "padding": "x".repeat(768),
        });
        let all_roots: Vec<RootDescriptor> = (0..MAX_SYNC_ROOTS)
            .map(|i| make_root(&format!("root-{i:03}"), Some(evidence.clone())))
            .collect();

        write_frame(
            &mut host,
            &HostMessage::SyncBegin {
                revision: 1,
                mode: GuardMode::Auto,
                thresholds: ThresholdConfig::default(),
                total_roots: all_roots.len(),
            },
        )
        .unwrap();

        let mut chunk = Vec::new();
        let mut chunk_bytes = 0usize;
        let mut chunks_sent = 0usize;
        for root in all_roots {
            let item_bytes = serde_json::to_vec(&root).unwrap().len();
            if !chunk.is_empty() && chunk_bytes + item_bytes > SYNC_CHUNK_TARGET_BYTES {
                let msg = HostMessage::SyncRootsChunk {
                    revision: 1,
                    roots: std::mem::take(&mut chunk),
                };
                assert!(serde_json::to_vec(&msg).unwrap().len() <= MAX_FRAME_BYTES);
                write_frame(&mut host, &msg).unwrap();
                runner.drain_control();
                chunks_sent += 1;
                chunk_bytes = 0;
            }
            chunk_bytes += item_bytes;
            chunk.push(root);
        }
        if !chunk.is_empty() {
            let msg = HostMessage::SyncRootsChunk {
                revision: 1,
                roots: chunk,
            };
            assert!(serde_json::to_vec(&msg).unwrap().len() <= MAX_FRAME_BYTES);
            write_frame(&mut host, &msg).unwrap();
            runner.drain_control();
            chunks_sent += 1;
        }
        assert!(chunks_sent >= 2, "256 笔带证据根清单应自动分成多批传输");

        write_frame(&mut host, &HostMessage::SyncEnd { revision: 1 }).unwrap();
        runner.drain_control();
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(GuardMessage::SyncAck {
                revision: 1,
                active_roots,
                ..
            }) => {
                assert_eq!(active_roots, MAX_SYNC_ROOTS);
            }
            other => panic!("预期分段同步完成后收到 SyncAck，实际：{other:?}"),
        }
        assert_eq!(runner.backend.active_root_count(), MAX_SYNC_ROOTS);
    }

    #[test]
    fn revision_gap_disables_authorization_until_full_resync() {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let samples: Vec<Sample> = (10..=20).map(|s| low_sample(s, 150)).collect();
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            CountingBackend::with_error(SelectError::NoEligibleWork),
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
        write_frame(
            &mut host,
            &HostMessage::RevokeRoot {
                revision: 3,
                root_id: "root-1".into(),
            },
        )
        .unwrap();
        runner.drain_control();
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(GuardMessage::Error { code, .. }) => {
                assert_eq!(code, "revision_gap");
            }
            other => panic!("expected revision_gap error, got {other:?}"),
        }
        for _ in 0..8 {
            runner.tick_once();
        }
        assert_eq!(runner.backend.select_calls, 0);
    }

    #[test]
    fn n3_same_root_new_generation_before_term_is_rejected_and_skipped() {
        /// 在 `end()` 詢問 TERM 授權前模擬收到同一 `root_id` 的新世代 `UpsertRoot`。
        struct MidTermRootSwapBackend {
            roots: HashMap<String, RootDescriptor>,
            target: SelectedTarget,
            host: Option<UnixStream>,
            term_sent: bool,
        }

        impl TargetBackend for MidTermRootSwapBackend {
            fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
                self.roots.insert(root.root_id.clone(), root);
                Ok(())
            }
            fn revoke(&mut self, root_id: &str) {
                self.roots.remove(root_id);
            }
            fn clear_roots(&mut self) {
                self.roots.clear();
            }
            fn active_root_count(&self) -> usize {
                self.roots.len()
            }
            fn select(&mut self, _budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
                Ok(self.target.clone())
            }
            fn end(
                &mut self,
                target: &SelectedTarget,
                hooks: &mut dyn ActionHooks,
            ) -> io::Result<EndOutcome> {
                // 在送出 TERM 前，後端送出同一個 root_id 但不同 pid 與 run_generation 的新根。
                if let Some(host) = self.host.as_mut() {
                    let mut newer = make_root(&target.root_id, None);
                    newer.pid = 2000;
                    newer.start_ticks = 999;
                    newer.run_generation = "gen-2-new".into();
                    write_frame(
                        host,
                        &HostMessage::UpsertRoot {
                            revision: 2,
                            root: newer,
                        },
                    )
                    .unwrap();
                }
                if !hooks.is_authorized(&target.root_id, false) {
                    return Ok(EndOutcome::Skipped);
                }
                self.term_sent = true;
                hooks.on_signal_sent(EndSignal::Term);
                Ok(EndOutcome::ExitedAfterTerm)
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let samples = vec![
            low_sample(10, 150),
            low_sample(11, 150),
            low_sample(12, 150),
            low_sample(13, 150), // 達標
            low_sample(13, 150), // 備用新鮮樣本
        ];
        let target = SelectedTarget {
            root_id: "root-1".into(),
            session_id: "sess-root-1".into(),
            pid: 4242,
            start_ticks: 9,
            process_name: "worker".into(),
            rss_bytes: 512 * MIB,
        };
        let host_for_backend = host.try_clone().unwrap();
        let backend = MidTermRootSwapBackend {
            roots: HashMap::new(),
            target,
            host: Some(host_for_backend),
            term_sent: false,
        };
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(100),
            FakeSource::from_samples("boot-test", samples),
            backend,
        )
        .unwrap();

        handshake_and_sync(&mut host, &mut runner, GuardMode::Auto);
        for _ in 0..4 {
            runner.tick_once();
        }
        assert!(
            !runner.backend.term_sent,
            "N3：送 TERM 前同一根已换代，绝不能放行 SIGTERM"
        );
        // 核對動作結束後 backend 確實收到並套用了新世代根。
        assert_eq!(runner.backend.roots["root-1"].run_generation, "gen-2-new");
        let events = drain_host_events(&mut host);
        assert!(!events.iter().any(|e| e.stage == EventStage::TermSent));
        assert!(events.iter().any(|e| {
            e.stage == EventStage::Cancelled && e.detail.as_deref() == Some("skippedBeforeTerm")
        }));
    }
}
