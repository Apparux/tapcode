//! 記憶體保護只處理有啟動證據且祖先鏈可驗證的單一工作。不自行啟動監測或取得停用權限。

use crate::harness::cli::{
    self, GuardArgv, GuardBoundary, GuardBranch, GuardParent, GuardProcessEdge, LaunchEvidence,
};
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, time::Duration};

pub const MIN_RSS: u64 = 128 * 1024 * 1024;
pub const MAX_PROCESSES: usize = 2048;
const MAX_DEPTH: usize = 48;
const TERM_WAIT: Duration = Duration::from_secs(3);
const KILL_WAIT: Duration = Duration::from_secs(2);

/// namespace 的 inode 組（PID、user、mount、cgroup、network、IPC、UTS）。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Identity {
    pub pid: u32,
    pub ppid: u32,
    pub start_ticks: u64,
    pub uids: [u32; 4],
    pub namespaces: [(u64, u64); 7],
    pub cgroup: String,
    pub exe: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exe_path: Option<String>,
    pub image: (u64, u64),
    /// 同一 PID 可能 exec；另比對這次載入的程式碼及堆疊位置。
    pub exec_layout: (u64, u64),
}

#[derive(Clone, Debug)]
pub struct Process {
    pub identity: Identity,
    pub rss: u64,
}

/// 只在真正開啟子程序、尚未開始收屍前採集；重啟時由保管程序交還原值。
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StartupRoot {
    pub session_id: String,
    pub run_generation: uuid::Uuid,
    pub boot_id: uuid::Uuid,
    pub identity: Identity,
}

