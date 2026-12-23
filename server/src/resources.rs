//! 這台機器的資源（「本机」那一頁；標籤列右邊與手機抽屜底部的摘要）：整台的 CPU 與記憶體、
//! 每個會話（CLI 連同它開的程式、會話裡另外開的終端）各佔多少，以及已結束的會話留下來還在跑的程式。
//! 程序與整台的數字照 system.rs 問（Linux 讀 /proc）。能結束的只有會話開的程式（CLI 本身、會話的終端、保管程序與 Tap-Code 自己都不行），
//! 結束前先比對啟動時間，不會打到 PID 已經換了人用的程序。會話結束 `REAP_AFTER` 之後，它留下來的
//! 程式自動結束（`spawn_reaper`）：開發伺服器、沒跑完的測試不再一直佔著 CPU 與記憶體。
//!
//! Windows 不讀別的程序的父程序與環境變數：程序只列各會話的 Job Object 裡的（後端記著的，見 system/job.rs），
//! 歸屬照 Job 分（`attribute_jobs`），結束照 Job 確認（還在那個會話的 Job 裡、啟動時間沒變才結束，沒有「先請它
//! 自己結束」這一步）。後端重啟時保管程序也已結束的會話，Job 的名稱已經不在，它留下的程式認不出來、不收。

#[cfg(not(windows))]
use crate::system::process::Signal;
use crate::system::{self, Cpu, Proc};
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};
use tokio::sync::{watch, Notify};

/// 會話開的程式都帶著這個環境變數（值是會話 ID，見 sessions.rs 啟動 CLI 的地方）：會話結束後留下來、
/// 父程序已經不在的，照它認出是哪個會話開的。
pub const SESSION_ENV: &str = "TAP_CODE_SESSION";

/// 上一次量的超過這麼久就不拿來算，重新量兩次（中間隔 `GAP`）。
const STALE: Duration = Duration::from_secs(30);
const GAP: Duration = Duration::from_millis(300);
/// 結束程式：先請它自己結束，這麼久之後還在（同一個啟動時間）的強制結束（Windows 沒有「先請它結束」這一步）。
#[cfg(not(windows))]
const GRACE: Duration = Duration::from_secs(3);
/// 每個會話、留下來的程式最多列幾個（照 CPU 與記憶體排在前面的）。
const LIST_LIMIT: usize = 40;
/// 會話結束後等這麼久再收掉它留下的程式：CLI 先自己收尾，頁面先看到會話已結束。
pub const REAP_AFTER: Duration = Duration::from_secs(10);
/// 後端剛啟動時等這麼久才收第一次：保管程序拿著的會話先接回來。之後每隔 `SWEEP_EVERY` 再看一次，
/// 收掉沒有通知到的（例如後端啟動時才標成已結束的會話留下的）。
const FIRST_SWEEP: Duration = Duration::from_secs(60);
const SWEEP_EVERY: Duration = Duration::from_secs(10 * 60);
/// 自動結束的記錄：「本机」頁列出最近一天內的，最多幾筆。
const REAPED_KEEP: usize = 30;
const REAPED_FOR_MS: u64 = 24 * 3_600_000;

/// 一個會話的程序從哪裡長出來：CLI（或終端會話的殼層）與會話裡另外開的終端。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Owner {
    /// 頁面上歸在哪個會話（會話裡另外開的終端歸在它的主會話）。
    pub session: String,
    pub roots: Vec<Root>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Root {
    pub pid: u32,
    /// 會話本身（CLI）還是會話裡另外開的終端：都不能從這裡結束。
    pub terminal: bool,
}

/// 程序歸給誰：哪個會話（`owners` 的第幾個），是不是那個會話的根（CLI、終端本身）。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Belongs {
    Session {
        owner: usize,
        root: Option<bool>,
    },
    /// 已結束的會話留下來的（照環境變數認出的會話 ID）。
    Leftover(String),
}

/// 把程序分給會話：CLI 的子孫與同一個終端工作階段的（CLI 是領頭時；`nohup … &` 開的開發伺服器父程序
/// 已經結束、但還在同一個工作階段），再來是環境變數帶著會話 ID 的（自己開了新工作階段的、會話已經
/// 結束的）。`environ` 讀程序的環境變數（測試換成假的）。
pub fn attribute(
    procs: &[Proc],
    owners: &[Owner],
    environ: impl Fn(u32) -> Option<String>,
) -> HashMap<u32, Belongs> {
    let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
    let by_pid: HashMap<u32, &Proc> = procs.iter().map(|proc| (proc.pid, proc)).collect();
    for proc in procs {
        children.entry(proc.ppid).or_default().push(proc.pid);
    }
    let mut out: HashMap<u32, Belongs> = HashMap::new();
    for (index, owner) in owners.iter().enumerate() {
        for root in &owner.roots {
            if !by_pid.contains_key(&root.pid) {
                continue;
            }
            out.insert(
                root.pid,
                Belongs::Session {
                    owner: index,
                    root: Some(root.terminal),
                },
            );
            let mut stack = vec![root.pid];
            while let Some(pid) = stack.pop() {
                for child in children.get(&pid).into_iter().flatten() {
                    if !out.contains_key(child) {
                        out.insert(
                            *child,
                            Belongs::Session {
                                owner: index,
                                root: None,
                            },
                        );
                        stack.push(*child);
                    }
                }
            }
            if by_pid
                .get(&root.pid)
                .is_some_and(|proc| proc.sid == root.pid)
            {
                for proc in procs {
                    if proc.sid == root.pid && !out.contains_key(&proc.pid) {
                        out.insert(
                            proc.pid,
                            Belongs::Session {
                                owner: index,
                                root: None,
                            },
                        );
                    }
                }
            }
        }
    }
    let running: HashMap<&str, usize> = owners
        .iter()
        .enumerate()
        .map(|(index, owner)| (owner.session.as_str(), index))
        .collect();
    for proc in procs {
        // 核心的執行緒（沒有常駐記憶體）、殭屍程序不算。
        if out.contains_key(&proc.pid) || proc.memory == 0 || proc.zombie {
            continue;
        }
        let Some(session) = environ(proc.pid) else {
            continue;
        };
        let belongs = match running.get(session.as_str()) {
            Some(&owner) => Belongs::Session { owner, root: None },
            None => Belongs::Leftover(session),
        };
        out.insert(proc.pid, belongs);
    }
    // 留下來的程式，它的子孫也算（環境變數可能被清掉）。
    let leftovers: Vec<(u32, String)> = out
        .iter()
        .filter_map(|(pid, belongs)| match belongs {
            Belongs::Leftover(session) => Some((*pid, session.clone())),
            _ => None,
        })
        .collect();
    for (pid, session) in leftovers {
        let mut stack = vec![pid];
        while let Some(pid) = stack.pop() {
            for child in children.get(&pid).into_iter().flatten() {
                if !out.contains_key(child) {
                    out.insert(*child, Belongs::Leftover(session.clone()));
                    stack.push(*child);
                }
            }
        }
    }
    out
}

