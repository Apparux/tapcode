//! 內建記憶體保護步驟③（guard 生命週期、控制通道、單例鎖與事件檔）整合測試。
//!
//! 全部情境透過注入假樣本、僅提醒模式或受控測試小程序驗證，絕不製造真實記憶體壓力；
//! 所有啟動的子程序與保管程序皆以 RAII 守衛確保成功或失敗都會完整回收，輪詢期限統一 30 秒。
#![cfg(target_os = "linux")]

use crate::common;

use std::{
    collections::{HashMap, HashSet, VecDeque},
    fs,
    io::{self, BufRead, BufReader},
    os::unix::{
        fs::symlink,
        io::{AsRawFd, RawFd},
        net::UnixStream,
        process::{CommandExt, ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use tap_code_server::{
    harness::cli::{GuardArgv, LaunchEvidence},
    memory_guard::{
        daemon::{
            root_to_descriptor, ActionHooks, EndOutcome, EndSignal, GuardRunner, SampleSource,
            ScanBudget, SelectError, SelectedTarget, TargetBackend, TargetsBackend,
            MIN_ACTION_EVENT_SLOTS,
        },
        policy::{MemoryGuardPolicy, Sample},
        protocol::{
            read_frame, write_frame, EventRecord, EventStage, FrameRead, GuardMessage, GuardMode,
            GuardRootKind, HostMessage, RootDescriptor, ThresholdConfig, PROTOCOL_VERSION,
        },
        store::{guard_dir, save_policy_state, EventLog, EVENTS_FILE_NAME, MAX_UNACKED_EVENTS},
        supervisor::{GuardSupervisor, SupervisorConfig},
        sync::{collect_root_descriptors, spawn_for},
        targets::{
            Identity, LaunchProof, NoTarget, Process, Processes, Root, RootKind, Signal,
            StartupRoot, MIN_RSS,
        },
    },
    native::Native,
    sessions::{Launch, Manager},
    storage::Store,
    system::{
        self,
        guard::{self as sys_guard, PidFd},
    },
};

const GIB: u64 = 1024 * 1024 * 1024;
const MIB: u64 = 1024 * 1024;
/// 測試輪詢統一上限 30 秒。
const POLL_TIMEOUT: Duration = Duration::from_secs(30);
/// 測試環境平行跑整套測試時拉長握手逾時，避免假性失敗。
const TEST_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

fn server_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_tap-code-server"))
}

fn wait_for(mut pred: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + POLL_TIMEOUT;
    while Instant::now() < deadline {
        if pred() {
            return true;
        }
        thread::sleep(Duration::from_millis(25));
    }
    pred()
}

/// RAII 子程序守衛：測試結束或 panic 時強制回收子程序，絕不留孤兒。
struct ChildGuard {
    child: Child,
}

impl ChildGuard {
    fn new(child: Child) -> Self {
        Self { child }
    }

    fn pid(&self) -> u32 {
        self.child.id()
    }

    fn try_wait(&mut self) -> io::Result<Option<std::process::ExitStatus>> {
        self.child.try_wait()
    }

    /// 以 `try_wait()` 判定程序真正存活（排除殭屍程序）。
    fn is_running(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

/// 啟動忽略 `SIGTERM` 的單一受控測試小程序，並透過 stdout 同步等待 `trap '' TERM` 確實生效。
fn spawn_term_ignoring_child() -> ChildGuard {
    let mut child = Command::new("/bin/sh")
        .args(["-c", "trap '' TERM; printf 'ready\\n'; exec sleep 60"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut line = String::new();
    let n = reader.read_line(&mut line).unwrap();
    assert!(
        n > 0 && line.trim() == "ready",
        "测试小程序未就绪：{line:?}"
    );
    let mut guard = ChildGuard::new(child);
    assert!(guard.is_running(), "测试小程序启动后意外退出");
    guard
}

/// 啟動一個真實的 `tap-code-server guard` 子程序，回傳子程序守衛與主機端 socket。
fn spawn_raw_guard(data_dir: &Path, parent_pid: Option<u32>) -> (ChildGuard, UnixStream) {
    let (parent_sock, child_sock) = UnixStream::pair().unwrap();
    let _ = parent_sock.set_read_timeout(Some(Duration::from_secs(2)));
    let _ = parent_sock.set_write_timeout(Some(Duration::from_secs(2)));
    let child_fd: RawFd = child_sock.as_raw_fd();

    let mut cmd = Command::new(server_bin());
    cmd.arg("--data-dir")
        .arg(data_dir)
        .arg("guard")
        .arg("--control-fd")
        .arg(child_fd.to_string())
        .arg("--tick-ms")
        .arg("50")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if let Some(ppid) = parent_pid {
        cmd.arg("--parent-pid").arg(ppid.to_string());
    }
    // SAFETY: 僅清除傳遞給子程序的單一控制通道 FD 的 CLOEXEC 標誌。
    unsafe {
        cmd.pre_exec(move || {
            if libc::fcntl(child_fd, libc::F_SETFD, 0) == -1 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let child = cmd.spawn().unwrap();
    drop(child_sock);
    (ChildGuard::new(child), parent_sock)
}

fn test_supervisor_config(data_dir: PathBuf, mode: GuardMode) -> SupervisorConfig {
    let mut cfg = SupervisorConfig::new(data_dir, server_bin());
    cfg.mode = mode;
    cfg.tick_ms = 50;
    cfg.handshake_timeout = TEST_HANDSHAKE_TIMEOUT;
    cfg.persist_event = Some(Arc::new(|_, _| Ok(())));
    cfg
}

struct FakeSource {
    boot_id: String,
    samples: VecDeque<Sample>,
    last_at: Duration,
    fallback: Sample,
}

impl FakeSource {
    fn new(boot_id: &str, samples: Vec<Sample>, fallback: Sample) -> Self {
        Self {
            boot_id: boot_id.into(),
            samples: samples.into(),
            last_at: Duration::ZERO,
            fallback,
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
        if let Some(next) = self.samples.pop_front() {
            self.last_at = next.at;
            Some(next)
        } else {
            Some(self.fallback)
        }
    }
}

fn critical_sample(sec: u64) -> Sample {
    Sample {
        at: Duration::from_secs(sec),
        memory: Some((6 * GIB, 150 * MIB)),
        pressure: None,
    }
}

fn recovered_sample(sec: u64) -> Sample {
    Sample {
        at: Duration::from_secs(sec),
        memory: Some((6 * GIB, 2500 * MIB)),
        pressure: None,
    }
}

fn sample_root(root_id: &str, pid: u32) -> RootDescriptor {
    RootDescriptor {
        root_id: root_id.into(),
        session_id: "sess-test".into(),
        owner_session_id: "sess-test".into(),
        run_generation: "gen-1".into(),
        boot_id: "boot-test".into(),
        pid,
        start_ticks: 100,
        kind: GuardRootKind::Cli,
        agent: Some("claude".into()),
        version: None,
        payload: None,
    }
}

fn make_event(id: &str, action_id: &str, stage: EventStage, ms: u64) -> EventRecord {
    EventRecord {
        event_id: id.into(),
        incident_id: "boot-test:1".into(),
        action_id: Some(action_id.into()),
        stage,
        boot_id: "boot-test".into(),
        at_boottime_ms: ms,
        at_unix_ms: 1_700_000_000_000 + ms,
        trigger_path: Some("criticalLowAvailable".into()),
        total_bytes: 6 * GIB,
        available_bytes: 150 * MIB,
        low_watermark_bytes: 480 * MIB,
        session_id: Some("sess-test".into()),
        pid: Some(4242),
        start_ticks: Some(77),
        process_name: Some("worker".into()),
        rss_bytes: Some(512 * MIB),
        after_kill: None,
        detail: None,
    }
}

/// 附帶跨執行緒共享計數器與根集合快照的假後端。
struct ObservableBackend {
    roots: HashMap<String, RootDescriptor>,
    shared_roots: Arc<Mutex<HashSet<String>>>,
    target: Option<SelectedTarget>,
    select_calls: Arc<AtomicUsize>,
    end_calls: Arc<AtomicUsize>,
}

impl ObservableBackend {
    fn new(
        target: Option<SelectedTarget>,
    ) -> (
        Self,
        Arc<AtomicUsize>,
        Arc<AtomicUsize>,
        Arc<Mutex<HashSet<String>>>,
    ) {
        let select_calls = Arc::new(AtomicUsize::new(0));
        let end_calls = Arc::new(AtomicUsize::new(0));
        let shared_roots = Arc::new(Mutex::new(HashSet::new()));
        (
            Self {
                roots: HashMap::new(),
                shared_roots: Arc::clone(&shared_roots),
                target,
                select_calls: Arc::clone(&select_calls),
                end_calls: Arc::clone(&end_calls),
            },
            select_calls,
            end_calls,
            shared_roots,
        )
    }

    fn sync_shared(&self) {
        let mut guard = self.shared_roots.lock().unwrap();
        guard.clear();
        guard.extend(self.roots.keys().cloned());
    }
}

impl TargetBackend for ObservableBackend {
    fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
        self.roots.insert(root.root_id.clone(), root);
        self.sync_shared();
        Ok(())
    }

    fn revoke(&mut self, root_id: &str) {
        self.roots.remove(root_id);
        self.sync_shared();
    }

    fn clear_roots(&mut self) {
        self.roots.clear();
        self.sync_shared();
    }

    fn active_root_count(&self) -> usize {
        self.roots.len()
    }

    fn select(&mut self, _budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
        self.select_calls.fetch_add(1, Ordering::SeqCst);
        self.target.clone().ok_or(SelectError::NoEligibleWork)
    }

    fn end(
        &mut self,
        target: &SelectedTarget,
        hooks: &mut dyn ActionHooks,
    ) -> io::Result<EndOutcome> {
        self.end_calls.fetch_add(1, Ordering::SeqCst);
        if !hooks.is_authorized(&target.root_id, false) {
            return Ok(EndOutcome::Skipped);
        }
        hooks.on_signal_sent(EndSignal::Term);
        Ok(EndOutcome::ExitedAfterTerm)
    }
}

/// 對單一測試小程序執行真實分階段 TERM → 等待寬限（期間即時核對授權）→ KILL 的測試後端。
struct RealStagedBackend {
    roots: HashMap<String, RootDescriptor>,
    shared_roots: Arc<Mutex<HashSet<String>>>,
    target: SelectedTarget,
    grace: Duration,
    last_outcome: Arc<Mutex<Option<EndOutcome>>>,
}

impl RealStagedBackend {
    fn new(
        target: SelectedTarget,
        grace: Duration,
    ) -> (
        Self,
        Arc<Mutex<HashSet<String>>>,
        Arc<Mutex<Option<EndOutcome>>>,
    ) {
        let shared_roots = Arc::new(Mutex::new(HashSet::new()));
        let last_outcome = Arc::new(Mutex::new(None));
        (
            Self {
                roots: HashMap::new(),
                shared_roots: Arc::clone(&shared_roots),
                target,
                grace,
                last_outcome: Arc::clone(&last_outcome),
            },
            shared_roots,
            last_outcome,
        )
    }

    fn sync_shared(&self) {
        let mut g = self.shared_roots.lock().unwrap();
        g.clear();
        g.extend(self.roots.keys().cloned());
    }
}

impl TargetBackend for RealStagedBackend {
    fn register(&mut self, root: RootDescriptor) -> Result<(), SelectError> {
        self.roots.insert(root.root_id.clone(), root);
        self.sync_shared();
        Ok(())
    }

    fn revoke(&mut self, root_id: &str) {
        self.roots.remove(root_id);
        self.sync_shared();
    }

    fn clear_roots(&mut self) {
        self.roots.clear();
        self.sync_shared();
    }

    fn active_root_count(&self) -> usize {
        self.roots.len()
    }

    fn select(&mut self, _budget: ScanBudget) -> Result<SelectedTarget, SelectError> {
        if self.roots.contains_key(&self.target.root_id) {
            Ok(self.target.clone())
        } else {
            Err(SelectError::NoVerifiedRoot)
        }
    }

    fn end(
        &mut self,
        target: &SelectedTarget,
        hooks: &mut dyn ActionHooks,
    ) -> io::Result<EndOutcome> {
        if !hooks.is_authorized(&target.root_id, false) {
            *self.last_outcome.lock().unwrap() = Some(EndOutcome::Skipped);
            return Ok(EndOutcome::Skipped);
        }
        // SAFETY: 對本測試啟動的單一受控小程序發送 SIGTERM。
        unsafe {
            libc::kill(target.pid as libc::pid_t, libc::SIGTERM);
        }
        hooks.on_signal_sent(EndSignal::Term);

        let deadline = Instant::now() + self.grace;
        while Instant::now() < deadline {
            if !hooks.is_authorized(&target.root_id, true) {
                *self.last_outcome.lock().unwrap() = Some(EndOutcome::CancelledBeforeKill);
                return Ok(EndOutcome::CancelledBeforeKill);
            }
            thread::sleep(Duration::from_millis(20));
        }

        if !hooks.is_authorized(&target.root_id, true) {
            *self.last_outcome.lock().unwrap() = Some(EndOutcome::CancelledBeforeKill);
            return Ok(EndOutcome::CancelledBeforeKill);
        }
        // SAFETY: 授權仍有效且寬限已滿時才升級 SIGKILL。
        unsafe {
            libc::kill(target.pid as libc::pid_t, libc::SIGKILL);
        }
        hooks.on_signal_sent(EndSignal::Kill);
        *self.last_outcome.lock().unwrap() = Some(EndOutcome::ExitedAfterKill);
        Ok(EndOutcome::ExitedAfterKill)
    }
}

#[test]
fn two_guards_compete_for_singleton_lock_only_one_succeeds() {
    let dir = tempfile::tempdir().unwrap();
    let cfg = test_supervisor_config(dir.path().to_path_buf(), GuardMode::Notify);

    let first = GuardSupervisor::start(cfg.clone());
    assert!(
        wait_for(|| {
            let st = first.status();
            st.running && st.synced && st.guard_pid.is_some()
        }),
        "第一个守护程序未在预期时间内启动并完成同步：{:?}",
        first.status()
    );
    let first_pid = first.status().guard_pid.unwrap();

    // 啟動第二個真實 guard 搶同一資料目錄單例鎖：應透過通道回報 already_locked 並立即非 0 退出。
    let (mut second, mut second_sock) = spawn_raw_guard(dir.path(), Some(std::process::id()));
    match read_frame::<_, GuardMessage>(&mut second_sock) {
        FrameRead::Message(GuardMessage::Error { code, .. }) => {
            assert_eq!(code, "already_locked");
        }
        other => panic!("抢锁失败应回报 already_locked 错误，实际：{other:?}"),
    }
    let mut second_status = None;
    assert!(
        wait_for(|| {
            if let Ok(Some(st)) = second.try_wait() {
                second_status = Some(st);
                return true;
            }
            false
        }),
        "第二个抢锁的守护程序未立即退出"
    );
    assert!(
        !second_status.unwrap().success(),
        "第二个抢锁的守护程序不应成功退出"
    );
    assert!(system::alive(first_pid));
    assert!(first.status().running);

    // 關閉第一個守護程序釋放鎖後，新守護程序必須能順利接手。
    first.shutdown();
    assert!(wait_for(|| !system::alive(first_pid)));

    let third = GuardSupervisor::start(cfg);
    assert!(wait_for(|| {
        let st = third.status();
        st.running && st.synced
    }));
    third.shutdown();
}

#[test]
fn d1_s10_sync_slow_host_and_channel_close_behaviors() {
    // 1) 未完成同步：即使樣本達標，select 與 end 計數必須嚴格為 0。
    {
        let dir = tempfile::tempdir().unwrap();
        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let target = SelectedTarget {
            root_id: "root-1".into(),
            session_id: "sess-test".into(),
            pid: 999999,
            start_ticks: 1,
            process_name: "dummy".into(),
            rss_bytes: 512 * MIB,
        };
        let (backend, select_calls, end_calls, _) = ObservableBackend::new(Some(target));
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(50),
            FakeSource::new(
                "boot-test",
                (10..=16).map(critical_sample).collect(),
                critical_sample(20),
            ),
            backend,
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
        for _ in 0..6 {
            runner.tick_once();
        }
        assert_eq!(select_calls.load(Ordering::SeqCst), 0);
        assert_eq!(end_calls.load(Ordering::SeqCst), 0);

        // 2) 完成同步後，即使後端回應緩慢未讀 ACK（通道仍連著），guard 仍照常繼續動作。
        write_frame(
            &mut host,
            &HostMessage::SyncSnapshot {
                revision: 1,
                mode: GuardMode::Auto,
                thresholds: ThresholdConfig::default(),
                roots: vec![sample_root("root-1", 1000)],
            },
        )
        .unwrap();
        runner.drain_control();
        // 刻意不從 host 端讀取 Ready / SyncAck / Event，也不回任何 EventAck，模擬高壓卡頓後端。
        for _ in 0..6 {
            runner.tick_once();
        }
        assert_eq!(
            select_calls.load(Ordering::SeqCst),
            1,
            "D1：同步完成且通道仍连着时，后端回应慢不应阻断 guard 动作"
        );
        assert_eq!(end_calls.load(Ordering::SeqCst), 1);

        // 關閉後端通道後，立即收斂不再動作（平行測試同時 fork 時等待對端引用完全釋放）。
        drop(host);
        assert!(
            wait_for(|| {
                runner.drain_control();
                runner.should_stop()
            }),
            "关闭后端控制通道后守护程序应立即收敛停止"
        );
    }

    // 3) TERM 寬限期間關閉控制通道（drop(host)）-> 立刻取消升級 KILL，小程序仍活著。
    {
        let dir = tempfile::tempdir().unwrap();
        let mut victim = spawn_term_ignoring_child();
        let victim_pid = victim.pid();

        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let _ = host.set_read_timeout(Some(Duration::from_secs(5)));
        let target = SelectedTarget {
            root_id: "root-victim".into(),
            session_id: "sess-victim".into(),
            pid: victim_pid,
            start_ticks: 1,
            process_name: "sh".into(),
            rss_bytes: 512 * MIB,
        };
        let (backend, _, last_outcome) = RealStagedBackend::new(target, Duration::from_secs(3));
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(40),
            FakeSource::new(
                "boot-test",
                (10..=16).map(critical_sample).collect(),
                critical_sample(20),
            ),
            backend,
        )
        .unwrap();

        let guard_thread = thread::spawn(move || {
            let _ = runner.run();
        });

        write_frame(
            &mut host,
            &HostMessage::Hello {
                version: PROTOCOL_VERSION,
                host_pid: std::process::id(),
                boot_id: "boot-test".into(),
            },
        )
        .unwrap();
        assert!(matches!(
            read_frame::<_, GuardMessage>(&mut host),
            FrameRead::Message(GuardMessage::Ready { .. })
        ));
        write_frame(
            &mut host,
            &HostMessage::SyncSnapshot {
                revision: 1,
                mode: GuardMode::Auto,
                thresholds: ThresholdConfig::default(),
                roots: vec![sample_root("root-victim", victim_pid)],
            },
        )
        .unwrap();
        assert!(matches!(
            read_frame::<_, GuardMessage>(&mut host),
            FrameRead::Message(GuardMessage::SyncAck { revision: 1, .. })
        ));

        // 收到 TermSent 後直接斷開通道，模擬後端當機。
        let mut saw_term = false;
        let deadline = Instant::now() + POLL_TIMEOUT;
        while Instant::now() < deadline && !saw_term {
            if let FrameRead::Message(GuardMessage::Event { record }) =
                read_frame::<_, GuardMessage>(&mut host)
            {
                if record.stage == EventStage::TermSent {
                    saw_term = true;
                }
            }
        }
        assert!(saw_term, "未收到 TermSent 事件");
        drop(host);
        guard_thread.join().unwrap();

        assert_eq!(
            *last_outcome.lock().unwrap(),
            Some(EndOutcome::CancelledBeforeKill),
            "TERM 宽限期间通道中断应立刻取消升级 SIGKILL"
        );
        assert!(
            victim.is_running(),
            "通道中断取消升级 KILL 后，受控小程序应仍存活"
        );
        // 核對事件檔中沒有 KillSent。
        let log = EventLog::open(dir.path()).unwrap();
        assert!(!log
            .unacked()
            .iter()
            .any(|e| e.stage == EventStage::KillSent));
    }

    // 4) 真實 guard 子程序在後端關閉控制通道後於期限內收斂退出，不留孤兒。
    let dir = tempfile::tempdir().unwrap();
    let (mut child, mut host) = spawn_raw_guard(dir.path(), Some(std::process::id()));
    write_frame(
        &mut host,
        &HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: std::process::id(),
            boot_id: "boot-test".into(),
        },
    )
    .unwrap();
    match read_frame::<_, GuardMessage>(&mut host) {
        FrameRead::Message(GuardMessage::Ready { .. }) => {}
        other => panic!("预期收到 Ready，实际收到：{other:?}"),
    }
    drop(host);
    assert!(
        wait_for(|| matches!(child.try_wait(), Ok(Some(_)))),
        "控制通道中断后守护程序未收敛退出"
    );
}

#[test]
fn m1_root_changes_during_term_grace_cancel_kill_and_sync_to_backend() {
    let dir = tempfile::tempdir().unwrap();
    let mut victim = spawn_term_ignoring_child();
    let victim_pid = victim.pid();

    let (mut host, guard_sock) = UnixStream::pair().unwrap();
    let _ = host.set_read_timeout(Some(Duration::from_secs(5)));
    let target = SelectedTarget {
        root_id: "root-victim".into(),
        session_id: "sess-victim".into(),
        pid: victim_pid,
        start_ticks: 1,
        process_name: "sh".into(),
        rss_bytes: 512 * MIB,
    };
    let (backend, shared_roots, last_outcome) =
        RealStagedBackend::new(target, Duration::from_secs(3));
    let mut runner = GuardRunner::open(
        dir.path().to_path_buf(),
        guard_sock,
        None,
        Duration::from_millis(40),
        FakeSource::new(
            "boot-test",
            (10..=16).map(critical_sample).collect(),
            critical_sample(20),
        ),
        backend,
    )
    .unwrap();

    let guard_thread = thread::spawn(move || {
        let _ = runner.run();
    });

    write_frame(
        &mut host,
        &HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: std::process::id(),
            boot_id: "boot-test".into(),
        },
    )
    .unwrap();
    assert!(matches!(
        read_frame::<_, GuardMessage>(&mut host),
        FrameRead::Message(GuardMessage::Ready { .. })
    ));

    write_frame(
        &mut host,
        &HostMessage::SyncSnapshot {
            revision: 1,
            mode: GuardMode::Auto,
            thresholds: ThresholdConfig::default(),
            roots: vec![
                sample_root("root-victim", victim_pid),
                sample_root("root-old", 2000),
            ],
        },
    )
    .unwrap();
    assert!(matches!(
        read_frame::<_, GuardMessage>(&mut host),
        FrameRead::Message(GuardMessage::SyncAck {
            revision: 1,
            active_roots: 2,
            ..
        })
    ));

    let mut saw_term = false;
    let mut saw_ack_2 = false;
    let mut saw_ack_3 = false;
    let mut saw_cancelled = false;
    let mut saw_kill = false;

    let deadline = Instant::now() + POLL_TIMEOUT;
    while Instant::now() < deadline && !(saw_ack_2 && saw_ack_3 && saw_cancelled) {
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(GuardMessage::Event { record }) => {
                let event_id = record.event_id.clone();
                let _ = write_frame(&mut host, &HostMessage::EventAck { event_id });
                match record.stage {
                    EventStage::TermSent if !saw_term => {
                        saw_term = true;
                        // 動作寬限期間同時新增 root-new 並撤銷 root-old。
                        write_frame(
                            &mut host,
                            &HostMessage::UpsertRoot {
                                revision: 2,
                                root: sample_root("root-new", 3000),
                            },
                        )
                        .unwrap();
                        write_frame(
                            &mut host,
                            &HostMessage::RevokeRoot {
                                revision: 3,
                                root_id: "root-old".into(),
                            },
                        )
                        .unwrap();
                    }
                    EventStage::KillSent => saw_kill = true,
                    EventStage::Cancelled => saw_cancelled = true,
                    _ => {}
                }
            }
            FrameRead::Message(GuardMessage::RootAck {
                revision: 2,
                active_roots: 3,
            }) => saw_ack_2 = true,
            FrameRead::Message(GuardMessage::RootAck {
                revision: 3,
                active_roots: 2,
            }) => saw_ack_3 = true,
            FrameRead::Message(_) | FrameRead::WouldBlock => {}
            other => panic!("等待根变更与取消确认异常：{other:?}"),
        }
    }

    assert!(saw_term && saw_ack_2 && saw_ack_3 && saw_cancelled);
    assert!(!saw_kill, "动作期间根清单变更必须保守取消 SIGKILL 升级");
    assert_eq!(
        *last_outcome.lock().unwrap(),
        Some(EndOutcome::CancelledBeforeKill)
    );
    assert!(victim.is_running(), "取消升级 KILL 后受控小程序应仍存活");

    // 動作結束後立即核對 TargetBackend 實際持有的根集合與後端完全一致。
    assert!(
        wait_for(|| {
            let roots = shared_roots.lock().unwrap();
            roots.len() == 2 && roots.contains("root-victim") && roots.contains("root-new")
        }),
        "动作结束后 TargetBackend 的根清单未与后端保持一致：{:?}",
        shared_roots.lock().unwrap()
    );

    let _ = write_frame(&mut host, &HostMessage::Shutdown);
    drop(host);
    guard_thread.join().unwrap();
}

#[test]
fn backend_restart_hands_over_to_new_guard_without_affecting_holder() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let _cleanup = common::HolderReaper::new(&data);
    _cleanup.watch_dir(dir.path());
    let store = Arc::new(Store::open(&data).unwrap());
    let project = store
        .add_project("测试项目", dir.path().to_str().unwrap())
        .unwrap()
        .id;

    let make_manager = || {
        let native = Native::new(dir.path().join("claude"), dir.path().join("codex"))
            .with_search(None, std::env::var_os("PATH"));
        Manager::new(data.join("replay"), Arc::clone(&store), Arc::new(native))
            .with_holder(server_bin())
    };

    // 啟動第一個後端與真實受保管會話（holder）。
    let first_mgr = make_manager();
    let session_id = first_mgr
        .create(Launch {
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            project_id: project,
            agent: "shell".into(),
            args: vec![],
            title: None,
            cols: Some(80),
            rows: Some(24),
            initial_prompt: None,
            replaces: None,
            worktree: None,
            fork_of: None,
            parent: None,
            compare: None,
            profile: None,
            ..Default::default()
        })
        .unwrap()
        .id;
    let shell_pid = first_mgr.find(&session_id).unwrap().pid.unwrap();
    assert!(system::alive(shell_pid));

    // 整合注意：測試啟動真實 guard 執行檔時採「仅提醒」模式（Notify），
    // 確保未來接入步驟②後不會因測試機真實壓力觸發自動結束。
    let boot = system::boot_id().unwrap_or_else(|| "boot-test".into());
    let mut policy = MemoryGuardPolicy::with_defaults();
    policy.commit_action(Duration::from_secs(100));
    save_policy_state(&data, &policy.export_state(boot, Duration::from_secs(120))).unwrap();

    let cfg1 = test_supervisor_config(data.clone(), GuardMode::Notify);
    let guard1 = GuardSupervisor::start(cfg1);
    assert!(wait_for(|| {
        let st = guard1.status();
        st.running && st.synced
    }));
    let pid1 = guard1.status().guard_pid.unwrap();
    guard1
        .upsert_root(sample_root("root-shell", shell_pid))
        .unwrap();

    // 模擬後端停機（只收斂 guard 與斷開 holder 連線，不殺 holder）。
    guard1.shutdown();
    first_mgr.shutdown();
    drop(first_mgr);
    assert!(
        wait_for(|| !system::alive(pid1)),
        "旧守护程序未随后端停机退出"
    );
    assert!(
        system::alive(shell_pid),
        "后端与守护程序停机不应影响 holder 保管中的会话进程"
    );

    // 模擬重啟前磁碟留下未確認事件，接著啟動新後端與新 guard 接手。
    {
        let mut log = EventLog::open(&data).unwrap();
        log.append(make_event("ev-handover", "act-h", EventStage::Exited, 500))
            .unwrap();
    }

    let second_mgr = make_manager();
    let attached = second_mgr.reattach();
    assert!(
        attached.iter().any(|id| id == &session_id),
        "新后端未接回原有受保管会话"
    );

    let received = Arc::new(Mutex::new(Vec::<EventRecord>::new()));
    let received_cb = Arc::clone(&received);
    let mut cfg2 = test_supervisor_config(data.clone(), GuardMode::Notify);
    cfg2.on_event = Some(Arc::new(move |rec| {
        received_cb.lock().unwrap().push(rec);
    }));
    let guard2 = GuardSupervisor::start(cfg2);
    assert!(wait_for(|| {
        let st = guard2.status();
        st.running && st.synced && st.guard_pid.is_some()
    }));
    let pid2 = guard2.status().guard_pid.unwrap();
    assert_ne!(pid1, pid2);

    assert!(
        wait_for(|| {
            received
                .lock()
                .unwrap()
                .iter()
                .any(|e| e.event_id == "ev-handover")
        }),
        "新守护程序未重送重启前未确认事件"
    );
    assert!(
        wait_for(|| {
            EventLog::open(&data)
                .map(|l| l.unacked_count() == 0)
                .unwrap_or(false)
        }),
        "确认后事件档槽位未清空"
    );

    guard2.shutdown();
    let _ = second_mgr.terminate(&session_id);
    second_mgr.shutdown();
}

#[test]
fn event_log_recovers_all_stages_across_crash_without_replaying_intent_signals() {
    let dir = tempfile::tempdir().unwrap();
    {
        let mut log = EventLog::open(dir.path()).unwrap();
        log.append(make_event("ev-1", "act-1", EventStage::Intent, 1000))
            .unwrap();
        log.append(make_event("ev-2", "act-1", EventStage::TermSent, 1010))
            .unwrap();
        log.append(make_event("ev-3", "act-1", EventStage::KillSent, 1020))
            .unwrap();
        log.append(make_event("ev-4", "act-1", EventStage::Exited, 1030))
            .unwrap();
    }

    let seen = Arc::new(Mutex::new(Vec::<EventStage>::new()));
    let seen_cb = Arc::clone(&seen);
    let mut cfg = test_supervisor_config(dir.path().to_path_buf(), GuardMode::Notify);
    cfg.on_event = Some(Arc::new(move |rec| {
        seen_cb.lock().unwrap().push(rec.stage);
    }));
    let sup = GuardSupervisor::start(cfg);
    assert!(wait_for(|| seen.lock().unwrap().len() == 4));
    assert_eq!(
        *seen.lock().unwrap(),
        vec![
            EventStage::Intent,
            EventStage::TermSent,
            EventStage::KillSent,
            EventStage::Exited,
        ]
    );
    assert!(wait_for(|| {
        EventLog::open(dir.path())
            .map(|l| l.unacked_count() == 0)
            .unwrap_or(false)
    }));
    sup.shutdown();

    // 僅殘留 Intent 的崩潰重啟：只上報紀錄，絕不自動觸發任何 select 或 end。
    let dir2 = tempfile::tempdir().unwrap();
    {
        let mut log = EventLog::open(dir2.path()).unwrap();
        log.append(make_event(
            "ev-only-intent",
            "act-2",
            EventStage::Intent,
            2000,
        ))
        .unwrap();
    }
    let (mut host, guard_sock) = UnixStream::pair().unwrap();
    let _ = host.set_read_timeout(Some(Duration::from_millis(200)));
    let target = SelectedTarget {
        root_id: "root-1".into(),
        session_id: "sess-test".into(),
        pid: 4242,
        start_ticks: 77,
        process_name: "worker".into(),
        rss_bytes: 512 * MIB,
    };
    let (backend, select_calls, end_calls, _) = ObservableBackend::new(Some(target));
    let mut runner = GuardRunner::open(
        dir2.path().to_path_buf(),
        guard_sock,
        None,
        Duration::from_millis(50),
        FakeSource::new("boot-test", vec![], critical_sample(1)),
        backend,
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

    let mut replayed_intent = false;
    for _ in 0..4 {
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(GuardMessage::Ready { .. }) => {}
            FrameRead::Message(GuardMessage::Event { record }) => {
                if record.event_id == "ev-only-intent" && record.stage == EventStage::Intent {
                    replayed_intent = true;
                }
            }
            _ => break,
        }
    }
    assert!(replayed_intent, "重启后应补送未确认的 Intent 纪录");
    assert_eq!(select_calls.load(Ordering::SeqCst), 0);
    assert_eq!(end_calls.load(Ordering::SeqCst), 0);
}

#[test]
fn s5_s6_insufficient_event_slots_unwritable_store_and_term_write_failure() {
    // 情境 A：預先填滿 61 筆（只剩 3 格 < MIN_ACTION_EVENT_SLOTS=4）->
    // 不啟動動作、不覆寫既有事件、發出 StorageUnavailable；且 5 分鐘內二次事故不重複提醒。
    let dir_low = tempfile::tempdir().unwrap();
    let prefilled = MAX_UNACKED_EVENTS - (MIN_ACTION_EVENT_SLOTS - 1);
    {
        let mut log = EventLog::open(dir_low.path()).unwrap();
        for i in 0..prefilled {
            log.append(make_event(
                &format!("filled-{i:02}"),
                "act-low",
                EventStage::Intent,
                100 + i as u64,
            ))
            .unwrap();
        }
    }
    let (mut host, guard_sock) = UnixStream::pair().unwrap();
    let _ = host.set_read_timeout(Some(Duration::from_millis(200)));
    let target = SelectedTarget {
        root_id: "root-1".into(),
        session_id: "sess-test".into(),
        pid: 4242,
        start_ticks: 77,
        process_name: "worker".into(),
        rss_bytes: 512 * MIB,
    };
    let mut samples = Vec::new();
    for s in 10..=13 {
        samples.push(critical_sample(s));
    }
    for s in 14..=45 {
        samples.push(recovered_sample(s));
    }
    for s in 46..=49 {
        samples.push(critical_sample(s));
    }
    let (backend, select_calls, end_calls, _) = ObservableBackend::new(Some(target.clone()));
    let mut runner = GuardRunner::open(
        dir_low.path().to_path_buf(),
        guard_sock,
        None,
        Duration::from_millis(50),
        FakeSource::new("boot-test", samples, critical_sample(60)),
        backend,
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
    for _ in 0..(prefilled + 4) {
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(_) => {}
            _ => break,
        }
    }
    write_frame(
        &mut host,
        &HostMessage::SyncSnapshot {
            revision: 1,
            mode: GuardMode::Auto,
            thresholds: ThresholdConfig::default(),
            roots: vec![sample_root("root-1", 1000)],
        },
    )
    .unwrap();
    runner.drain_control();
    let _ = read_frame::<_, GuardMessage>(&mut host);

    for _ in 0..40 {
        runner.tick_once();
    }
    let mut notices = Vec::new();
    while let FrameRead::Message(msg) = read_frame::<_, GuardMessage>(&mut host) {
        if let GuardMessage::Event { record } = msg {
            if record.stage == EventStage::StorageUnavailable {
                notices.push(record);
            }
        }
    }
    assert_eq!(select_calls.load(Ordering::SeqCst), 0);
    assert_eq!(end_calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        notices.len(),
        1,
        "S6：两次事故相隔不足 5 分钟时 StorageUnavailable 只应发出 1 笔"
    );
    assert_eq!(
        notices[0].detail.as_deref(),
        Some("eventStoreInsufficientSlots")
    );
    drop(runner);
    let reopened = EventLog::open(dir_low.path()).unwrap();
    assert_eq!(reopened.unacked_count(), prefilled);

    // 情境 B：Intent 落盤成功後、TermSent 寫入事件檔失敗 -> 禁止升級為 SIGKILL。
    struct BreakEventStoreBeforeTermBackend {
        data_dir: PathBuf,
        roots: HashMap<String, RootDescriptor>,
        target: SelectedTarget,
        kill_sent: Arc<AtomicUsize>,
    }
    impl TargetBackend for BreakEventStoreBeforeTermBackend {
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
            // 在送出 TERM 前把 events.dat 換成符號連結，模擬 TermSent 寫盤失敗（對 root 亦必敗）。
            let events_path = guard_dir(&self.data_dir).join(EVENTS_FILE_NAME);
            let _ = fs::remove_file(&events_path);
            symlink(self.data_dir.join("nowhere"), &events_path).unwrap();

            hooks.on_signal_sent(EndSignal::Term);
            if !hooks.is_authorized(&target.root_id, true) {
                return Ok(EndOutcome::CancelledBeforeKill);
            }
            self.kill_sent.fetch_add(1, Ordering::SeqCst);
            hooks.on_signal_sent(EndSignal::Kill);
            Ok(EndOutcome::ExitedAfterKill)
        }
    }

    let dir_term = tempfile::tempdir().unwrap();
    let (mut host_t, guard_sock_t) = UnixStream::pair().unwrap();
    let _ = host_t.set_read_timeout(Some(Duration::from_millis(200)));
    let kill_sent = Arc::new(AtomicUsize::new(0));
    let mut runner_t = GuardRunner::open(
        dir_term.path().to_path_buf(),
        guard_sock_t,
        None,
        Duration::from_millis(50),
        FakeSource::new(
            "boot-test",
            (10..=16).map(critical_sample).collect(),
            critical_sample(20),
        ),
        BreakEventStoreBeforeTermBackend {
            data_dir: dir_term.path().to_path_buf(),
            roots: HashMap::new(),
            target: target.clone(),
            kill_sent: Arc::clone(&kill_sent),
        },
    )
    .unwrap();
    write_frame(
        &mut host_t,
        &HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: std::process::id(),
            boot_id: "boot-test".into(),
        },
    )
    .unwrap();
    runner_t.drain_control();
    let _ = read_frame::<_, GuardMessage>(&mut host_t);
    write_frame(
        &mut host_t,
        &HostMessage::SyncSnapshot {
            revision: 1,
            mode: GuardMode::Auto,
            thresholds: ThresholdConfig::default(),
            roots: vec![sample_root("root-1", 1000)],
        },
    )
    .unwrap();
    runner_t.drain_control();
    let _ = read_frame::<_, GuardMessage>(&mut host_t);
    for _ in 0..4 {
        runner_t.tick_once();
    }
    assert_eq!(
        kill_sent.load(Ordering::SeqCst),
        0,
        "S5：TermSent 写入失败时绝不能升级为 SIGKILL"
    );
    let mut saw_cancelled = false;
    while let FrameRead::Message(msg) = read_frame::<_, GuardMessage>(&mut host_t) {
        if let GuardMessage::Event { record } = msg {
            assert_ne!(record.stage, EventStage::KillSent);
            if record.stage == EventStage::Cancelled {
                saw_cancelled = true;
            }
        }
    }
    assert!(saw_cancelled);

    // 情境 C：事件檔啟動時即無法開啟 -> 只送 StorageUnavailable，絕不動手。
    let dir_ro = tempfile::tempdir().unwrap();
    let gdir = guard_dir(dir_ro.path());
    fs::create_dir_all(&gdir).unwrap();
    symlink(dir_ro.path().join("outside"), gdir.join(EVENTS_FILE_NAME)).unwrap();

    let (mut host2, guard_sock2) = UnixStream::pair().unwrap();
    let _ = host2.set_read_timeout(Some(Duration::from_millis(200)));
    let (backend2, sel2, end2, _) = ObservableBackend::new(Some(target));
    let mut runner2 = GuardRunner::open(
        dir_ro.path().to_path_buf(),
        guard_sock2,
        None,
        Duration::from_millis(50),
        FakeSource::new(
            "boot-test",
            (10..=14).map(critical_sample).collect(),
            critical_sample(20),
        ),
        backend2,
    )
    .unwrap();
    write_frame(
        &mut host2,
        &HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: std::process::id(),
            boot_id: "boot-test".into(),
        },
    )
    .unwrap();
    runner2.drain_control();
    let _ = read_frame::<_, GuardMessage>(&mut host2);
    write_frame(
        &mut host2,
        &HostMessage::SyncSnapshot {
            revision: 1,
            mode: GuardMode::Auto,
            thresholds: ThresholdConfig::default(),
            roots: vec![sample_root("root-1", 1000)],
        },
    )
    .unwrap();
    runner2.drain_control();
    let _ = read_frame::<_, GuardMessage>(&mut host2);
    for _ in 0..5 {
        runner2.tick_once();
    }
    assert_eq!(sel2.load(Ordering::SeqCst), 0);
    assert_eq!(end2.load(Ordering::SeqCst), 0);
}

#[test]
fn disabling_config_cancels_pending_kill_on_real_term_ignoring_child() {
    let dir = tempfile::tempdir().unwrap();
    // 透過 stdout 同步確認 trap '' TERM 已就緒，不使用固定 sleep。
    let mut victim = spawn_term_ignoring_child();
    let victim_pid = victim.pid();

    let (mut host, guard_sock) = UnixStream::pair().unwrap();
    let _ = host.set_read_timeout(Some(Duration::from_secs(5)));
    let target = SelectedTarget {
        root_id: "root-victim".into(),
        session_id: "sess-victim".into(),
        pid: victim_pid,
        start_ticks: 1,
        process_name: "sh".into(),
        rss_bytes: 512 * MIB,
    };
    let (backend, _, _) = RealStagedBackend::new(target, Duration::from_secs(3));
    let mut runner = GuardRunner::open(
        dir.path().to_path_buf(),
        guard_sock,
        None,
        Duration::from_millis(40),
        FakeSource::new(
            "boot-test",
            (10..=16).map(critical_sample).collect(),
            critical_sample(20),
        ),
        backend,
    )
    .unwrap();

    let guard_thread = thread::spawn(move || {
        let _ = runner.run();
    });

    write_frame(
        &mut host,
        &HostMessage::Hello {
            version: PROTOCOL_VERSION,
            host_pid: std::process::id(),
            boot_id: "boot-test".into(),
        },
    )
    .unwrap();
    assert!(matches!(
        read_frame::<_, GuardMessage>(&mut host),
        FrameRead::Message(GuardMessage::Ready { .. })
    ));

    write_frame(
        &mut host,
        &HostMessage::SyncSnapshot {
            revision: 1,
            mode: GuardMode::Auto,
            thresholds: ThresholdConfig::default(),
            roots: vec![sample_root("root-victim", victim_pid)],
        },
    )
    .unwrap();
    assert!(matches!(
        read_frame::<_, GuardMessage>(&mut host),
        FrameRead::Message(GuardMessage::SyncAck { revision: 1, .. })
    ));

    let mut saw_intent = false;
    let mut saw_term_sent = false;
    let mut saw_cancelled_ack = false;
    let mut saw_cancelled_event = false;
    let mut saw_kill_sent = false;

    let deadline = Instant::now() + POLL_TIMEOUT;
    while Instant::now() < deadline && !(saw_cancelled_ack && saw_cancelled_event) {
        match read_frame::<_, GuardMessage>(&mut host) {
            FrameRead::Message(GuardMessage::Event { record }) => {
                let event_id = record.event_id.clone();
                let _ = write_frame(&mut host, &HostMessage::EventAck { event_id });
                match record.stage {
                    EventStage::Intent => saw_intent = true,
                    EventStage::TermSent => {
                        saw_term_sent = true;
                        write_frame(
                            &mut host,
                            &HostMessage::SetConfig {
                                revision: 2,
                                mode: GuardMode::Off,
                                thresholds: ThresholdConfig::default(),
                            },
                        )
                        .unwrap();
                    }
                    EventStage::KillSent => saw_kill_sent = true,
                    EventStage::Cancelled => saw_cancelled_event = true,
                    _ => {}
                }
            }
            FrameRead::Message(GuardMessage::ConfigAck {
                revision: 2,
                effective_mode: GuardMode::Off,
                cancelled_pending_kill,
            }) => {
                assert!(
                    cancelled_pending_kill,
                    "关闭配置应回报已取消待升级的 SIGKILL"
                );
                saw_cancelled_ack = true;
            }
            FrameRead::Message(_) | FrameRead::WouldBlock => {}
            other => panic!("等待取消确认期间发生异常：{other:?}"),
        }
    }

    assert!(saw_intent);
    assert!(saw_term_sent);
    assert!(saw_cancelled_ack);
    assert!(saw_cancelled_event);
    assert!(!saw_kill_sent, "设置关闭后绝不能继续发送 SIGKILL");
    // 以 try_wait() 驗證程序真正仍在運行（排除未回收殭屍程序）。
    assert!(
        victim.is_running(),
        "待升级 SIGKILL 被取消后，测试小程序应仍真正存活"
    );

    let _ = write_frame(&mut host, &HostMessage::Shutdown);
    drop(host);
    guard_thread.join().unwrap();
}

#[test]
fn s3_supervisor_uses_exponential_backoff_without_permanent_disable_and_disables_on_missing_binary()
{
    // 1) 執行期異常崩潰（如事故期間遭 OOM 結束）：指數退避持續重試，絕不三次就永久停用。
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = SupervisorConfig::new(dir.path().to_path_buf(), PathBuf::from("/bin/false"));
    cfg.mode = GuardMode::Notify;
    cfg.degraded_threshold = 3;
    cfg.restart_backoff = vec![
        Duration::from_millis(40),
        Duration::from_millis(80),
        Duration::from_millis(120),
    ];
    cfg.max_backoff = Duration::from_millis(200);
    cfg.handshake_timeout = TEST_HANDSHAKE_TIMEOUT;

    let started = Instant::now();
    let sup = GuardSupervisor::start(cfg);
    // 驗證連續失敗達到 4 次（超過 3 次門檻仍持續退避重試，disabled_reason 為 None，degraded_reason 有值）。
    assert!(
        wait_for(|| {
            let st = sup.status();
            st.restart_count >= 4 && st.degraded_reason.is_some()
        }),
        "连续异常退出后应持续指数退避重试并记录告警：{:?}",
        sup.status()
    );
    let elapsed = started.elapsed();
    let st = sup.status();
    assert!(
        st.disabled_reason.is_none(),
        "S3：执行期崩溃绝不应永久停用：{st:?}"
    );
    assert!(
        elapsed >= Duration::from_millis(200),
        "指数退避总耗时不足（耗时 {elapsed:?}）"
    );
    sup.shutdown();

    // 2) 環境／配置本身錯誤（執行檔不存在）：立即停用並記下原因。
    let dir_missing = tempfile::tempdir().unwrap();
    let mut cfg_missing = SupervisorConfig::new(
        dir_missing.path().to_path_buf(),
        dir_missing.path().join("non-existent-guard-binary"),
    );
    cfg_missing.mode = GuardMode::Notify;
    let sup_missing = GuardSupervisor::start(cfg_missing);
    assert!(
        wait_for(|| sup_missing.status().disabled_reason.is_some()),
        "环境错误（执行档不存在）应立即停用并记录原因：{:?}",
        sup_missing.status()
    );
    assert_eq!(sup_missing.status().restart_count, 0);
    sup_missing.shutdown();
}

/// 僅為測試自己啟動的小程式注入 RSS，其餘身分核對、快照與 pidfd 送訊號全由真實 Linux 實作處理。
struct LinuxWithTestRss {
    linux: sys_guard::Linux,
    target_pid: u32,
}

impl LinuxWithTestRss {
    fn annotate(&self, proc: &mut Process) {
        if proc.identity.pid == self.target_pid {
            proc.rss = MIN_RSS;
        }
    }
}

impl Processes for LinuxWithTestRss {
    type Handle = PidFd;

    fn boot_id(&self) -> Option<uuid::Uuid> {
        self.linux.boot_id()
    }
    fn owner_uid(&self) -> u32 {
        self.linux.owner_uid()
    }
    fn own_namespaces(&self) -> Option<[(u64, u64); 7]> {
        self.linux.own_namespaces()
    }
    fn process(&mut self, pid: u32) -> Option<Process> {
        let mut p = self.linux.process(pid)?;
        self.annotate(&mut p);
        Some(p)
    }
    fn snapshot(&mut self) -> Result<Vec<Process>, NoTarget> {
        let mut list = self.linux.snapshot()?;
        for p in &mut list {
            self.annotate(p);
        }
        Ok(list)
    }
    fn argv(&mut self, id: &Identity) -> Option<GuardArgv> {
        self.linux.argv(id)
    }
    fn is_child_pid_namespace(&mut self, parent: &Identity, child: &Identity) -> bool {
        self.linux.is_child_pid_namespace(parent, child)
    }
    fn open(&mut self, pid: u32) -> io::Result<PidFd> {
        self.linux.open(pid)
    }
    fn wait(&mut self, fd: &PidFd, timeout: Duration) -> io::Result<bool> {
        self.linux.wait(fd, timeout)
    }
    fn signal(&mut self, fd: &PidFd, signal: Signal) -> io::Result<()> {
        self.linux.signal(fd, signal)
    }
}

#[test]
fn wired_targets_backend_selects_and_ends_real_child_with_term_and_kill_escalation() {
    for (cmd_str, expect_kill) in [
        ("echo ready; exec /bin/cat", false),
        ("trap '' TERM; echo ready; exec /bin/cat", true),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut child = Command::new("/bin/sh")
            .args(["-c", cmd_str])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let mut reader = BufReader::new(stdout);
        let mut line = String::new();
        assert!(reader.read_line(&mut line).unwrap() > 0 && line.trim() == "ready");
        let mut child_guard = ChildGuard::new(child);
        let target_pid = child_guard.pid();

        // 等待 sh 完成 exec /bin/cat，再擷取真實核心身分。
        let mut child_identity = None;
        assert!(
            wait_for(|| {
                if let Some(p) = sys_guard::process(target_pid).filter(|p| p.identity.exe == "cat")
                {
                    child_identity = Some(p.identity);
                    return true;
                }
                false
            }),
            "测试小程序未完成 exec /bin/cat"
        );
        let child_identity = child_identity.unwrap();
        let parent_identity = sys_guard::process(std::process::id()).unwrap().identity;
        let boot_id_str = system::boot_id().unwrap();
        let boot_uuid = uuid::Uuid::parse_str(boot_id_str.trim()).unwrap();
        let generation = uuid::Uuid::new_v4();

        let root = Root {
            startup: StartupRoot {
                session_id: "sess-wired".into(),
                run_generation: generation,
                boot_id: boot_uuid,
                identity: parent_identity.clone(),
            },
            owner_session_id: "sess-owner".into(),
            kind: RootKind::Terminal,
            agent: None,
            version: None,
        };
        let proof = LaunchProof {
            generation,
            parent: parent_identity,
            child: child_identity,
            launch: LaunchEvidence::DirectTool,
        };
        let os = LinuxWithTestRss {
            linux: sys_guard::Linux,
            target_pid,
        };
        let backend = TargetsBackend::new(os, proof);

        let (mut host, guard_sock) = UnixStream::pair().unwrap();
        let _ = host.set_read_timeout(Some(Duration::from_secs(10)));
        let mut runner = GuardRunner::open(
            dir.path().to_path_buf(),
            guard_sock,
            None,
            Duration::from_millis(40),
            FakeSource::new(
                &boot_id_str,
                (10..=15).map(critical_sample).collect(),
                critical_sample(20),
            ),
            backend,
        )
        .unwrap();

        let guard_thread = thread::spawn(move || {
            let _ = runner.run();
        });

        write_frame(
            &mut host,
            &HostMessage::Hello {
                version: PROTOCOL_VERSION,
                host_pid: std::process::id(),
                boot_id: boot_id_str.clone(),
            },
        )
        .unwrap();
        assert!(matches!(
            read_frame::<_, GuardMessage>(&mut host),
            FrameRead::Message(GuardMessage::Ready { .. })
        ));

        write_frame(
            &mut host,
            &HostMessage::SyncSnapshot {
                revision: 1,
                mode: GuardMode::Auto,
                thresholds: ThresholdConfig::default(),
                roots: vec![root_to_descriptor(&root)],
            },
        )
        .unwrap();
        assert!(matches!(
            read_frame::<_, GuardMessage>(&mut host),
            FrameRead::Message(GuardMessage::SyncAck {
                revision: 1,
                active_roots: 1,
                ..
            })
        ));

        let mut stages = Vec::new();
        let mut exited_after_kill = None;
        let deadline = Instant::now() + POLL_TIMEOUT;
        while Instant::now() < deadline && exited_after_kill.is_none() {
            match read_frame::<_, GuardMessage>(&mut host) {
                FrameRead::Message(GuardMessage::Event { record }) => {
                    let event_id = record.event_id.clone();
                    let _ = write_frame(&mut host, &HostMessage::EventAck { event_id });
                    if record.pid == Some(target_pid) {
                        stages.push(record.stage);
                        if record.stage == EventStage::Exited {
                            exited_after_kill = record.after_kill;
                        }
                    }
                }
                FrameRead::Message(_) | FrameRead::WouldBlock => {}
                other => panic!("等待真实目标结束事件时发生异常：{other:?}"),
            }
        }

        let _ = write_frame(&mut host, &HostMessage::Shutdown);
        drop(host);
        guard_thread.join().unwrap();

        assert!(stages.contains(&EventStage::Intent));
        assert!(stages.contains(&EventStage::TermSent));
        assert!(stages.contains(&EventStage::Exited));
        assert_eq!(exited_after_kill, Some(expect_kill));
        assert_eq!(stages.contains(&EventStage::KillSent), expect_kill);

        // 確認測試小程序確實收到對應訊號結束。
        let mut exit_status = None;
        assert!(
            wait_for(|| {
                if let Ok(Some(st)) = child_guard.try_wait() {
                    exit_status = Some(st);
                    return true;
                }
                false
            }),
            "目标测试小程序未按预期退出"
        );
        let expected_sig = if expect_kill {
            libc::SIGKILL
        } else {
            libc::SIGTERM
        };
        assert_eq!(exit_status.unwrap().signal(), Some(expected_sig));
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn root_add_and_remove_resync_completely_after_guard_crash_restart_and_off_mode_does_not_spawn(
) {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let _cleanup = common::HolderReaper::new(&data);
    _cleanup.watch_dir(dir.path());
    let store = Arc::new(Store::open(&data).unwrap());
    let project = store
        .add_project("根同步测试", dir.path().to_str().unwrap())
        .unwrap()
        .id;

    let native = Native::new(dir.path().join("claude"), dir.path().join("codex"))
        .with_search(None, std::env::var_os("PATH"));
    let mgr = Arc::new(
        Manager::new(data.join("replay"), Arc::clone(&store), Arc::new(native))
            .with_holder(server_bin()),
    );

    let start_shell = || {
        mgr.create(Launch {
            origin: None,
            review_of: None,
            automation: None,
            aside: false,
            project_id: project.clone(),
            agent: "shell".into(),
            args: vec![],
            title: None,
            cols: Some(80),
            rows: Some(24),
            initial_prompt: None,
            replaces: None,
            worktree: None,
            fork_of: None,
            parent: None,
            compare: None,
            profile: None,
            ..Default::default()
        })
        .unwrap()
        .id
    };

    let s1 = start_shell();
    let s2 = start_shell();
    let (roots_12, _) = collect_root_descriptors(&mgr);
    assert_eq!(roots_12.len(), 2, "两个受保管 shell 应产出 2 个已核验根");

    // 1) 設定關閉（Off）時絕不啟動 guard 子程序，但可預先緩存根清單。
    let mut cfg = test_supervisor_config(data.clone(), GuardMode::Off);
    cfg.restart_backoff = vec![Duration::from_millis(50), Duration::from_millis(100)];
    let sup = Arc::new(GuardSupervisor::start(cfg));
    let (stop, stop_rx) = tokio::sync::watch::channel(false);
    let roots = mgr.clone();
    let sync = spawn_for(
        mgr.changed.clone(),
        stop_rx,
        move || collect_root_descriptors(&roots).0,
        sup.clone(),
    );
    let st_off = sup.status();
    assert!(!st_off.running);
    assert!(st_off.guard_pid.is_none());
    assert!(
        !guard_dir(&data).join("guard.lock").exists(),
        "关闭状态下不应启动守护程序或建立单例锁"
    );

    // 2) 切換為「仅提醒」（Notify，避免自動模式讀測試機真實壓力）啟動真 guard，驗證全量同步 2 個根。
    sup.set_config_revision(GuardMode::Notify, ThresholdConfig::default(), 7)
        .unwrap();
    assert!(
        wait_for(|| {
            let st = sup.status();
            st.running
                && st.synced
                && st.active_roots == 2
                && st.guard_pid.is_some()
                && st.effective_settings_revision == Some(7)
        }),
        "开启后守护程序应同步全部 2 个根：{:?}",
        sup.status()
    );
    let pid1 = sup.status().guard_pid.unwrap();

    // 3) 結束 s1 並撤銷其根：有效根降為 1。
    mgr.terminate(&s1).unwrap();
    assert!(
        wait_for(|| sup.status().active_roots == 1),
        "撤销 s1 后有效根数应降为 1：{:?}",
        sup.status()
    );

    // 4) 強制殺掉 guard（模擬崩潰或 OOM）-> 監督端拉起新 guard 並自動全量同步（只保留 s2）。
    // SAFETY: 僅向本測試所屬的 guard 子程序送出 SIGKILL 以模擬異常崩潰。
    unsafe {
        libc::kill(pid1 as libc::pid_t, libc::SIGKILL);
    }
    assert!(
        wait_for(|| {
            let st = sup.status();
            st.running
                && st.synced
                && st.guard_pid.is_some_and(|pid| pid != pid1)
                && st.active_roots == 1
                && st.effective_settings_revision == Some(7)
        }),
        "guard 崩溃重启后应自动完成全量同步且保留 1 个有效根：{:?}",
        sup.status()
    );

    // 5) 新增會話 s3 並增量登記，確認新 guard 收到更新（active_roots == 2）。
    let s3 = start_shell();
    assert!(
        wait_for(|| sup.status().active_roots == 2),
        "新 guard 登记 s3 后有效根数应为 2：{:?}",
        sup.status()
    );

    // 6) 切回 Off 應立即停止 guard，並清理測試會話。
    sup.set_config_revision(GuardMode::Off, ThresholdConfig::default(), 8)
        .unwrap();
    assert!(wait_for(
        || !sup.status().running && sup.status().guard_pid.is_none()
    ));
    assert_eq!(sup.status().effective_settings_revision, Some(8));
    let s2_pid = mgr.find(&s2).unwrap().pid.unwrap();
    stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(6), sync)
        .await
        .unwrap()
        .unwrap();
    sup.shutdown();
    assert!(system::alive(s2_pid), "结束监督线程不会结束保管会话");
    let _ = mgr.terminate(&s2);
    let _ = mgr.terminate(&s3);
    mgr.shutdown();
}

#[tokio::test]
async fn serve_reads_saved_mode_applies_patch_and_shuts_down_without_touching_holder() {
    use serde_json::{json, Value};
    use tap_code_server::holder;
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let _cleanup = common::HolderReaper::new(&data);
    _cleanup.watch_dir(dir.path());
    let store = Store::open(&data).unwrap();
    let project = store
        .add_project("Fixture", dir.path().to_str().unwrap())
        .unwrap();
    let token = store.create_token("Fixture").unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();

    async fn serve(data: &Path) -> (ChildGuard, String) {
        let mut core = ChildGuard::new(
            Command::new(server_bin())
                .arg("--data-dir")
                .arg(data)
                .args(["serve", "--listen", "127.0.0.1:0"])
                .env("TAP_CODE_MEMORY_GUARD_MODE", "notify") // 舊環境變數不覆蓋 SQLite。
                .env("TAP_CODE_HOLD", "1")
                .env("TAP_CODE_POOL", "0")
                .env("TAP_CODE_PRICES_AUTO_SYNC", "0")
                .env("HOME", data)
                .env("CLAUDE_CONFIG_DIR", data.join("claude"))
                .env("CODEX_HOME", data.join("codex"))
                .env_remove("TAP_CODE_SESSION")
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let stdout = core.child.stdout.take().unwrap();
        let (send, rx) = tokio::sync::oneshot::channel();
        thread::spawn(move || {
            let mut found = Some(send);
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if let Some(url) = line.strip_prefix("Tap-Code listening ") {
                    if let Some(send) = found.take() {
                        let _ = send.send(url.to_owned());
                    }
                }
            }
        });
        let url = tokio::time::timeout(POLL_TIMEOUT, rx)
            .await
            .unwrap()
            .unwrap();
        (core, format!("{url}/api/v1"))
    }
    async fn request(
        client: &reqwest::Client,
        url: &str,
        token: &str,
        method: reqwest::Method,
        body: Option<Value>,
    ) -> Value {
        let mut request = client.request(method, url).bearer_auth(token);
        if let Some(body) = body {
            request = request
                .header("content-type", "application/json")
                .body(body.to_string());
        }
        let response = request.send().await.unwrap().error_for_status().unwrap();
        serde_json::from_slice(&response.bytes().await.unwrap()).unwrap()
    }
    let child_guard = |core_pid| {
        system::processes()
            .into_iter()
            .find(|child| {
                child.ppid == core_pid
                    && system::args(child.pid)
                        .is_some_and(|args| args.iter().any(|arg| arg == "--control-fd"))
            })
            .map(|child| child.pid)
    };
    fn sigterm_caught(pid: u32) -> bool {
        let Ok(status) = fs::read_to_string(format!("/proc/{pid}/status")) else {
            return false;
        };
        let mask = status
            .lines()
            .find_map(|line| line.strip_prefix("SigCgt:"))
            .and_then(|hex| u64::from_str_radix(hex.trim(), 16).ok())
            .unwrap_or(0);
        (mask & (1u64 << (libc::SIGTERM as u32 - 1))) != 0
    }
    async fn stop_core(child: &mut ChildGuard, data: &Path, label: &str) {
        let pid = child.pid();
        let handle = PidFd::open(pid).unwrap();
        let until = Instant::now() + POLL_TIMEOUT;
        // 監聽位址、HTTP 成功與訊號接收器就緒是不同事件。
        loop {
            assert_eq!(
                child.try_wait().unwrap(),
                None,
                "{label} 在发送 SIGTERM 前退出：{}",
                read_log_tail(data)
            );
            if sigterm_caught(pid) {
                break;
            }
            assert!(
                Instant::now() < until,
                "{label} 未安装 SIGTERM 处理程序：{}",
                read_log_tail(data)
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        handle.signal(Signal::Term).unwrap();
        wait_exit_success(child, data, label).await;
    }
    async fn wait_exit_success(child: &mut ChildGuard, data: &Path, label: &str) {
        let until = Instant::now() + POLL_TIMEOUT;
        while Instant::now() < until {
            if let Some(exit) = child.try_wait().unwrap() {
                assert!(
                    exit.success(),
                    "{label} 非正常退出（{exit:?}），日志末尾：{}",
                    read_log_tail(data)
                );
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if let Some(exit) = child.try_wait().unwrap() {
            assert!(
                exit.success(),
                "{label} 非正常退出（{exit:?}），日志末尾：{}",
                read_log_tail(data)
            );
            return;
        }
        let status =
            fs::read_to_string(format!("/proc/{}/status", child.pid())).unwrap_or_default();
        panic!(
            "{label} 在 {POLL_TIMEOUT:?} 内未响应 SIGTERM 退出；/proc 状态：{status}；日志末尾：{}",
            read_log_tail(data)
        );
    }
    fn read_log_tail(data: &Path) -> String {
        use std::io::{Read, Seek};
        let Ok(mut log) = fs::File::open(data.join("logs/tap-code.log")) else {
            return String::new();
        };
        let len = log.metadata().map_or(0, |meta| meta.len());
        let _ = log.seek(std::io::SeekFrom::Start(len.saturating_sub(8192)));
        let mut bytes = Vec::new();
        let _ = log.take(8192).read_to_end(&mut bytes);
        String::from_utf8_lossy(&bytes).into_owned()
    }
    let client = || {
        reqwest::Client::builder()
            .pool_max_idle_per_host(0)
            .timeout(POLL_TIMEOUT)
            .build()
            .unwrap()
    };
    let first_client = client();
    let (mut core, base) = serve(&data).await;
    let mode_url = format!("{base}/system/memory-guard");
    let off = request(&first_client, &mode_url, &token, reqwest::Method::GET, None).await;
    assert_eq!(off["requestedMode"], "off");
    assert_eq!(off["effectiveRevision"], 0);
    assert!(child_guard(core.pid()).is_none());
    assert!(!guard_dir(&data).join("guard.lock").exists());
    let session = request(
        &first_client,
        &format!("{base}/sessions"),
        &token,
        reqwest::Method::POST,
        Some(json!({"projectId":project.id, "agent":"shell", "args":["-c","cat"]})),
    )
    .await;
    let id = session["id"].as_str().unwrap();
    let applied = request(
        &first_client,
        &mode_url,
        &token,
        reqwest::Method::PATCH,
        Some(json!({"revision":0, "requestedMode":"notify", "thresholds":off["thresholds"]})),
    )
    .await;
    assert_eq!(applied["effectiveMode"], "notify");
    assert_eq!(applied["effectiveRevision"], 1);
    let pid = child_guard(core.pid()).unwrap();
    drop(first_client);
    stop_core(&mut core, &data, "首次后端").await;
    assert!(!system::alive(pid));
    let (link, welcome, _) = holder::Link::connect(&holder::socket_path(&data, id), None).unwrap();
    let held_pid = welcome.pid;
    assert!(system::alive(held_pid));
    link.detach();

    let (mut restarted, base) = serve(&data).await;
    let restarted_client = client();
    let mode_url = format!("{base}/system/memory-guard");
    let until = Instant::now() + POLL_TIMEOUT;
    loop {
        let status = request(
            &restarted_client,
            &mode_url,
            &token,
            reqwest::Method::GET,
            None,
        )
        .await;
        if status["effectiveRevision"] == 1 {
            assert_eq!(status["effectiveMode"], "notify");
            break;
        }
        assert!(
            Instant::now() < until,
            "保存的 Notify 版本未收到同步确认：{status}"
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    let restarted_guard = child_guard(restarted.pid()).expect("新版 Notify 监督程序未启动");
    drop(restarted_client);
    stop_core(&mut restarted, &data, "重启后后端").await;
    assert!(!system::alive(restarted_guard));
    let (link, welcome, _) = holder::Link::connect(&holder::socket_path(&data, id), None).unwrap();
    assert_eq!(welcome.pid, held_pid);
    assert!(system::alive(held_pid));
    link.detach();
}
