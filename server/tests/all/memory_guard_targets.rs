#![cfg(target_os = "linux")]

use std::{
    io::{self, BufRead, BufReader},
    os::unix::process::ExitStatusExt,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};
use tap_code_server::{
    harness::cli::{GuardArgv, LaunchEvidence},
    memory_guard::targets::{
        self, Authority, Identity, LaunchProof, NoTarget, Outcome, Process, Processes, Root,
        RootKind, Signal, StartupRoot, MIN_RSS,
    },
    system::guard::{self, PidFd},
};

struct Owned(Child);
impl Drop for Owned {
    fn drop(&mut self) {
        if matches!(self.0.try_wait(), Ok(None)) {
            let _ = self.0.kill();
        }
        let _ = self.0.wait();
    }
}

fn shell(trap: &str) -> Owned {
    ready_shell(Command::new("/bin/sh").args(["-c", trap]))
}

fn ready_shell(command: &mut Command) -> Owned {
    let mut proc = Owned(
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let output = proc.0.stdout.take().unwrap();
    let (send, ready) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let result = BufReader::new(output).read_line(&mut line).map(|_| line);
        let _ = send.send(result);
    });
    assert_eq!(
        ready.recv_timeout(Duration::from_secs(5)).unwrap().unwrap(),
        "ready\n"
    );
    proc
}

fn namespaced_shell(trap: &str) -> (Owned, PidFd) {
    // 以 --kill-child 綁生命週期；測試 panic 時只回收這次啟動的子命名空間。
    let parent = ready_shell(Command::new("unshare").args([
        "--pid",
        "--fork",
        "--kill-child",
        "/bin/sh",
        "-c",
        trap,
    ]));
    let pid = parent.0.id();
    let parent_id = guard::process(pid).unwrap().identity;
    let child = tap_code_server::system::processes()
        .into_iter()
        .find(|child| child.ppid == pid)
        .unwrap();
    let identity = guard::process(child.pid).unwrap().identity;
    assert_ne!(identity.namespaces[0], parent_id.namespaces[0]);
    assert!(guard::Linux.is_child_pid_namespace(&parent_id, &identity));
    let fd = PidFd::open(child.pid).unwrap();
    assert!(!fd.wait(Duration::ZERO).unwrap());
    (parent, fd)
}

#[test]
fn host_pidfd_reaches_a_child_in_a_nested_pid_namespace() {
    let (mut parent, fd) = namespaced_shell("trap 'exit 0' TERM; echo ready; read line");
    fd.signal(Signal::Term).unwrap();
    assert!(fd.wait(Duration::from_secs(3)).unwrap());
    assert!(parent.0.wait().unwrap().success());

    let (_parent, fd) = namespaced_shell("trap '' TERM; echo ready; read line");
    fd.signal(Signal::Term).unwrap();
    assert!(!fd.wait(Duration::from_millis(60)).unwrap());
    fd.signal(Signal::Kill).unwrap();
    assert!(fd.wait(Duration::from_secs(2)).unwrap());
}

#[test]
fn pidfd_observes_a_small_child_exit_after_term() {
    let mut child = shell("trap 'exit 0' TERM; echo ready; read line");
    let pid = child.0.id();
    let status = guard::process(pid).expect("the live child has readable kernel identity");
    assert_eq!(status.identity.ppid, std::process::id());
    let fd = PidFd::open(pid).unwrap();
    assert!(!fd.wait(Duration::ZERO).unwrap());
    fd.signal(Signal::Term).unwrap();
    assert!(fd.wait(Duration::from_secs(3)).unwrap());
    assert!(guard::process(pid).is_none(), "殭屍不能形成候選身分");
    assert!(child.0.wait().unwrap().success());
}

#[test]
fn pidfd_can_kill_the_same_small_child_when_term_is_ignored() {
    let mut child = shell("trap '' TERM; echo ready; read line");
    let fd = PidFd::open(child.0.id()).unwrap();
    fd.signal(Signal::Term).unwrap();
    assert!(!fd.wait(Duration::from_millis(60)).unwrap());
    fd.signal(Signal::Kill).unwrap();
    assert!(fd.wait(Duration::from_secs(2)).unwrap());
    assert_eq!(child.0.wait().unwrap().signal(), Some(libc::SIGKILL));
}

/// 只有這次建立的測試目標注入 RSS；程序身分、快照與訊號均由 Linux 實作處理。
struct LinuxWithRss {
    linux: guard::Linux,
    target: u32,
}

impl LinuxWithRss {
    fn annotate(&self, child: &mut Process) {
        if child.identity.pid == self.target {
            child.rss = MIN_RSS;
        }
    }
}

impl Processes for LinuxWithRss {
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
        let mut child = self.linux.process(pid)?;
        self.annotate(&mut child);
        Some(child)
    }
    fn snapshot(&mut self) -> Result<Vec<Process>, NoTarget> {
        let mut children = self.linux.snapshot()?;
        for child in &mut children {
            self.annotate(child);
        }
        Ok(children)
    }
    fn argv(&mut self, id: &Identity) -> Option<GuardArgv> {
        self.linux.argv(id)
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

struct TestAuthority;
impl Authority for TestAuthority {
    fn authorized<T>(&mut self, _: &Root, send: impl FnOnce() -> T) -> Option<T> {
        Some(send())
    }
}

#[test]
fn selection_and_end_use_the_live_linux_identity_and_pidfd() {
    let mut sibling = shell("echo ready; read line");
    for (command, outcome, signal) in [
        (
            "echo ready; exec /bin/cat",
            Outcome::ExitedAfterTerm,
            libc::SIGTERM,
        ),
        (
            "trap '' TERM; echo ready; exec /bin/cat",
            Outcome::ExitedAfterKill,
            libc::SIGKILL,
        ),
    ] {
        let mut child = shell(command);
        let pid = child.0.id();
        let start = Instant::now();
        let identity = loop {
            if let Some(child) = guard::process(pid).filter(|p| p.identity.exe == "cat") {
                break child.identity;
            }
            assert!(start.elapsed() < Duration::from_secs(2), "cat 未完成 exec");
            std::thread::sleep(Duration::from_millis(5));
        };
        let mut os = LinuxWithRss {
            linux: guard::Linux,
            target: pid,
        };
        let parent = os.process(std::process::id()).unwrap().identity;
        let generation = uuid::Uuid::new_v4();
        let root = Root {
            startup: StartupRoot {
                session_id: "terminal".into(),
                run_generation: generation,
                boot_id: os.boot_id().unwrap(),
                identity: parent.clone(),
            },
            owner_session_id: "fixture".into(),
            kind: RootKind::Terminal,
            agent: None,
            version: None,
        };
        let proof = LaunchProof {
            generation,
            parent,
            child: identity,
            launch: LaunchEvidence::DirectTool,
        };
        let roots = [targets::register(&mut os, root).unwrap()];
        let selected = targets::select(&mut os, &roots, &proof).unwrap();
        assert_eq!(selected.process().pid, pid);
        assert_eq!(
            targets::end(&mut os, &roots, &selected, &proof, &mut TestAuthority).unwrap(),
            outcome
        );
        assert_eq!(child.0.wait().unwrap().signal(), Some(signal));
        assert!(sibling.0.try_wait().unwrap().is_none());
    }
}