/// 照各會話的 Job 分（Windows，`jobs` 是各會話的 Job 裡現在有哪些程序）：Job 裡有哪個執行中會話的根（CLI、
/// 會話裡另外開的終端）就歸那個會話，Job 是執行中會話自己的（會話 ID 一樣）也是；不然是那個會話留下來的。
pub fn attribute_jobs(owners: &[Owner], jobs: &[(String, Vec<u32>)]) -> HashMap<u32, Belongs> {
    let roots: HashMap<u32, (usize, bool)> = owners
        .iter()
        .enumerate()
        .flat_map(|(index, owner)| {
            owner
                .roots
                .iter()
                .map(move |root| (root.pid, (index, root.terminal)))
        })
        .collect();
    let mut out = HashMap::new();
    for (session, members) in jobs {
        let owner = members
            .iter()
            .find_map(|pid| roots.get(pid).map(|(index, _)| *index))
            .or_else(|| owners.iter().position(|owner| &owner.session == session));
        for pid in members {
            let belongs = match owner {
                Some(owner) => Belongs::Session {
                    owner,
                    root: roots
                        .get(pid)
                        .filter(|(index, _)| *index == owner)
                        .map(|(_, terminal)| *terminal),
                },
                None => Belongs::Leftover(session.clone()),
            };
            out.entry(*pid).or_insert(belongs);
        }
    }
    out
}

/// 這一刻的程序：Unix 是整台的；Windows 只有各會話的 Job 裡的（見最上面的說明）。
fn processes() -> Vec<Proc> {
    #[cfg(windows)]
    {
        system::job::kept_processes()
    }
    #[cfg(not(windows))]
    {
        system::processes()
    }
}

/// 程序歸給誰：Unix 照程序樹、工作階段與環境變數（`attribute`）；Windows 照各會話的 Job（`attribute_jobs`）。
fn belongs(procs: &[Proc], owners: &[Owner]) -> HashMap<u32, Belongs> {
    #[cfg(windows)]
    {
        let _ = procs;
        attribute_jobs(owners, &system::job::kept_members())
    }
    #[cfg(not(windows))]
    {
        attribute(procs, owners, session_env)
    }
}

/// 程序環境變數裡的會話 ID（讀不到、沒有的是 None）。只找這一個，其他的不留。Tap-Code 自己的後端與
/// 保管程序不算：從某個會話裡開的（測試用的）後端也帶著那個會話的 ID，但它們不是會話開的程式。
#[cfg_attr(windows, allow(dead_code))]
fn session_env(pid: u32) -> Option<String> {
    if is_tap_code(pid) {
        return None;
    }
    system::env_var(pid, SESSION_ENV).filter(|value| !value.is_empty() && value.len() <= 64)
}

/// 是不是 Tap-Code 自己的程序（後端、保管程序，不論是哪一個資料目錄的）。Windows 讀不到別的程序的命令列，
/// 照執行檔的名稱。
fn is_tap_code(pid: u32) -> bool {
    #[cfg(windows)]
    {
        system::name(pid).is_some_and(|name| name.eq_ignore_ascii_case("tap-code-server"))
    }
    #[cfg(not(windows))]
    {
        system::args(pid).is_some_and(|args| system::program_name(&args) == Some("tap-code-server"))
    }
}

/// 自動收掉的一組程式：留下來的程式連同它開的子程序算一組（「本机」頁一列）。
#[derive(Clone, Debug, PartialEq)]
struct Reaped {
    at: u64,
    /// 哪個會話開的（會話裡另外開的終端寫它的主會話）。
    session: String,
    command: String,
    /// 這一組一共幾個程序、佔了多少記憶體（位元組）。
    count: usize,
    memory: u64,
}

/// 要收的程序：`attribute` 認出是留下來的、會話可以收（`due`）的。Tap-Code 自己的程序（`is_tap_code`）
/// 與它們的子孫不碰：後端剛啟動、保管程序拿著的 CLI 還沒接回來時沒有歸屬，看起來像留下來的；別的
/// Tap-Code（測試用的）開的也不歸這裡管。回傳每一組：最上面那個與整組（含它自己）。
fn reapable(
    procs: &[Proc],
    belongs: &HashMap<u32, Belongs>,
    due: impl Fn(&str) -> bool,
    is_tap_code: impl Fn(u32) -> bool,
) -> Vec<(u32, String, Vec<u32>)> {
    let by_pid: HashMap<u32, &Proc> = procs.iter().map(|proc| (proc.pid, proc)).collect();
    let mut tap_code: HashMap<u32, bool> = HashMap::new();
    let mut guarded = |pid: u32| {
        // 往上找到 init 為止；途中有 Tap-Code 的程序就不碰（同一條路上的結果記住）。
        let mut chain = Vec::new();
        let mut current = pid;
        let found = loop {
            if let Some(known) = tap_code.get(&current) {
                break *known;
            }
            chain.push(current);
            if is_tap_code(current) {
                break true;
            }
            match by_pid.get(&current) {
                Some(proc) if proc.ppid > 1 && proc.ppid != current => current = proc.ppid,
                _ => break false,
            }
        };
        for pid in chain {
            tap_code.insert(pid, found);
        }
        found
    };
    let picked: HashMap<u32, String> = procs
        .iter()
        .filter_map(|proc| match belongs.get(&proc.pid) {
            Some(Belongs::Leftover(session)) if due(session) && !guarded(proc.pid) => {
                Some((proc.pid, session.clone()))
            }
            _ => None,
        })
        .collect();
    let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
    for proc in procs {
        if picked.contains_key(&proc.pid) {
            children.entry(proc.ppid).or_default().push(proc.pid);
        }
    }
    let mut groups: Vec<(u32, String, Vec<u32>)> = picked
        .iter()
        .filter(|(pid, _)| {
            by_pid
                .get(pid)
                .is_none_or(|proc| !picked.contains_key(&proc.ppid))
        })
        .map(|(pid, session)| {
            let mut members = vec![*pid];
            let mut index = 0;
            while index < members.len() {
                members.extend(children.get(&members[index]).into_iter().flatten());
                index += 1;
            }
            (*pid, session.clone(), members)
        })
        .collect();
    groups.sort_by_key(|(pid, _, _)| *pid);
    groups
}

/// 先請這些程序自己結束，`GRACE` 之後還在（同一個啟動時間、不是殭屍）的強制結束（在另一條執行緒等）。
/// Windows 沒有「請它自己結束」：還在某個會話的 Job 裡、啟動時間沒變的直接結束（`system::job::end_kept`）。
fn end(targets: Vec<(u32, u64)>) {
    #[cfg(windows)]
    {
        for (pid, start) in targets {
            system::job::end_kept(pid, start);
        }
    }
    #[cfg(not(windows))]
    end_unix(targets);
}