impl StartupRoot {
    pub(crate) fn capture(session_id: &str, pid: u32, program: &std::path::Path) -> Option<Self> {
        #[cfg(target_os = "linux")]
        {
            use crate::system::guard;
            let image = guard::file_image(program)?;
            let parent = std::process::id();
            let boot_id =
                crate::system::boot_id().and_then(|raw| uuid::Uuid::parse_str(raw.trim()).ok())?;
            // PTY 可能在 exec 前先關閉啟動通道。仍持有未收屍的 child 時短暫等目標映像，
            // 不將 fork 後尚未 exec 的保管程序或不明包裝器視為 CLI。
            let start = std::time::Instant::now();
            loop {
                if let Some(process) = guard::process(pid) {
                    if process.identity.ppid != parent {
                        return None;
                    }
                    if process.identity.image == image {
                        return Some(Self {
                            session_id: session_id.into(),
                            run_generation: uuid::Uuid::new_v4(),
                            boot_id,
                            identity: process.identity,
                        });
                    }
                }
                if start.elapsed() >= Duration::from_millis(75) {
                    return None;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = (session_id, pid, program);
            None
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RootKind {
    Cli,
    Terminal,
    Protected,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Root {
    pub startup: StartupRoot,
    /// 附屬終端的事件歸主會話，但程序身分仍綁終端自己的執行世代。
    pub owner_session_id: String,
    pub kind: RootKind,
    pub agent: Option<String>,
    pub version: Option<String>,
}

impl Root {
    pub(crate) fn cli_version_unverified(&self) -> bool {
        self.kind == RootKind::Cli
            && !self
                .agent
                .as_deref()
                .and_then(cli::of)
                .and_then(|plugin| plugin.memory_guard_min_version())
                .is_some_and(|min| cli::guard_version(self.version.as_deref(), min))
    }
}

#[derive(Clone, Debug)]
pub enum RootOffer {
    Verified(Root),
    /// 舊保管程序或核心讀不到啟動證據；不能用現時的 PID 補登記。
    NotifyOnly {
        session_id: String,
    },
}

/// 步驟③需在根清單同步時取得句柄，並在撤權時移除這筆登記。
pub struct RegisteredRoot<H> {
    root: Root,
    handle: H,
}

impl<H> RegisteredRoot<H> {
    pub fn root(&self) -> &Root {
        &self.root
    }
}

/// 啟動證據只能由已核對啟動來源提供，並綁完整的父子身分。不得從同 SID、argv 的 `-c`
/// 或程序自報的環境變數合成。掃描器本身沒有這類證據時回傳 Unknown。
pub trait Evidence {
    fn launch(&self, root: &Root, parent: &Identity, child: &Identity) -> LaunchEvidence;

    /// 只接受控制端已登記的葉 cgroup，不因單純位於某個子目錄就放行。
    fn delegated_leaf(&self, _root: &Root, _cgroup: &str) -> bool {
        false
    }
}

/// 由控制端綁定已核對的啟動形態；沒有紀錄、已失效或另一個執行世代皆不匹配。
#[derive(Clone, Debug)]
pub struct LaunchProof {
    pub generation: uuid::Uuid,
    pub parent: Identity,
    pub child: Identity,
    pub launch: LaunchEvidence,
}

impl Evidence for LaunchProof {
    fn launch(&self, root: &Root, parent: &Identity, child: &Identity) -> LaunchEvidence {
        if self.generation == root.startup.run_generation
            && self.parent == *parent
            && self.child == *child
            && child.ppid == parent.pid
        {
            self.launch
        } else {
            LaunchEvidence::Unknown
        }
    }
}

pub struct NoEvidence;
impl Evidence for NoEvidence {
    fn launch(&self, _: &Root, _: &Identity, _: &Identity) -> LaunchEvidence {
        LaunchEvidence::Unknown
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NoTarget {
    NoVerifiedRoot,
    ScanBudget,
    IdentityUnavailable,
    UnknownBranch,
    NoEligibleWork,
}

#[derive(Clone, Debug)]
pub struct Target {
    root: Root,
    chain: Vec<Identity>,
    pub rss: u64,
}

impl Target {
    pub fn root(&self) -> &Root {
        &self.root
    }

    pub fn process(&self) -> &Identity {
        self.chain.last().expect("target has a verified chain")
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Signal {
    Term,
    Kill,
}

/// 只有句柄可用於動作；沒有接受裸 PID 的發訊號介面。
pub trait Processes {
    type Handle;
    fn boot_id(&self) -> Option<uuid::Uuid>;
    fn owner_uid(&self) -> u32;
    fn own_namespaces(&self) -> Option<[(u64, u64); 7]>;
    fn process(&mut self, pid: u32) -> Option<Process>;
    fn snapshot(&mut self) -> Result<Vec<Process>, NoTarget>;
    fn argv(&mut self, _identity: &Identity) -> Option<GuardArgv> {
        None
    }
    fn is_child_pid_namespace(&mut self, _parent: &Identity, _child: &Identity) -> bool {
        false
    }
    fn open(&mut self, pid: u32) -> std::io::Result<Self::Handle>;
    fn wait(&mut self, handle: &Self::Handle, timeout: Duration) -> std::io::Result<bool>;
    fn signal(&mut self, handle: &Self::Handle, signal: Signal) -> std::io::Result<()>;
}

fn same_host<P: Processes>(os: &P, root: &Root) -> bool {
    let id = &root.startup.identity;
    os.boot_id() == Some(root.startup.boot_id)
        && os.own_namespaces() == Some(id.namespaces)
        && id.uids == [os.owner_uid(); 4]
}

pub fn register<P: Processes>(
    os: &mut P,
    root: Root,
) -> Result<RegisteredRoot<P::Handle>, NoTarget> {
    let id = &root.startup.identity;
    if id.pid <= 1 || !same_host(os, &root) || container(&id.cgroup) {
        return Err(NoTarget::NoVerifiedRoot);
    }
    let handle = os.open(id.pid).map_err(|_| NoTarget::IdentityUnavailable)?;
    if !os.process(id.pid).is_some_and(|proc| proc.identity == *id)
        || !matches!(os.wait(&handle, Duration::ZERO), Ok(false))
    {
        return Err(NoTarget::NoVerifiedRoot);
    }
    Ok(RegisteredRoot { root, handle })
}

fn container(cgroup: &str) -> bool {
    cgroup.split(['/', '\n']).any(|part| {
        [
            "docker",
            "kubepods",
            "libpod",
            "lxc",
            "containerd",
            "machine.slice",
            "crio",
            "cri-containerd",
        ]
        .iter()
        .any(|prefix| {
            part == *prefix
                || part
                    .strip_prefix(prefix)
                    .is_some_and(|tail| tail.starts_with('-') || tail.starts_with('.'))
        })
    })
}

fn same_boundary(
    root: &Root,
    parent: &Identity,
    child: &Identity,
    evidence: &impl Evidence,
) -> bool {
    let base = &root.startup.identity.cgroup;
    if &child.cgroup == base {
        return &parent.cgroup == base;
    }
    if &parent.cgroup != base && parent.cgroup != child.cgroup {
        return false;
    }
    let unified = |s: &str| s.starts_with("0::/") && !s.contains('\n');
    #[cfg(feature = "memory-guard-drill")]
    {
        // 隔離演練專用：允許壓力工作位於獨立的臨時葉 cgroup（非 .service/.scope/.slice、非容器，
        // 且嚴格匹配演練指定的單一葉路徑），使後端與守護程序保持於限額 cgroup 之外。
        let path_tail = child.cgroup.strip_prefix("0::/").unwrap_or("");
        if unified(&child.cgroup)
            && !path_tail.is_empty()
            && !path_tail.split('/').any(|p| {
                matches!(p, "" | "." | "..")
                    || [".service", ".scope", ".slice"]
                        .iter()
                        .any(|suffix| p.ends_with(suffix))
            })
            && evidence.delegated_leaf(root, &child.cgroup)
        {
            return true;
        }
    }
    let Some(rest) = child
        .cgroup
        .strip_prefix(base.trim_end_matches('/'))
        .and_then(|rest| rest.strip_prefix('/'))
    else {
        return false;
    };
    unified(base)
        && unified(&child.cgroup)
        && !rest.is_empty()
        && !rest.split('/').any(|p| {
            matches!(p, "" | "." | "..")
                || [".service", ".scope", ".slice"]
                    .iter()
                    .any(|suffix| p.ends_with(suffix))
        })
        && evidence.delegated_leaf(root, &child.cgroup)
}

fn protected_process(child: &Identity) -> bool {
    child.pid <= 1
        || container(&child.cgroup)
        || cli::guard_service_command(child.exe.as_bytes())
        || matches!(
            child.exe.as_str(),
            "tap-code-server"
                | "tap-code-manager"
                | "dockerd"
                | "containerd"
                | "containerd-shim"
                | "runc"
                | "crun"
                | "conmon"
                | "systemd"
                | "systemd-run"
                | "lxc"
                | "lxc-start"
                | "nsenter"
                | "unshare"
        )
        || child.exe.starts_with("containerd-shim-")
        || cli::CLIS
            .iter()
            .any(|plugin| plugin.protects_memory_guard_process(child))
}

fn branch<P: Processes>(
    os: &mut P,
    root: &Root,
    parent_role: GuardParent,
    parent: &Identity,
    child: &Identity,
    evidence: &impl Evidence,
) -> GuardBranch {
    use GuardBranch::*;
    if protected_process(child) {
        return ProtectedService;
    }
    let launch_edge = matches!(parent_role, GuardParent::Root | GuardParent::Sandbox(_));
    if child.ppid != parent.pid
        || child.uids != root.startup.identity.uids
        || !same_boundary(root, parent, child, evidence)
    {
        // 不讀其他身分的引數。可能的沙箱入口若過不了主機邊界，仍要回報形狀未核對。
        return if launch_edge && root.kind == RootKind::Cli {
            Unknown
        } else {
            ProtectedService
        };
    }
    let launch = evidence.launch(root, parent, child);
    if launch == LaunchEvidence::Service {
        return ProtectedService;
    }
    let wrapper = cli::guard_is_shell(&child.exe)
        || matches!(
            child.exe.as_str(),
            "node" | "bun" | "deno" | "uvx" | "npx" | "perl" | "ruby" | "env"
        )
        || child.exe.starts_with("python");
    let argv = (launch_edge || wrapper).then(|| os.argv(child)).flatten();
    if argv.as_ref().is_some_and(GuardArgv::has_service_marker) {
        return ProtectedService;
    }
    if wrapper && argv.is_none() {
        return Unknown;
    }
    let result = if root.kind == RootKind::Terminal {
        cli::classify_proven_command(parent_role, child, launch)
    } else if let Some(plugin) = root.agent.as_deref().and_then(cli::of) {
        plugin.classify_memory_guard_child(&GuardProcessEdge {
            root: &root.startup.identity,
            parent,
            child,
            parent_role,
            version: root.version.as_deref(),
            launch,
            argv: argv.as_ref(),
        })
    } else {
        Unknown
    };
    // 只有外掛辨認到的沙箱入口可以改邊界。更換 mount／user 等 namespace 只允許在
    // 這兩個已核對的沙箱邊上，cgroup namespace、實際 cgroup 與主機 UID 仍照原規則核對。
    match result {
        Sandbox {
            boundary: GuardBoundary::PreparePid,
            ..
        } if child.namespaces[0] == parent.namespaces[0]
            && child.namespaces[3] == parent.namespaces[3] =>
        {
            result
        }
        Sandbox {
            boundary: GuardBoundary::EnterPid,
            ..
        } if child.namespaces[0] != parent.namespaces[0]
            && child.namespaces[3] == parent.namespaces[3]
            && os.is_child_pid_namespace(parent, child) =>
        {
            result
        }
        Sandbox {
            boundary: GuardBoundary::Same,
            ..
        } if child.namespaces == parent.namespaces => result,
        Sandbox { .. } => Unknown,
        Unknown | ProtectedService => result,
        _ if child.namespaces != parent.namespaces => Unknown,
        _ if child.exe == "bwrap" => ProtectedService,
        _ => result,
    }
}

fn advance(branch: GuardBranch) -> Option<GuardParent> {
    match branch {
        GuardBranch::Sandbox { stage, .. } => Some(GuardParent::Sandbox(stage)),
        GuardBranch::CommandExecutor => Some(GuardParent::CommandExecutor),
        GuardBranch::CommandProcess => Some(GuardParent::CommandProcess),
        _ => None,
    }
}

fn live_root<P: Processes>(os: &mut P, registered: &RegisteredRoot<P::Handle>) -> bool {
    let id = &registered.root.startup.identity;
    same_host(os, &registered.root)
        && matches!(os.wait(&registered.handle, Duration::ZERO), Ok(false))
        && os.process(id.pid).is_some_and(|p| p.identity == *id)
}

#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NotifyReason {
    VersionUnverified,
    ShapeUnrecognized,
}

#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NotifyOnly {
    pub session_id: String,
    pub agent: Option<String>,
    pub version: Option<String>,
    pub reason: NotifyReason,
}

pub fn select<P: Processes>(
    os: &mut P,
    roots: &[RegisteredRoot<P::Handle>],
    evidence: &impl Evidence,
) -> Result<Target, NoTarget> {
    select_with_diagnostics(os, roots, evidence).0
}

/// 即使同一輪找到其他合格對象，也將只提醒的會話、CLI 版本與原因交給控制端。
pub fn select_with_diagnostics<P: Processes>(
    os: &mut P,
    roots: &[RegisteredRoot<P::Handle>],
    evidence: &impl Evidence,
) -> (Result<Target, NoTarget>, Vec<NotifyOnly>) {
    let mut reasons = Vec::new();
    let selection = select_impl(os, roots, evidence, &mut reasons);
    (selection, reasons)
}

fn select_impl<P: Processes>(
    os: &mut P,
    roots: &[RegisteredRoot<P::Handle>],
    evidence: &impl Evidence,
    reasons: &mut Vec<NotifyOnly>,
) -> Result<Target, NoTarget> {
    if roots.is_empty() {
        return Err(NoTarget::NoVerifiedRoot);
    }
    let snapshot = os.snapshot()?;
    if snapshot.len() > MAX_PROCESSES || roots.len() > MAX_PROCESSES {
        return Err(NoTarget::ScanBudget);
    }
    let mut children: HashMap<u32, Vec<&Process>> = HashMap::new();
    let mut known = std::collections::HashSet::new();
    for item in &snapshot {
        let id = &item.identity;
        if !known.insert(id.pid) {
            return Err(NoTarget::IdentityUnavailable);
        }
        children.entry(id.ppid).or_default().push(item);
    }
    let protected: std::collections::HashSet<_> =
        roots.iter().map(|r| r.root.startup.identity.pid).collect();
    let mut unknown = false;
    let mut live = false;
    let mut best: Option<Target> = None;
    for registered in roots {
        let root = &registered.root;
        if root.kind == RootKind::Protected || !live_root(os, registered) {
            continue;
        }
        live = true;
        let reason = if root.cli_version_unverified() {
            Some(NotifyReason::VersionUnverified)
        } else {
            let identity = &root.startup.identity;
            let mut root_unknown = false;
            scan(
                os,
                root,
                identity,
                GuardParent::Root,
                &mut vec![identity],
                &children,
                &protected,
                evidence,
                &mut root_unknown,
                &mut best,
            )?;
            root_unknown.then_some(NotifyReason::ShapeUnrecognized)
        };
        if let Some(reason) = reason {
            unknown = true;
            reasons.push(NotifyOnly {
                session_id: root.owner_session_id.clone(),
                agent: root.agent.clone(),
                version: root.version.clone(),
                reason,
            });
        }
    }
    if let Some(target) = &best {
        if !revalidate(os, roots, target, evidence) {
            return Err(NoTarget::IdentityUnavailable);
        }
    }
    best.ok_or(if !live {
        NoTarget::NoVerifiedRoot
    } else if unknown {
        NoTarget::UnknownBranch
    } else {
        NoTarget::NoEligibleWork
    })
}

// 深度優先共用一條祖先鏈，只有取代最佳候選時才複製，避免寬樹耗盡掃描預算。
fn scan<'a, P: Processes>(
    os: &mut P,
    root: &Root,
    parent: &'a Identity,
    role: GuardParent,
    chain: &mut Vec<&'a Identity>,
    children: &HashMap<u32, Vec<&'a Process>>,
    protected: &std::collections::HashSet<u32>,
    evidence: &impl Evidence,
    unknown: &mut bool,
    best: &mut Option<Target>,
) -> Result<(), NoTarget> {
    let Some(next) = children.get(&parent.pid) else {
        return Ok(());
    };
    if chain.len() >= MAX_DEPTH {
        return Err(NoTarget::ScanBudget);
    }
    for item in next {
        let child = &item.identity;
        if protected.contains(&child.pid) {
            continue;
        }
        let classification = branch(os, root, role, parent, child, evidence);
        *unknown |= classification == GuardBranch::Unknown;
        let Some(role) = advance(classification) else {
            continue;
        };
        chain.push(child);
        if role == GuardParent::CommandProcess
            && item.rss >= MIN_RSS
            && best.as_ref().is_none_or(|best| {
                (std::cmp::Reverse(item.rss), child.start_ticks, child.pid)
                    < (
                        std::cmp::Reverse(best.rss),
                        best.process().start_ticks,
                        best.process().pid,
                    )
            })
        {
            *best = Some(Target {
                root: root.clone(),
                chain: chain.iter().map(|id| (**id).clone()).collect(),
                rss: item.rss,
            });
        }
        scan(
            os, root, child, role, chain, children, protected, evidence, unknown, best,
        )?;
        chain.pop();
    }
    Ok(())
}

/// 步驟③提供：每次發訊號重新核對設定、同步通道及水位，並讓撤權與短暫的寫入區互斥。
/// 不在等待退出時持有守衛；恢復、停用、失聯或根換代可取消升級。
pub trait Authority {
    fn authorized<T>(&mut self, root: &Root, send: impl FnOnce() -> T) -> Option<T>;

    /// 區分 TERM 與 KILL 階段的授權核對（預設委派至 [`Self::authorized`] 保持既有實作相容）。
    fn authorized_for<T>(
        &mut self,
        root: &Root,
        _signal: Signal,
        send: impl FnOnce() -> T,
    ) -> Option<T> {
        self.authorized(root, send)
    }

    /// 僅在核心 `os.signal` 確實送出訊號後通知呼叫端（寫入階段事件與計入冷卻／預算）。
    fn on_signal_sent(&mut self, _root: &Root, _signal: Signal) {}

    /// TERM 寬限等待期間是否採分段輪詢（預設 `None` 一次等完 `TERM_WAIT`；
    /// 守護程序轉接層可設為例如 200ms 以便等待期間即時排空控制通道、回心跳與取消升級）。
    fn wait_slice(&self) -> Option<Duration> {
        None
    }

    /// TERM 寬限等待期間每段結束時呼叫：回傳 `false` 代表已關閉、撤權、失聯或壓力緩解，提前取消升級 KILL。
    fn continue_waiting_for_kill(&mut self, _root: &Root) -> bool {
        true
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Outcome {
    Skipped,
    ExitedAfterTerm,
    ExitedAfterKill,
    TermOnly,
    ExitUnconfirmed,
}

fn revalidate<P: Processes>(
    os: &mut P,
    roots: &[RegisteredRoot<P::Handle>],
    target: &Target,
    evidence: &impl Evidence,
) -> bool {
    let Some(root) = roots.iter().find(|root| root.root == target.root) else {
        return false;
    };
    if !live_root(os, root) {
        return false;
    }
    let mut role = GuardParent::Root;
    for edge in target.chain.windows(2) {
        let (parent, expected) = (&edge[0], &edge[1]);
        let Some(child) = os.process(expected.pid) else {
            return false;
        };
        if child.identity != *expected
            || child.identity.ppid != parent.pid
            || roots
                .iter()
                .any(|root| root.root.startup.identity.pid == expected.pid)
        {
            return false;
        }
        let Some(next) = advance(branch(os, &target.root, role, parent, expected, evidence)) else {
            return false;
        };
        role = next;
        if expected == target.process() && child.rss < MIN_RSS {
            return false;
        }
    }
    role == GuardParent::CommandProcess
        && target.chain.iter().rev().all(|expected| {
            os.process(expected.pid)
                .is_some_and(|p| p.identity == *expected)
        })
        && matches!(os.wait(&root.handle, Duration::ZERO), Ok(false))
}

/// 呼叫者先持久化動作意圖，再呼叫這裡；錯誤不可回退用 PID 或把同一意圖自動重跑。
pub fn end<P: Processes, A: Authority>(
    os: &mut P,
    roots: &[RegisteredRoot<P::Handle>],
    target: &Target,
    evidence: &impl Evidence,
    authority: &mut A,
) -> std::io::Result<Outcome> {
    let fd = os.open(target.process().pid)?;
    let send = |os: &mut P, authority: &mut A, signal| -> std::io::Result<bool> {
        let sent = authority
            .authorized_for(&target.root, signal, || -> std::io::Result<bool> {
                if !os.wait(&fd, Duration::ZERO)? && revalidate(os, roots, target, evidence) {
                    os.signal(&fd, signal)?;
                    return Ok(true);
                }
                Ok(false)
            })
            .unwrap_or(Ok(false))?;
        if sent {
            authority.on_signal_sent(&target.root, signal);
        }
        Ok(sent)
    };
    if !send(os, authority, Signal::Term)? {
        return Ok(Outcome::Skipped);
    }
    if let Some(step) = authority.wait_slice().filter(|d| !d.is_zero()) {
        let mut waited = Duration::ZERO;
        while waited < TERM_WAIT {
            let slice = (TERM_WAIT - waited).min(step);
            if os.wait(&fd, slice)? {
                return Ok(Outcome::ExitedAfterTerm);
            }
            waited += slice;
            if !authority.continue_waiting_for_kill(&target.root) {
                return Ok(if os.wait(&fd, Duration::ZERO)? {
                    Outcome::ExitedAfterTerm
                } else {
                    Outcome::TermOnly
                });
            }
        }
    } else if os.wait(&fd, TERM_WAIT)? {
        return Ok(Outcome::ExitedAfterTerm);
    }
    if !send(os, authority, Signal::Kill)? {
        return Ok(if os.wait(&fd, Duration::ZERO)? {
            Outcome::ExitedAfterTerm
        } else {
            Outcome::TermOnly
        });
    }
    Ok(if os.wait(&fd, KILL_WAIT)? {
        Outcome::ExitedAfterKill
    } else {
        Outcome::ExitUnconfirmed
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io;

    fn process(pid: u32, ppid: u32, exe: &str, mib: u64) -> Process {
        Process {
            identity: Identity {
                pid,
                ppid,
                start_ticks: u64::from(pid),
                uids: [71; 4],
                namespaces: [(2, 3); 7],
                cgroup: "0::/system.slice/tap-code.service".into(),
                exe: exe.into(),
                exe_path: Some(format!("/usr/bin/{exe}")),
                image: (1, u64::from(pid)),
                exec_layout: (101, 201),
            },
            rss: mib * 1024 * 1024,
        }
    }

    fn root_of(p: &Process, agent: &str, version: &str) -> Root {
        Root {
            startup: StartupRoot {
                session_id: format!("session-{}", p.identity.pid),
                run_generation: uuid::Uuid::new_v4(),
                boot_id: uuid::Uuid::nil(),
                identity: p.identity.clone(),
            },
            owner_session_id: "main".into(),
            kind: RootKind::Cli,
            agent: Some(agent.into()),
            version: Some(version.into()),
        }
    }

    #[derive(Default)]
    struct Observed {
        entries: HashMap<u32, Process>,
        argv: HashMap<u32, Vec<u8>>,
        namespace_parents: Vec<((u64, u64), (u64, u64))>,
        /// 固定掃描結果，讓測試在選擇與重查中間改變身分。
        snapshot: Option<Vec<Process>>,
        sent: Vec<(u32, Signal)>,
        waits: Vec<Duration>,
        ignore_term: bool,
        exec_on_term: bool,
        clear_launcher_on_term: bool,
        reuse_on_open: Option<u32>,
    }
    impl Observed {
        fn new(items: impl IntoIterator<Item = Process>) -> Self {
            Self {
                entries: items.into_iter().map(|p| (p.identity.pid, p)).collect(),
                ..Self::default()
            }
        }
    }
    impl Processes for Observed {
        type Handle = (u32, u64);
        fn boot_id(&self) -> Option<uuid::Uuid> {
            Some(uuid::Uuid::nil())
        }
        fn owner_uid(&self) -> u32 {
            71
        }
        fn own_namespaces(&self) -> Option<[(u64, u64); 7]> {
            Some([(2, 3); 7])
        }
        fn process(&mut self, pid: u32) -> Option<Process> {
            self.entries.get(&pid).cloned()
        }
        fn snapshot(&mut self) -> Result<Vec<Process>, NoTarget> {
            Ok(self
                .snapshot
                .clone()
                .unwrap_or_else(|| self.entries.values().cloned().collect()))
        }
        fn argv(&mut self, id: &Identity) -> Option<GuardArgv> {
            match self.argv.get(&id.pid) {
                Some(bytes) if bytes.is_empty() => None,
                Some(bytes) => Some(GuardArgv::prefix(bytes.clone())),
                None => Some(GuardArgv::prefix(format!("{}\0", id.exe).into_bytes())),
            }
        }
        fn is_child_pid_namespace(&mut self, parent: &Identity, child: &Identity) -> bool {
            self.namespace_parents
                .contains(&(parent.namespaces[0], child.namespaces[0]))
        }
        fn open(&mut self, pid: u32) -> io::Result<Self::Handle> {
            let p = self.entries.get_mut(&pid).ok_or(io::ErrorKind::NotFound)?;
            if self.reuse_on_open == Some(pid) {
                p.identity.start_ticks += 1;
            }
            Ok((pid, p.identity.start_ticks))
        }
        fn wait(&mut self, &(pid, ticks): &Self::Handle, duration: Duration) -> io::Result<bool> {
            if duration != Duration::ZERO {
                self.waits.push(duration);
            }
            Ok(self
                .entries
                .get(&pid)
                .is_none_or(|p| p.identity.start_ticks != ticks))
        }
        fn signal(&mut self, &(pid, _): &Self::Handle, signal: Signal) -> io::Result<()> {
            self.sent.push((pid, signal));
            if signal == Signal::Kill || !self.ignore_term {
                self.entries.remove(&pid);
            } else if self.exec_on_term {
                self.entries.get_mut(&pid).unwrap().identity.exec_layout.1 += 100;
            }
            if signal == Signal::Term && self.clear_launcher_on_term {
                self.argv.remove(&11);
            }
            Ok(())
        }
    }

    struct Proof {
        edges: Vec<(Identity, Identity, LaunchEvidence)>,
        leaf: Option<String>,
    }
    impl Evidence for Proof {
        fn launch(&self, _: &Root, parent: &Identity, child: &Identity) -> LaunchEvidence {
            self.edges
                .iter()
                .find(|(p, c, _)| p == parent && c == child)
                .map_or(LaunchEvidence::Unknown, |(_, _, shape)| *shape)
        }
        fn delegated_leaf(&self, _: &Root, path: &str) -> bool {
            self.leaf.as_deref() == Some(path)
        }
    }

    struct Permit(usize);
    impl Authority for Permit {
        fn authorized<T>(&mut self, _: &Root, send: impl FnOnce() -> T) -> Option<T> {
            if self.0 == 0 {
                return None;
            }
            self.0 -= 1;
            Some(send())
        }
    }

    fn tree(agent: &str, version: &str) -> (Observed, RegisteredRoot<(u32, u64)>, Proof) {
        let exe = if agent == "claude" {
            "claude.exe"
        } else {
            agent
        };
        let cli = process(10, 2, exe, 4096);
        let mut shell = process(11, 10, "bash", 4096);
        let mut entries = Vec::new();
        let mut argv = HashMap::new();
        let host = cli.identity.namespaces;
        let mut sandbox = host;
        sandbox[0] = (2, 40);
        sandbox[2] = (2, 50);
        match agent {
            "claude" => {
                argv.insert(11, b"/bin/bash\0-c\0source /home/user/.claude/shell-snapshots/snapshot-bash-id.sh 2>/dev/null || true && shopt -u extglob && eval 'fixture'\0".to_vec());
            }
            "agy" => {
                let mut helper = process(14, 10, "agy", 8192);
                helper.identity.image = cli.identity.image;
                helper.identity.namespaces = sandbox;
                shell.identity.ppid = 14;
                shell.identity.namespaces = sandbox;
                argv.insert(14, b"/home/user/.local/bin/agy\0".to_vec());
                argv.insert(11, b"bash\0-c\0fixture\0".to_vec());
                entries.push(helper);
            }
            "codex" => {
                let mut launcher = process(14, 10, "codex", 8192);
                launcher.identity.image = cli.identity.image;
                let mut bwrap = process(15, 14, "bwrap", 8192);
                bwrap.identity.exe_path = Some("/tmp/test/codex-resources/bwrap".into());
                let mut helper = process(16, 15, "codex", 8192);
                helper.identity.image = cli.identity.image;
                helper.identity.namespaces = sandbox;
                shell.identity.ppid = 16;
                shell.identity.namespaces = sandbox;
                argv.insert(
                    14,
                    b"codex-linux-sandbox\0--sandbox-policy-cwd\0/project\0".to_vec(),
                );
                argv.insert(
                    11,
                    b"/bin/bash\0-c\0export __CODEX_SNAPSHOT_OVERRIDE_PATH=x; fixture\0".to_vec(),
                );
                entries.extend([launcher, bwrap, helper]);
            }
            _ => unreachable!(),
        }
        let proof = Proof {
            edges: Vec::new(),
            leaf: None,
        };
        let root = root_of(&cli, agent, version);
        let worker = |pid, exe, rss| {
            let mut p = process(pid, 11, exe, rss);
            p.identity.namespaces = shell.identity.namespaces;
            p
        };
        entries.extend([
            process(2, 1, "tap-code-server", 8192),
            cli,
            worker(12, "python3", 1600),
            worker(13, "compiler", 256),
        ]);
        entries.push(shell);
        let mut os = Observed::new(entries);
        os.argv = argv;
        os.namespace_parents.push((host[0], sandbox[0]));
        let registered = register(&mut os, root).unwrap();
        (os, registered, proof)
    }

    #[test]
    fn each_reviewed_cli_selects_only_the_largest_proven_work() {
        for (agent, version) in [
            ("agy", "1.5.25"),
            ("claude", "2.1.321"),
            ("codex", "0.170.0"),
            ("codex", "0.174.0"),
            ("agy", "1.6.0"),
        ] {
            let (mut os, root, proof) = tree(agent, version);
            let roots = [root];
            let target = select(&mut os, &roots, &NoEvidence).unwrap();
            assert_eq!(target.process().pid, 12);
            assert_eq!(
                end(&mut os, &roots, &target, &proof, &mut Permit(0)).unwrap(),
                Outcome::Skipped
            );
            assert!(os.sent.is_empty());
            assert_eq!(
                end(&mut os, &roots, &target, &proof, &mut Permit(2)).unwrap(),
                Outcome::ExitedAfterTerm
            );
            assert_eq!(os.sent, [(12, Signal::Term)]);
            assert_eq!(os.waits, [TERM_WAIT]);
        }
    }

    #[test]
    fn a_service_or_foreign_edge_excludes_the_whole_subtree() {
        let (mut os, root, mut proof) = tree("claude", "2.1.321");
        let cli = os.entries[&10].identity.clone();
        let mcp = process(20, 10, "bash", 5000);
        proof
            .edges
            .push((cli, mcp.identity.clone(), LaunchEvidence::Service));
        let mut foreign = process(26, 11, "worker", 5000);
        foreign.identity.uids[1] = 700;
        let mut namespace = process(28, 11, "worker", 5000);
        namespace.identity.namespaces[2] = (1, 4);
        let mut other_unit = process(30, 11, "worker", 5000);
        other_unit.identity.cgroup = "0::/system.slice/other.service".into();
        for p in [
            mcp,
            process(21, 20, "python3", 5000),
            process(22, 11, "rust-analyzer", 5000),
            process(23, 22, "bash", 5000),
            process(24, 11, "codex-code-mode-host", 5000),
            process(25, 24, "python3", 5000),
            foreign,
            process(27, 26, "python3", 5000),
            namespace,
            process(29, 28, "python3", 5000),
            other_unit,
            process(31, 11, "docker", 5000),
            process(32, 31, "python3", 5000),
            process(33, 99, "python3", 5000),
            process(34, 10, "node", 5000),
            process(35, 34, "python3", 5000),
            process(36, 11, "tap-code-server", 5000),
            process(37, 36, "python3", 5000),
            process(1, 11, "init", 5000),
            process(38, 11, "worker", 127),
        ] {
            os.entries.insert(p.identity.pid, p);
        }
        // 另一會話的根即使出現在此樹也不能用本會話的證據認領。
        let other = process(40, 11, "second-session", 5000);
        let mut second = root_of(&other, "", "");
        second.kind = RootKind::Protected;
        os.entries.insert(40, other);
        os.entries.insert(41, process(41, 40, "python3", 5000));
        let second = register(&mut os, second).unwrap();
        let roots = [root, second];
        assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 12);
        os.entries.remove(&12);
        os.entries.remove(&13);
        assert_eq!(
            select(&mut os, &roots, &proof).unwrap_err(),
            NoTarget::UnknownBranch
        );
        assert!(os.sent.is_empty());
    }

    #[test]
    fn registered_terminal_leaf_still_requires_a_proven_work_edge() {
        let terminal = process(10, 2, "bash", 4096);
        let mut task = process(11, 10, "python3", 128);
        task.identity.cgroup.push_str("/leaf-1");
        let mut root = root_of(&terminal, "", "");
        root.kind = RootKind::Terminal;
        let mut proof = Proof {
            edges: Vec::new(),
            leaf: Some(task.identity.cgroup.clone()),
        };
        let mut os = Observed::new([terminal.clone(), task.clone()]);
        let roots = [register(&mut os, root).unwrap()];
        assert_eq!(
            select(&mut os, &roots, &proof).unwrap_err(),
            NoTarget::UnknownBranch
        );
        proof.edges.push((
            terminal.identity.clone(),
            task.identity.clone(),
            LaunchEvidence::DirectTool,
        ));
        assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 11);
        proof.edges[0].2 = LaunchEvidence::Service;
        assert_eq!(
            select(&mut os, &roots, &proof).unwrap_err(),
            NoTarget::NoEligibleWork
        );
    }

    #[test]
    fn unknown_versions_wrappers_and_unchanged_pids_need_fresh_proof() {
        let original = process(10, 2, "agy", 1024);
        let shell = process(11, 10, "dash", 1024);
        let mut work = shell.clone();
        work.identity.exe = "python3".into();
        work.identity.image.1 += 300;
        work.identity.exec_layout.1 += 300;
        let mut root = root_of(&original, "agy", "1.5.25");
        root.kind = RootKind::Terminal;
        let old = LaunchProof {
            generation: root.startup.run_generation,
            parent: original.identity.clone(),
            child: shell.identity,
            launch: LaunchEvidence::ToolShell,
        };
        let mut os = Observed::new([original.clone(), work.clone()]);
        let roots = [register(&mut os, root.clone()).unwrap()];
        assert_eq!(
            select(&mut os, &roots, &old).unwrap_err(),
            NoTarget::UnknownBranch
        );
        let ready = LaunchProof {
            child: work.identity,
            launch: LaunchEvidence::DirectTool,
            ..old
        };
        assert_eq!(select(&mut os, &roots, &ready).unwrap().process().pid, 11);

        let stale = LaunchProof {
            generation: uuid::Uuid::new_v4(),
            ..ready
        };
        assert_eq!(
            select(&mut os, &roots, &stale).unwrap_err(),
            NoTarget::UnknownBranch
        );
    }

    #[test]
    fn missing_markers_and_foreign_pid_namespaces_remain_notify_only() {
        for (cli, ver, pid, args) in [
            ("claude", "2.1.321", 11, &b"bash\0-c\0plain shell\0"[..]),
            (
                "codex",
                "0.170.0",
                14,
                &b"codex\0--sandbox-policy-cwd\0/project\0"[..],
            ),
            ("codex", "0.170.0", 14, &b"codex-linux-sandbox\0"[..]),
            (
                "codex",
                "0.170.0",
                11,
                &b"bash\0-c\0no snapshot marker\0"[..],
            ),
            ("agy", "1.5.25", 14, &b"agy\0--different-mode\0"[..]),
        ] {
            let (mut os, root, _) = tree(cli, ver);
            os.argv.insert(pid, args.to_vec());
            let (target, notes) = select_with_diagnostics(&mut os, &[root], &NoEvidence);
            assert_eq!(target.unwrap_err(), NoTarget::UnknownBranch);
            assert_eq!(notes[0].agent.as_deref(), Some(cli));
            assert_eq!(notes[0].version.as_deref(), Some(ver));
            assert_eq!(notes[0].reason, NotifyReason::ShapeUnrecognized);
        }
        let (mut os, root, _) = tree("codex", "0.174.0");
        os.entries.get_mut(&15).unwrap().identity.exe_path = Some("/usr/bin/bwrap".into());
        assert_eq!(
            select(&mut os, &[root], &NoEvidence).unwrap_err(),
            NoTarget::UnknownBranch
        );
        let (mut os, root, _) = tree("agy", "1.5.25");
        os.namespace_parents.clear();
        assert_eq!(
            select(&mut os, &[root], &NoEvidence).unwrap_err(),
            NoTarget::UnknownBranch
        );
        let (mut os, root, _) = tree("agy", "1.5.25");
        os.entries.get_mut(&14).unwrap().identity.cgroup = "0::/docker/foreign".into();
        assert_eq!(
            select(&mut os, &[root], &NoEvidence).unwrap_err(),
            NoTarget::NoEligibleWork
        );
        let (mut os, root, _) = tree("agy", "1.5.25");
        let shell = &mut os.entries.get_mut(&11).unwrap().identity;
        shell.ppid = 10;
        shell.namespaces = [(2, 3); 7];
        os.entries.remove(&14);
        assert_eq!(
            select(&mut os, &[root], &NoEvidence).unwrap_err(),
            NoTarget::UnknownBranch
        );
    }

    #[test]
    fn sandboxes_select_a_single_exec_without_selecting_the_launchers() {
        for (agent, version) in [("codex", "0.170.0"), ("agy", "1.5.25")] {
            let (mut os, root, proof) = tree(agent, version);
            let shell = os.entries.remove(&11).unwrap();
            let mut sleep = process(11, shell.identity.ppid, "sleep", 128);
            sleep.identity.namespaces = shell.identity.namespaces;
            os.entries.insert(11, sleep);
            os.entries.remove(&12);
            os.entries.remove(&13);
            os.argv.insert(11, b"sleep\048\0".to_vec());
            if agent == "codex" {
                os.argv.insert(14, b"/root/.codex/tmp/arg0-linux/codex-arg0fixture/codex-linux-san\0--sandbox-policy-cwd\0/project\0".to_vec());
            }
            let roots = [root];
            assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 11);
            os.argv.insert(11, Vec::new());
            assert_eq!(
                select(&mut os, &roots, &proof).unwrap_err(),
                NoTarget::UnknownBranch
            );
        }
    }

    #[test]
    fn codex_sandbox_boundary_and_helper_identity_failures_are_reported() {
        for mismatch in [
            "launcher namespace",
            "helper image",
            "cgroup namespace",
            "uid",
            "unit",
        ] {
            let (mut os, root, proof) = tree("codex", "0.170.0");
            let pid = if mismatch == "launcher namespace" {
                14
            } else {
                16
            };
            let id = &mut os.entries.get_mut(&pid).unwrap().identity;
            match mismatch {
                "launcher namespace" => id.namespaces[2] = (2, 5),
                "helper image" => id.image = (1, 99),
                "cgroup namespace" => id.namespaces[3] = (2, 6),
                "uid" => id.uids[1] = 700,
                "unit" => id.cgroup = "0::/system.slice/other.service".into(),
                _ => unreachable!(),
            }
            let (target, notes) = select_with_diagnostics(&mut os, &[root], &proof);
            assert_eq!(target.unwrap_err(), NoTarget::UnknownBranch, "{mismatch}");
            assert_eq!(
                notes[0].reason,
                NotifyReason::ShapeUnrecognized,
                "{mismatch}"
            );
        }
    }

    #[test]
    fn cli_services_and_their_descendants_are_never_selected() {
        for (agent, version) in [("agy", "1.5.25"), ("codex", "0.170.0")] {
            let (mut os, root, proof) = tree(agent, version);
            for (pid, exe) in [(30, "node"), (32, "python3"), (34, "codex-code-mode-host")] {
                os.entries.insert(pid, process(pid, 10, exe, 8000));
                os.entries
                    .insert(pid + 1, process(pid + 1, pid, "worker", 8000));
            }
            os.argv
                .insert(30, b"node\0/path/stdio-service.js\0".to_vec());
            os.argv
                .insert(32, b"python3\0/path/stdio-service.py\0".to_vec());
            let roots = [root];
            assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 12);
            for service in [
                &b"bash\0-c\0npx -y @modelcontextprotocol/server-filesystem /test\0"[..],
                &b"bash\0-c\0uvx serena start-mcp-server\0"[..],
            ] {
                os.argv.insert(11, service.to_vec());
                assert!(select(&mut os, &roots, &proof).is_err());
            }
        }
    }

    #[test]
    fn nested_cli_commands_are_eligible_but_container_tools_are_not() {
        let (mut os, root, proof) = tree("codex", "0.170.0");
        let ns = os.entries[&11].identity.namespaces;
        let work = |pid, ppid, exe, rss| {
            let mut p = process(pid, ppid, exe, rss);
            p.identity.namespaces = ns;
            p
        };
        let nested = work(50, 11, "claude.exe", 8192);
        os.entries.insert(50, nested);
        os.argv.insert(50, b"claude\0-p\0fixture\0".to_vec());
        for (pid, exe) in [
            (70, "docker-compose"),
            (72, "docker"),
            (74, "podman"),
            (76, "kubectl"),
            (78, "nerdctl"),
            (80, "buildkitd"),
            (82, "python3"),
        ] {
            os.entries.insert(pid, work(pid, 11, exe, 12000));
            os.entries
                .insert(pid + 1, work(pid + 1, pid, "worker", 12000));
        }
        os.argv
            .insert(82, b"python3\0/usr/local/bin/podman-compose\0up\0".to_vec());
        let roots = [root];
        assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 50);
        os.entries.remove(&50);
        assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 12);
    }

    #[test]
    fn a_separately_registered_cli_root_and_its_descendants_are_protected() {
        let (mut os, root, proof) = tree("claude", "2.1.321");
        let cli = process(60, 11, "claude.exe", 9000);
        let other = root_of(&cli, "claude", "2.1.321");
        os.entries.insert(60, cli);
        os.entries.insert(61, process(61, 60, "worker", 12000));
        let roots = [root];
        assert_eq!(select(&mut os, &roots, &proof).unwrap().process().pid, 61);
        let other = register(&mut os, other).unwrap();
        let [root] = roots;
        assert_eq!(
            select(&mut os, &[root, other], &proof)
                .unwrap()
                .process()
                .pid,
            12
        );
    }

    #[test]
    fn old_or_unknown_versions_and_service_launchers_do_not_gain_authority() {
        for (cli, version) in [
            ("agy", "1.5.18"),
            ("claude", "2.1.320"),
            ("codex", "0.169.9"),
            ("codex", "unreadable"),
        ] {
            let (mut os, root, _) = tree(cli, version);
            let (target, notes) = select_with_diagnostics(&mut os, &[root], &NoEvidence);
            assert_eq!(target.unwrap_err(), NoTarget::UnknownBranch);
            assert_eq!(notes[0].reason, NotifyReason::VersionUnverified);
        }
        let (mut os, root, _) = tree("agy", "1.5.25");
        os.argv
            .insert(11, b"bash\0-c\0exec language-server --mcp\0".to_vec());
        assert_eq!(
            select(&mut os, &[root], &NoEvidence).unwrap_err(),
            NoTarget::NoEligibleWork
        );
    }

    #[test]
    fn an_old_snapshot_reparent_exit_or_reused_pid_cannot_send_term() {
        for changed in ["reparent", "exit", "reuse", "exec"] {
            let (mut os, root, proof) = tree("agy", "1.5.25");
            let roots = [root];
            let target = select(&mut os, &roots, &proof).unwrap();
            os.snapshot = Some(os.snapshot().unwrap());
            match changed {
                "reparent" => os.entries.get_mut(&11).unwrap().identity.ppid = 2,
                "exit" => {
                    os.entries.remove(&11);
                }
                "reuse" => {
                    os.reuse_on_open = Some(12);
                }
                "exec" => os.entries.get_mut(&12).unwrap().identity.image.1 += 800,
                _ => unreachable!(),
            }
            if changed != "reuse" {
                assert_eq!(
                    select(&mut os, &roots, &proof).unwrap_err(),
                    NoTarget::IdentityUnavailable,
                    "{changed}"
                );
            }
            assert_eq!(
                end(&mut os, &roots, &target, &proof, &mut Permit(2)).unwrap(),
                Outcome::Skipped
            );
            assert!(os.sent.is_empty());
        }
    }

    #[test]
    fn losing_the_launcher_shape_after_term_cancels_kill() {
        let (mut os, root, _) = tree("codex", "0.174.0");
        let roots = [root];
        let target = select(&mut os, &roots, &NoEvidence).unwrap();
        os.ignore_term = true;
        os.clear_launcher_on_term = true;
        assert_eq!(
            end(&mut os, &roots, &target, &NoEvidence, &mut Permit(2)).unwrap(),
            Outcome::TermOnly
        );
        assert_eq!(os.sent, [(12, Signal::Term)]);
    }

    #[test]
    fn only_one_kill_on_the_same_pidfd_when_still_authorized_and_unchanged() {
        for (permit, exec, expect) in [
            (2, false, Outcome::ExitedAfterKill),
            (1, false, Outcome::TermOnly),
            (2, true, Outcome::TermOnly),
        ] {
            let (mut os, root, proof) = tree("claude", "2.1.321");
            let roots = [root];
            let target = select(&mut os, &roots, &proof).unwrap();
            os.ignore_term = true;
            os.exec_on_term = exec;
            assert_eq!(
                end(&mut os, &roots, &target, &proof, &mut Permit(permit)).unwrap(),
                expect
            );
            if expect == Outcome::ExitedAfterKill {
                assert_eq!(os.sent, [(12, Signal::Term), (12, Signal::Kill)]);
                assert_eq!(os.waits, [TERM_WAIT, KILL_WAIT]);
            } else {
                assert_eq!(os.sent, [(12, Signal::Term)]);
                assert_eq!(os.waits, [TERM_WAIT]);
            }
        }
    }
}