#[cfg(not(windows))]
fn end_unix(targets: Vec<(u32, u64)>) {
    for (pid, _) in &targets {
        signal(*pid, Signal::Terminate);
    }
    std::thread::spawn(move || {
        std::thread::sleep(GRACE);
        for (pid, start) in targets {
            if system::process(pid).is_some_and(|proc| proc.start == start && !proc.zombie) {
                signal(pid, Signal::Kill);
            }
        }
    });
}

fn reap_signal() -> &'static Notify {
    static SIGNAL: OnceLock<Notify> = OnceLock::new();
    SIGNAL.get_or_init(Notify::new)
}

/// 有會話結束了：`REAP_AFTER` 之後收掉它留下的程式。
pub fn reap_soon() {
    reap_signal().notify_one();
}

/// 背景收掉已結束的會話留下的程式：後端剛啟動等 `FIRST_SWEEP` 收一次，之後每 `SWEEP_EVERY` 再看一次；
/// 有會話結束時（`reap_soon`）改成等到最早結束的那一個滿 `REAP_AFTER`（`Manager::next_reap`）。
/// 不是每次通知都從頭等 `REAP_AFTER`：前一個還在等時又結束一個，後一個就要多等一輪。
pub fn spawn_reaper(state: Arc<crate::AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let mut wait = FIRST_SWEEP;
        loop {
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = tokio::time::sleep(wait) => {}
                _ = reap_signal().notified() => {
                    wait = state.sessions.next_reap().unwrap_or(wait);
                    continue;
                }
            }
            let reaping = Arc::clone(&state);
            let _ = tokio::task::spawn_blocking(move || reaping.sessions.reap_leftovers()).await;
            wait = state.sessions.next_reap().unwrap_or(SWEEP_EVERY);
        }
    });
}

/// 程序的命令列（太長的截掉），讀不到時用 comm。
fn command_line(pid: u32) -> String {
    let text = system::args(pid)
        .map(|args| args.join(" "))
        .filter(|text| !text.is_empty())
        .or_else(|| system::name(pid))
        .unwrap_or_default();
    text.chars().take(300).collect()
}

struct Sample {
    at: Instant,
    machine: Cpu,
    /// 摘要只量執行內核，詳情則沿用程序清單裡的那一筆。
    kernel: Option<Proc>,
    /// 每個程序（PID、啟動時間）用掉的刻度；只有看細節時才量。
    procs: Option<Vec<Proc>>,
}

/// 量的狀態：上一次量的，下一次照它算這段時間用掉多少（有人看才量，不另外開執行緒常駐）。
#[derive(Default)]
pub struct Resources {
    last: Mutex<Option<Sample>>,
    /// 自動收掉的（新的在前，最多 `REAPED_KEEP` 筆；只在記憶體裡，後端重啟就清掉）。
    reaped: Mutex<VecDeque<Reaped>>,
}

/// 整個後端共用一份（各裝置、各頁面的請求接著同一個上一次算）。
pub fn resources() -> &'static Resources {
    static RESOURCES: std::sync::OnceLock<Resources> = std::sync::OnceLock::new();
    RESOURCES.get_or_init(Resources::default)
}

impl Resources {
    /// 跟上一次比（太久以前的不算：量兩次、中間隔一下），回傳兩次的量。`detail` 時連程序一起量。
    fn measure(&self, detail: bool) -> Option<(Sample, Sample)> {
        // 不拿走上一次的：摘要與細節（不同的頁面、裝置）交錯著問時，各自都接得上。
        let previous = self
            .last
            .lock()
            .unwrap()
            .as_ref()
            .filter(|sample| sample.at.elapsed() < STALE && (!detail || sample.procs.is_some()))
            .map(|sample| Sample {
                at: sample.at,
                machine: sample.machine,
                kernel: sample.kernel.clone(),
                procs: if detail { sample.procs.clone() } else { None },
            });
        let take = || {
            let at = Instant::now();
            let machine = system::cpu()?;
            let pid = std::process::id();
            let procs = detail.then(processes);
            let kernel = match &procs {
                // Windows 的程序清單只有會話的 Job 裡的，執行內核自己另外問。
                Some(procs) => procs
                    .iter()
                    .find(|proc| proc.pid == pid)
                    .cloned()
                    .or_else(|| cfg!(windows).then(|| system::process(pid)).flatten()),
                None => system::process(pid),
            };
            Some(Sample {
                at,
                machine,
                kernel,
                procs,
            })
        };
        let previous = match previous {
            Some(previous) => previous,
            None => {
                let first = take()?;
                std::thread::sleep(GAP);
                first
            }
        };
        // 兩次之間至少隔 `GAP`（幾台裝置幾乎同時問時，間隔太短算不出 CPU）。
        if let Some(rest) = GAP.checked_sub(previous.at.elapsed()) {
            std::thread::sleep(rest);
        }
        let current = take()?;
        Some((previous, current))
    }

    fn keep(&self, sample: Sample) {
        let mut last = self.last.lock().unwrap();
        // 摘要（沒量程序清單）不蓋掉看細節時剛量的，細節的下一次才有得比；細節的那一份過期了就換掉。
        if sample.procs.is_some()
            || last
                .as_ref()
                .is_none_or(|kept| kept.procs.is_none() || kept.at.elapsed() >= STALE)
        {
            *last = Some(sample);
        }
    }

    /// 整台的摘要與執行內核本身的 CPU 和記憶體。
    pub fn summary(&self) -> Value {
        let Some((previous, current)) = self.measure(false) else {
            return json!({ "at": crate::storage::now() });
        };
        let value = summary_value(&previous, &current);
        self.keep(current);
        value
    }

    /// 細節：整台的摘要，加上每個會話與留下來的程式各佔多少。`own` 是 Tap-Code 後端自己的 PID。
    pub fn detail(
        &self,
        owners: &[Owner],
        own: u32,
        ports: impl Fn(&[u32]) -> HashMap<u32, Vec<u16>>,
        parent_of: impl Fn(&str) -> Option<String>,
    ) -> Value {
        let Some((previous, current)) = self.measure(true) else {
            return json!({ "at": crate::storage::now() });
        };
        let mut value = machine_value(&previous.machine, &current.machine);
        let procs = current.procs.clone().unwrap_or_default();
        let before: HashMap<(u32, u64), u64> = previous
            .procs
            .iter()
            .flatten()
            .map(|proc| ((proc.pid, proc.start), proc.cpu))
            .collect();
        let elapsed = current.machine.total.saturating_sub(previous.machine.total);
        let usage = |proc: &Proc| {
            let used = before
                .get(&(proc.pid, proc.start))
                .map(|cpu| proc.cpu.saturating_sub(*cpu))
                .unwrap_or(0);
            cpu_share(used, elapsed)
        };
        let entry = |proc: &Proc, root: Option<bool>, ports: &HashMap<u32, Vec<u16>>| {
            let mut item = json!({
                "pid": proc.pid,
                "start": proc.start,
                "command": command_line(proc.pid),
                "cpu": usage(proc),
                "memory": proc.memory,
                "since": proc.since,
            });
            if let Some(found) = ports
                .get(&proc.pid)
                .filter(|found| root.is_none() && !found.is_empty())
            {
                item["ports"] = json!(found);
            }
            if let Some(terminal) = root {
                item["root"] = json!(if terminal { "terminal" } else { "cli" });
            }
            item
        };
        let belongs = belongs(&procs, owners);
        let listed: Vec<u32> = belongs.keys().copied().collect();
        let ports = ports(&listed);
        let mut sessions: Vec<(f64, u64, Value)> = Vec::new();
        for (index, owner) in owners.iter().enumerate() {
            let mut members: Vec<(&Proc, Option<bool>)> = procs
                .iter()
                .filter_map(|proc| match belongs.get(&proc.pid) {
                    Some(Belongs::Session { owner, root }) if *owner == index => {
                        Some((proc, *root))
                    }
                    _ => None,
                })
                .collect();
            if members.is_empty() {
                continue;
            }
            let cpu = round(members.iter().map(|(proc, _)| usage(proc)).sum());
            let memory: u64 = members.iter().map(|(proc, _)| proc.memory).sum();
            // 會話本身在最前面，其他照 CPU、記憶體排。
            members.sort_by(|a, b| {
                b.1.is_some()
                    .cmp(&a.1.is_some())
                    .then(usage(b.0).total_cmp(&usage(a.0)))
                    .then(b.0.memory.cmp(&a.0.memory))
            });
            let count = members.len();
            let list: Vec<Value> = members
                .into_iter()
                .take(LIST_LIMIT)
                .map(|(proc, root)| entry(proc, root, &ports))
                .collect();
            sessions.push((
                cpu,
                memory,
                json!({ "id": owner.session, "cpu": cpu, "memory": memory, "count": count, "processes": list }),
            ));
        }
        sessions.sort_by(|a, b| b.0.total_cmp(&a.0).then(b.1.cmp(&a.1)));
        let mut leftovers: Vec<(&Proc, String)> = procs
            .iter()
            .filter_map(|proc| match belongs.get(&proc.pid) {
                Some(Belongs::Leftover(session)) => {
                    Some((proc, parent_of(session).unwrap_or_else(|| session.clone())))
                }
                _ => None,
            })
            .collect();
        leftovers.sort_by(|a, b| {
            usage(b.0)
                .total_cmp(&usage(a.0))
                .then(b.0.memory.cmp(&a.0.memory))
        });
        let leftovers: Vec<Value> = leftovers
            .into_iter()
            .take(LIST_LIMIT)
            .map(|(proc, session)| {
                let mut item = entry(proc, None, &ports);
                item["session"] = json!(session);
                item
            })
            .collect();
        value["sessions"] = json!(sessions
            .into_iter()
            .map(|(_, _, item)| item)
            .collect::<Vec<_>>());
        value["leftovers"] = json!(leftovers);
        value["reaped"] = self.reaped_value();
        if let Some(proc) = procs.iter().find(|proc| proc.pid == own) {
            value["tapCode"] = json!({ "cpu": usage(proc), "memory": proc.memory });
        }
        self.keep(current);
        value
    }

    /// 結束一個會話開的程式（連同它的子孫）：先請它們自己結束，`GRACE` 之後還在的強制結束。CLI 本身、
    /// 會話的終端不行（要結束就結束會話、關掉終端），不是會話開的也不行。回傳結束了幾個程序。
    pub fn terminate(&self, owners: &[Owner], pid: u32, start: u64) -> Result<usize> {
        let procs = processes();
        if !procs
            .iter()
            .any(|proc| proc.pid == pid && proc.start == start)
        {
            bail!("这个程序已经结束了");
        }
        let belongs = belongs(&procs, owners);
        match belongs.get(&pid) {
            Some(Belongs::Session { root: Some(_), .. }) => {
                bail!("这是会话本身，要结束请结束会话或关掉终端")
            }
            Some(_) => {}
            None => bail!("只能结束会话开的程序"),
        }
        let mut children: HashMap<u32, Vec<u32>> = HashMap::new();
        for proc in &procs {
            children.entry(proc.ppid).or_default().push(proc.pid);
        }
        let roots: HashSet<u32> = owners
            .iter()
            .flat_map(|owner| owner.roots.iter().map(|root| root.pid))
            .collect();
        let starts: HashMap<u32, u64> = procs.iter().map(|proc| (proc.pid, proc.start)).collect();
        let mut targets = vec![pid];
        let mut index = 0;
        while index < targets.len() {
            for child in children.get(&targets[index]).into_iter().flatten() {
                if !roots.contains(child) && !targets.contains(child) {
                    targets.push(*child);
                }
            }
            index += 1;
        }
        let targets: Vec<(u32, u64)> = targets
            .into_iter()
            .filter_map(|pid| Some((pid, *starts.get(&pid)?)))
            .collect();
        let count = targets.len();
        end(targets);
        Ok(count)
    }

    /// 收掉已結束的會話留下來的程式（見 `reapable`）：`due` 說哪個會話可以收，`parent_of` 把會話裡另外
    /// 開的終端換成它的主會話（記錄上寫主會話）。記下收了什麼，「本机」頁列出。回傳收掉幾個程序。
    pub fn reap(
        &self,
        owners: &[Owner],
        due: impl Fn(&str) -> bool,
        parent_of: impl Fn(&str) -> Option<String>,
    ) -> usize {
        let procs = processes();
        let belongs = belongs(&procs, owners);
        // Windows：已結束、可以收的會話的 Job 裡已經沒有程序了，就不再記著（名稱跟著不見）。
        #[cfg(windows)]
        for (session, members) in system::job::kept_members() {
            if members.is_empty() && due(&session) {
                system::job::forget(&session);
            }
        }
        let groups = reapable(&procs, &belongs, &due, is_tap_code);
        if groups.is_empty() {
            return 0;
        }
        let by_pid: HashMap<u32, &Proc> = procs.iter().map(|proc| (proc.pid, proc)).collect();
        let now = crate::storage::now();
        let mut targets = Vec::new();
        let mut reaped = self.reaped.lock().unwrap();
        for (top, session, members) in groups {
            reaped.push_front(Reaped {
                at: now,
                session: parent_of(&session).unwrap_or(session),
                command: command_line(top),
                count: members.len(),
                memory: members
                    .iter()
                    .filter_map(|pid| by_pid.get(pid))
                    .map(|proc| proc.memory)
                    .sum(),
            });
            targets.extend(
                members
                    .iter()
                    .filter_map(|pid| Some((*pid, by_pid.get(pid)?.start))),
            );
        }
        reaped.truncate(REAPED_KEEP);
        drop(reaped);
        let count = targets.len();
        end(targets);
        count
    }

    /// 最近一天內自動收掉的（新的在前）。
    fn reaped_value(&self) -> Value {
        let since = crate::storage::now().saturating_sub(REAPED_FOR_MS);
        json!(self
            .reaped
            .lock()
            .unwrap()
            .iter()
            .filter(|item| item.at >= since)
            .map(|item| json!({
                "at": item.at,
                "session": item.session,
                "command": item.command,
                "count": item.count,
                "memory": item.memory,
            }))
            .collect::<Vec<_>>())
    }
}

/// 送出就好：程序已經結束、不給送的都不管，下一輪照樣看得到還在不在。
#[cfg(not(windows))]
fn signal(pid: u32, signal: Signal) {
    let _ = system::process::signal(pid, signal);
}

fn round(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

fn cpu_share(used: u64, elapsed: u64) -> f64 {
    if elapsed == 0 {
        0.0
    } else {
        round(used as f64 / elapsed as f64 * 100.0)
    }
}

fn summary_value(previous: &Sample, current: &Sample) -> Value {
    let mut value = machine_value(&previous.machine, &current.machine);
    // macOS 只能讀到 BSD 資訊時，常駐記憶體為 0，不能當成執行內核的取樣。
    if let Some(kernel) = current.kernel.as_ref().filter(|proc| proc.memory > 0) {
        let used = previous
            .kernel
            .as_ref()
            .filter(|before| (before.pid, before.start) == (kernel.pid, kernel.start))
            .map_or(0, |before| kernel.cpu.saturating_sub(before.cpu));
        let elapsed = current.machine.total.saturating_sub(previous.machine.total);
        value["tapCode"] = json!({ "cpu": cpu_share(used, elapsed), "memory": kernel.memory });
    }
    value
}

/// 整台的：CPU 佔整台的百分比（兩次之間）、核心數、負載、記憶體（一共與用掉的）。
fn machine_value(previous: &Cpu, current: &Cpu) -> Value {
    let total = current.total.saturating_sub(previous.total);
    let idle = current.idle.saturating_sub(previous.idle);
    let mut value = json!({
        "at": crate::storage::now(),
        "cores": current.cores,
        "load": system::load(),
    });
    if total > 0 {
        value["cpu"] = json!(round(
            total.saturating_sub(idle) as f64 / total as f64 * 100.0
        ));
    }
    if let Some((all, available)) = system::memory() {
        value["memory"] = json!({ "total": all, "used": all.saturating_sub(available) });
    }
    value
}

/// 按需共享系統資源推送（供 `/api/v1/events` WebSocket 訂閱）：無任何訂閱者時完全休眠，
/// 有詳情訂閱時每 3 秒採樣一次同時服務詳情與概覽訂閱者，僅有概覽訂閱時每 10 秒採樣一次。
const SUMMARY_EVERY: Duration = Duration::from_secs(10);
const DETAIL_EVERY: Duration = Duration::from_secs(3);

struct FeedInner {
    summary_watchers: AtomicUsize,
    detail_watchers: AtomicUsize,
    force: AtomicBool,
    wake: Notify,
    summary_tx: watch::Sender<Option<Arc<Value>>>,
    detail_tx: watch::Sender<Option<Arc<Value>>>,
    summary_at: Mutex<Option<Instant>>,
    detail_at: Mutex<Option<Instant>>,
}

#[derive(Clone)]
pub struct Feed(Arc<FeedInner>);

impl Default for Feed {
    fn default() -> Self {
        Self(Arc::new(FeedInner {
            summary_watchers: AtomicUsize::new(0),
            detail_watchers: AtomicUsize::new(0),
            force: AtomicBool::new(false),
            wake: Notify::new(),
            summary_tx: watch::channel(None).0,
            detail_tx: watch::channel(None).0,
            summary_at: Mutex::new(None),
            detail_at: Mutex::new(None),
        }))
    }
}

pub struct ResourceWatch {
    inner: Arc<FeedInner>,
    pub detail: bool,
    rx: watch::Receiver<Option<Arc<Value>>>,
}

impl ResourceWatch {
    /// 若已有新鮮快取，立即回傳並標記為已讀；否則回傳 None 等待背景採樣推送。
    pub fn take_fresh(&mut self) -> Option<Arc<Value>> {
        let max_age = if self.detail {
            DETAIL_EVERY
        } else {
            SUMMARY_EVERY
        };
        let at = if self.detail {
            *self.inner.detail_at.lock().unwrap()
        } else {
            *self.inner.summary_at.lock().unwrap()
        };
        if at.is_some_and(|at| at.elapsed() < max_age) {
            self.rx.borrow_and_update().clone()
        } else {
            None
        }
    }

    pub async fn next(&mut self) -> Option<Arc<Value>> {
        loop {
            self.rx.changed().await.ok()?;
            if let Some(value) = self.rx.borrow_and_update().clone() {
                return Some(value);
            }
        }
    }
}

impl Drop for ResourceWatch {
    fn drop(&mut self) {
        if self.detail {
            self.inner.detail_watchers.fetch_sub(1, Ordering::Relaxed);
        } else {
            self.inner.summary_watchers.fetch_sub(1, Ordering::Relaxed);
        }
    }
}

impl Feed {
    pub fn watch(&self, detail: bool) -> ResourceWatch {
        let rx = if detail {
            self.0.detail_watchers.fetch_add(1, Ordering::Relaxed);
            self.0.detail_tx.subscribe()
        } else {
            self.0.summary_watchers.fetch_add(1, Ordering::Relaxed);
            self.0.summary_tx.subscribe()
        };
        let stale = if detail {
            self.0
                .detail_at
                .lock()
                .unwrap()
                .is_none_or(|at| at.elapsed() >= DETAIL_EVERY)
        } else {
            self.0
                .summary_at
                .lock()
                .unwrap()
                .is_none_or(|at| at.elapsed() >= SUMMARY_EVERY)
        };
        if stale {
            self.0.wake.notify_one();
        }
        ResourceWatch {
            inner: Arc::clone(&self.0),
            detail,
            rx,
        }
    }

    /// 進程結束或重大變動後立即觸發一次重採（僅當存在訂閱者時生效）。
    pub fn kick(&self) {
        if self.0.detail_watchers.load(Ordering::Relaxed) > 0
            || self.0.summary_watchers.load(Ordering::Relaxed) > 0
        {
            self.0.force.store(true, Ordering::Relaxed);
            self.0.wake.notify_one();
        }
    }
}

/// 從詳情回應中抽取概覽欄位，避免有詳情訂閱時重複掃描系統資源。
fn summary_from_detail(detail: &Value) -> Value {
    let mut out = serde_json::Map::new();
    for key in ["at", "cores", "load", "cpu", "memory", "tapCode"] {
        if let Some(value) = detail.get(key) {
            out.insert(key.to_string(), value.clone());
        }
    }
    Value::Object(out)
}

/// 啟動系統資源按需採樣器：無訂閱者時休眠，有訂閱者時依訂閱層級統一採樣並廣播。
pub fn spawn_feed(state: Arc<crate::AppState>) {
    let mut shutdown = state.shutdown.subscribe();
    tokio::spawn(async move {
        let feed = Arc::clone(&state.resources_feed.0);
        loop {
            let detail_count = feed.detail_watchers.load(Ordering::Relaxed);
            let summary_count = feed.summary_watchers.load(Ordering::Relaxed);
            if detail_count == 0 && summary_count == 0 {
                tokio::select! {
                    _ = shutdown.changed() => break,
                    _ = feed.wake.notified() => continue,
                }
            }
            let forced = feed.force.swap(false, Ordering::Relaxed);
            let need_detail = detail_count > 0
                && (forced
                    || feed
                        .detail_at
                        .lock()
                        .unwrap()
                        .is_none_or(|at| at.elapsed() >= DETAIL_EVERY));
            let need_summary = !need_detail
                && summary_count > 0
                && (forced
                    || feed
                        .summary_at
                        .lock()
                        .unwrap()
                        .is_none_or(|at| at.elapsed() >= SUMMARY_EVERY));
            if need_detail {
                let sample_state = Arc::clone(&state);
                if let Ok(detail) = tokio::task::spawn_blocking(move || {
                    let owners = sample_state.sessions.process_owners();
                    resources().detail(
                        &owners,
                        std::process::id(),
                        crate::devproxy::ports_of,
                        |id| {
                            sample_state
                                .store
                                .session(id)
                                .ok()
                                .and_then(|session| session.parent)
                        },
                    )
                })
                .await
                {
                    let summary = Arc::new(summary_from_detail(&detail));
                    let detail = Arc::new(detail);
                    let now = Instant::now();
                    let _ = feed.detail_tx.send(Some(detail));
                    let _ = feed.summary_tx.send(Some(summary));
                    *feed.detail_at.lock().unwrap() = Some(now);
                    *feed.summary_at.lock().unwrap() = Some(now);
                }
            } else if need_summary {
                if let Ok(summary) =
                    tokio::task::spawn_blocking(move || resources().summary()).await
                {
                    let now = Instant::now();
                    let _ = feed.summary_tx.send(Some(Arc::new(summary)));
                    *feed.summary_at.lock().unwrap() = Some(now);
                }
            }
            let wait = if feed.detail_watchers.load(Ordering::Relaxed) > 0 {
                feed.detail_at
                    .lock()
                    .unwrap()
                    .and_then(|at| DETAIL_EVERY.checked_sub(at.elapsed()))
                    .unwrap_or(Duration::from_millis(50))
            } else if feed.summary_watchers.load(Ordering::Relaxed) > 0 {
                feed.summary_at
                    .lock()
                    .unwrap()
                    .and_then(|at| SUMMARY_EVERY.checked_sub(at.elapsed()))
                    .unwrap_or(Duration::from_millis(50))
            } else {
                continue;
            };
            tokio::select! {
                _ = shutdown.changed() => break,
                _ = feed.wake.notified() => {}
                _ = tokio::time::sleep(wait) => {}
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_os = "linux")]
    use uuid::Uuid;

    fn proc(pid: u32, ppid: u32, sid: u32) -> Proc {
        Proc {
            pid,
            ppid,
            sid,
            zombie: false,
            cpu: 0,
            start: u64::from(pid) * 10,
            since: 0,
            memory: 100 * 4096,
        }
    }

    #[test]
    fn processes_go_to_the_session_that_started_them() {
        // 100 是 CLI（自己是工作階段的領頭），101 是它開的 npm、102 是 npm 開的 node；103 是 nohup
        // 開、父程序已經結束的（同一個工作階段）；200 是會話裡另外開的終端與它的子程序 201；300 自己
        // 開了新工作階段、帶著還在跑的會話 ID；400 帶著已結束的會話 ID、401 是它的子程序（環境變數清掉了）；
        // 500 跟 Tap-Code 無關。
        let procs = vec![
            proc(100, 50, 100),
            proc(101, 100, 100),
            proc(102, 101, 100),
            proc(103, 1, 100),
            proc(200, 60, 200),
            proc(201, 200, 200),
            proc(300, 1, 300),
            proc(400, 1, 400),
            proc(401, 400, 400),
            proc(500, 1, 500),
        ];
        let owners = vec![Owner {
            session: "main".into(),
            roots: vec![
                Root {
                    pid: 100,
                    terminal: false,
                },
                Root {
                    pid: 200,
                    terminal: true,
                },
            ],
        }];
        let environ = |pid: u32| match pid {
            300 => Some("main".to_string()),
            400 => Some("gone".to_string()),
            _ => None,
        };
        let found = attribute(&procs, &owners, environ);
        let session = |root| Belongs::Session { owner: 0, root };
        assert_eq!(found[&100], session(Some(false)));
        assert_eq!(found[&200], session(Some(true)));
        for pid in [101, 102, 103, 201, 300] {
            assert_eq!(found[&pid], session(None), "pid {pid}");
        }
        assert_eq!(found[&400], Belongs::Leftover("gone".into()));
        assert_eq!(found[&401], Belongs::Leftover("gone".into()));
        assert!(!found.contains_key(&500));
    }

    #[test]
    fn only_leftovers_of_ended_sessions_are_reaped_and_tap_code_is_left_alone() {
        // 400 帶著已結束的會話 ID（可以收），401、402 是它開的；500 是另一個已結束、還沒滿時間的會話
        // 留下的（不收）；600 是 Tap-Code（測試用的後端或保管程序），601 是它開的 CLI、帶著資料庫裡沒有
        // 的會話 ID，602 是 CLI 開的（都不收）；700 自己帶著 Tap-Code 的名字（不收）；100 是執行中的
        // 會話的 CLI、101 是它開的（不收）。
        let procs = vec![
            proc(100, 50, 100),
            proc(101, 100, 100),
            proc(400, 1, 400),
            proc(401, 400, 400),
            proc(402, 401, 400),
            proc(500, 1, 500),
            proc(600, 1, 600),
            proc(601, 600, 601),
            proc(602, 601, 601),
            proc(700, 1, 700),
        ];
        let owners = vec![Owner {
            session: "main".into(),
            roots: vec![Root {
                pid: 100,
                terminal: false,
            }],
        }];
        let environ = |pid: u32| match pid {
            101 => Some("main".to_string()),
            400 => Some("done".to_string()),
            500 => Some("recent".to_string()),
            601 | 602 => Some("elsewhere".to_string()),
            700 => Some("done".to_string()),
            _ => None,
        };
        let belongs = attribute(&procs, &owners, environ);
        let due = |session: &str| session == "done" || session == "elsewhere";
        let groups = reapable(&procs, &belongs, due, |pid| pid == 600 || pid == 700);
        assert_eq!(groups, vec![(400, "done".to_string(), vec![400, 401, 402])]);
        // 什麼都還沒到時間：不收。
        assert!(reapable(&procs, &belongs, |_| false, |_| false).is_empty());
    }

    // 只在 Linux：靠程序的環境變數認出是哪個會話開的，macOS 讀不到別的程序的環境變數（見 system/macos.rs）。
    #[cfg(target_os = "linux")]
    #[test]
    fn leftovers_of_an_ended_session_are_ended_and_recorded() {
        // 真的開一組「已結束的會話留下的程式」（sh 與它開的 sleep，帶著那個會話的 ID），另一個會話
        // （還沒到時間）留下的 sleep 不動。會話 ID 每次不同：只碰這個測試自己開的。
        let done = Uuid::new_v4().to_string();
        let waiting = Uuid::new_v4().to_string();
        let mut leftover = std::process::Command::new("sh")
            .args(["-c", "sleep 30 & wait"])
            .env(SESSION_ENV, &done)
            .spawn()
            .unwrap();
        let mut kept = std::process::Command::new("sleep")
            .arg("30")
            .env(SESSION_ENV, &waiting)
            .spawn()
            .unwrap();
        let root = leftover.id();
        let child = (0..50)
            .find_map(|_| {
                std::thread::sleep(Duration::from_millis(20));
                system::processes()
                    .into_iter()
                    .find(|proc| proc.ppid == root)
            })
            .expect("sleep 開起來了");
        let resources = Resources::default();
        let count = resources.reap(&[], |id| id == done, |_| Some("main".to_string()));
        assert_eq!(count, 2);
        let _ = leftover.wait();
        let gone = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(20));
            system::process(child.pid).is_none_or(|proc| proc.zombie || proc.start != child.start)
        });
        assert!(gone, "sleep 結束了");
        assert!(system::process(kept.id()).is_some_and(|proc| !proc.zombie));
        let reaped = resources.reaped_value();
        assert_eq!(reaped.as_array().unwrap().len(), 1);
        assert_eq!(reaped[0]["session"], "main");
        assert_eq!(reaped[0]["count"], 2);
        assert!(reaped[0]["command"].as_str().unwrap().starts_with("sh -c"));
        // 收過了就沒有可收的。
        assert_eq!(resources.reap(&[], |id| id == done, |_| None), 0);
        let _ = kept.kill();
        let _ = kept.wait();
    }

    #[test]
    fn summaries_and_details_take_turns_without_measuring_twice() {
        // 細節量過之後，摘要接著它算（不再停一下量兩次），也不蓋掉細節的那一份；細節的那一份過期了，
        // 摘要量的就換上去。
        let resources = Resources::default();
        let detail = |at: Instant| Sample {
            at,
            machine: Cpu::default(),
            kernel: None,
            procs: Some(Vec::new()),
        };
        let summary = |at: Instant| Sample {
            at,
            machine: Cpu::default(),
            kernel: None,
            procs: None,
        };
        // 一秒前量的：不必再等（兩次之間至少隔 `GAP`）。
        let second = Instant::now() - Duration::from_secs(1);
        resources.keep(detail(second));
        let started = Instant::now();
        let (previous, _) = resources.measure(false).unwrap();
        assert!(started.elapsed() < GAP);
        assert!(previous.procs.is_none());
        resources.keep(summary(second));
        assert!(resources
            .last
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .procs
            .is_some());
        let started = Instant::now();
        let (previous, _) = resources.measure(true).unwrap();
        assert!(started.elapsed() < GAP && previous.procs.is_some());
        let old = Instant::now() - STALE - Duration::from_secs(1);
        *resources.last.lock().unwrap() = Some(detail(old));
        resources.keep(summary(Instant::now()));
        assert!(resources
            .last
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .procs
            .is_none());
    }

    #[test]
    fn summary_reports_kernel_cpu_delta_and_memory() {
        let sample = |total, kernel| Sample {
            at: Instant::now(),
            machine: Cpu {
                total,
                idle: 0,
                cores: 4,
            },
            kernel,
            procs: None,
        };
        let mut kernel = proc(42, 1, 42);
        kernel.cpu = 40;
        let first = sample(100, Some(kernel.clone()));
        let no_reading = sample(0, None);
        assert_eq!(
            summary_value(&no_reading, &first)["tapCode"],
            json!({ "cpu": 0.0, "memory": 409600 })
        );
        kernel.cpu = 65;
        kernel.memory = 819200;
        let second = sample(500, Some(kernel));
        assert_eq!(
            summary_value(&first, &second)["tapCode"],
            json!({ "cpu": 6.3, "memory": 819200 })
        );
        assert!(summary_value(&second, &no_reading).get("tapCode").is_none());
    }

    #[test]
    fn summary_from_detail_keeps_kernel_usage_without_process_lists() {
        let kernel = json!({ "cpu": 2.5, "memory": 10485760 });
        let detail =
            json!({ "at": 1, "tapCode": kernel, "sessions": [], "leftovers": [], "reaped": [] });
        assert_eq!(
            summary_from_detail(&detail),
            json!({ "at": 1, "tapCode": kernel })
        );
        assert!(summary_from_detail(&json!({ "at": 1 }))
            .get("tapCode")
            .is_none());
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn only_what_a_session_started_can_be_ended() {
        // 真的開一個「CLI」（sh）與它開的 sleep：sleep 可以結束（連同子孫），CLI 本身與無關的程序不行，
        // 啟動時間對不上（PID 換了人用）的也不行。
        let mut cli = std::process::Command::new("sh")
            .args(["-c", "sleep 30 & wait"])
            .spawn()
            .unwrap();
        let root = cli.id();
        let owners = vec![Owner {
            session: "main".into(),
            roots: vec![Root {
                pid: root,
                terminal: false,
            }],
        }];
        let child = (0..50)
            .find_map(|_| {
                std::thread::sleep(Duration::from_millis(20));
                system::processes()
                    .into_iter()
                    .find(|proc| proc.ppid == root)
            })
            .expect("sleep 開起來了");
        let resources = Resources::default();
        let root_start = system::process(root).unwrap().start;
        assert!(resources.terminate(&owners, root, root_start).is_err());
        assert!(resources
            .terminate(&owners, child.pid, child.start + 1)
            .is_err());
        // 無關的程序：在 Tap-Code 的會話裡跑測試時，環境裡帶著會話 ID，先拿掉。
        let mut stranger = std::process::Command::new("sleep")
            .arg("30")
            .env_remove(SESSION_ENV)
            .spawn()
            .unwrap();
        let stranger_start = system::process(stranger.id()).unwrap().start;
        assert!(resources
            .terminate(&owners, stranger.id(), stranger_start)
            .is_err());
        assert_eq!(
            resources
                .terminate(&owners, child.pid, child.start)
                .unwrap(),
            1
        );
        let gone = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(20));
            system::process(child.pid).is_none_or(|proc| proc.zombie || proc.start != child.start)
        });
        assert!(gone, "sleep 結束了");
        let _ = stranger.kill();
        let _ = stranger.wait();
        let _ = cli.kill();
        let _ = cli.wait();
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn the_detail_lists_each_session_with_its_processes() {
        let mut cli = std::process::Command::new("sh")
            .args(["-c", "sleep 30 & wait"])
            .spawn()
            .unwrap();
        let root = cli.id();
        std::thread::sleep(Duration::from_millis(100));
        let owners = vec![Owner {
            session: "main".into(),
            roots: vec![Root {
                pid: root,
                terminal: false,
            }],
        }];
        let resources = Resources::default();
        let detail = resources.detail(
            &owners,
            std::process::id(),
            |pids| pids.iter().map(|pid| (*pid, vec![4567])).collect(),
            |_| None,
        );
        assert!(detail["cpu"].as_f64().is_some());
        assert!(detail["memory"]["total"].as_u64().unwrap() > 0);
        let session = &detail["sessions"][0];
        assert_eq!(session["id"], "main");
        assert_eq!(session["processes"][0]["pid"], root);
        assert_eq!(session["processes"][0]["root"], "cli");
        assert!(session["processes"][0].get("ports").is_none());
        assert_eq!(session["processes"][1]["ports"], json!([4567]));
        assert!(session["processes"][1]["command"]
            .as_str()
            .unwrap()
            .starts_with("sleep"));
        assert!(detail["tapCode"]["memory"].as_u64().unwrap() > 0);
        // 概覽可以沿用詳情的取樣，但不回傳程序清單。
        let summary = resources.summary();
        assert!(summary["cpu"].as_f64().is_some() && summary.get("sessions").is_none());
        assert!(summary["tapCode"]["cpu"].as_f64().is_some());
        assert!(summary["tapCode"]["memory"].as_u64().unwrap() > 0);
        // 子程序 sleep 在 sh 結束後會留著：先找出來，跟 sh 一起收掉。
        for proc in system::processes()
            .into_iter()
            .filter(|proc| proc.ppid == root)
        {
            signal(proc.pid, Signal::Kill);
        }
        let _ = cli.kill();
        let _ = cli.wait();
    }

    /// Windows 照各會話的 Job 分（`attribute_jobs`；純計算，各系統都跑）。
    #[test]
    fn jobs_decide_which_session_a_process_belongs_to() {
        // 主會話的 CLI 是 100（Job 裡還有它開的 101），它另外開的終端是 200（自己的 Job，會話 ID 不一樣）；
        // 300 的 Job 是執行中的會話自己的，但 CLI 已經不在 Job 裡；400 是已結束的會話留下的。
        let owners = vec![
            Owner {
                session: "main".into(),
                roots: vec![
                    Root {
                        pid: 100,
                        terminal: false,
                    },
                    Root {
                        pid: 200,
                        terminal: true,
                    },
                ],
            },
            Owner {
                session: "other".into(),
                roots: vec![Root {
                    pid: 999,
                    terminal: false,
                }],
            },
        ];
        let jobs = vec![
            ("main".to_string(), vec![100, 101]),
            ("main-terminal".to_string(), vec![200, 201]),
            ("other".to_string(), vec![300]),
            ("ended".to_string(), vec![400, 401]),
        ];
        let belongs = attribute_jobs(&owners, &jobs);
        let session = |owner, root| Belongs::Session { owner, root };
        assert_eq!(belongs[&100], session(0, Some(false)));
        assert_eq!(belongs[&101], session(0, None));
        assert_eq!(belongs[&200], session(0, Some(true)));
        assert_eq!(belongs[&201], session(0, None));
        assert_eq!(belongs[&300], session(1, None));
        assert_eq!(belongs[&400], Belongs::Leftover("ended".into()));
        assert_eq!(belongs[&401], Belongs::Leftover("ended".into()));
        assert_eq!(belongs.len(), 7);
    }

    /// Windows 冒煙測試（windows-check.yml 照名稱裡的 `windows_smoke` 只跑這幾項）：「本机」頁照各會話的 Job。
    #[cfg(windows)]
    mod windows_smoke {
        use super::*;
        use std::process::{Command, Stdio};

        /// 開一個無害、會跑一陣子的命令（ping 自己），放進這個 Job。
        fn pinger(job: &system::job::Job) -> std::process::Child {
            let child = Command::new("ping")
                .args(["-n", "60", "127.0.0.1"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            job.assign(&system::process::Child::of_std(&child).unwrap())
                .unwrap();
            child
        }

        #[test]
        fn windows_smoke_the_machine_page_follows_each_sessions_job() {
            let running = uuid::Uuid::new_v4().to_string();
            let ended = uuid::Uuid::new_v4().to_string();
            let live = Arc::new(system::job::Job::create(&running).unwrap());
            system::job::keep(&running, Arc::clone(&live));
            let mut cli = pinger(&live);
            let mut tool = pinger(&live);
            let gone = Arc::new(system::job::Job::create(&ended).unwrap());
            system::job::keep(&ended, Arc::clone(&gone));
            let mut leftover = pinger(&gone);
            let owners = vec![Owner {
                session: running.clone(),
                roots: vec![Root {
                    pid: cli.id(),
                    terminal: false,
                }],
            }];
            let found = belongs(&processes(), &owners);
            assert_eq!(
                found.get(&cli.id()),
                Some(&Belongs::Session {
                    owner: 0,
                    root: Some(false)
                })
            );
            assert_eq!(
                found.get(&tool.id()),
                Some(&Belongs::Session {
                    owner: 0,
                    root: None
                })
            );
            assert_eq!(
                found.get(&leftover.id()),
                Some(&Belongs::Leftover(ended.clone()))
            );
            let start = |pid: u32| {
                processes()
                    .into_iter()
                    .find(|proc| proc.pid == pid)
                    .unwrap()
                    .start
            };
            let resources = Resources::default();
            // 會話本身不行，啟動時間對不上的不行；會話開的照 Job 確認後結束。
            assert!(resources
                .terminate(&owners, cli.id(), start(cli.id()))
                .is_err());
            assert!(resources
                .terminate(&owners, tool.id(), start(tool.id()) + 1)
                .is_err());
            assert_eq!(
                resources
                    .terminate(&owners, tool.id(), start(tool.id()))
                    .unwrap(),
                1
            );
            tool.wait().unwrap();
            // 已結束的會話留下的：收掉、記下來；執行中的會話開的不碰。
            assert_eq!(resources.reap(&owners, |id| id == ended, |_| None), 1);
            leftover.wait().unwrap();
            assert!(cli.try_wait().unwrap().is_none());
            assert_eq!(resources.reaped_value()[0]["session"], ended.as_str());
            // 裡面沒有程序了：下一次收的時候不再記著。
            let deadline = Instant::now() + Duration::from_secs(30);
            while !gone.members().unwrap().is_empty() {
                assert!(Instant::now() < deadline, "30 秒內 Job 沒有清空");
                std::thread::sleep(Duration::from_millis(20));
            }
            resources.reap(&owners, |id| id == ended, |_| None);
            assert!(system::job::kept().iter().all(|(id, _)| id != &ended));
            live.terminate().unwrap();
            cli.wait().unwrap();
            system::job::forget(&running);
        }
    }
}
