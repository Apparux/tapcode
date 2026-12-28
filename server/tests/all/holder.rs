//! 保管程序（holder.rs）：後端重啟時 CLI 不跟著結束，新的後端接回去；後端不在時的輸出與結束碼
//! 都留著。用真的 tap-code-server 當保管程序，終端用 /bin/sh。
#![cfg(unix)]

use crate::common;

use std::{
    path::PathBuf,
    sync::{atomic::Ordering, Arc},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tap_code_server::{
    holder,
    native::Native,
    sessions::{Launch, Manager},
    storage::Store,
};

struct Fixture {
    store: Arc<Store>,
    project: String,
    reaper: common::HolderReaper,
    directory: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let data = directory.path().join("data");
        let reaper = common::HolderReaper::new(&data);
        reaper.watch_dir(directory.path());
        let store = Arc::new(Store::open(&data).unwrap());
        let project = store
            .add_project("项目", directory.path().to_str().unwrap())
            .unwrap()
            .id;
        Self {
            store,
            project,
            reaper,
            directory,
        }
    }

    fn data(&self) -> PathBuf {
        self.directory.path().join("data")
    }

    /// 一個後端（重啟時再開一個新的，用同一個資料目錄）。
    fn backend(&self) -> Manager {
        let native = Native::new(
            self.directory.path().join("claude"),
            self.directory.path().join("codex"),
        )
        .with_search(None, std::env::var_os("PATH"));
        Manager::new(
            self.data().join("replay"),
            Arc::clone(&self.store),
            Arc::new(native),
        )
        .with_holder(PathBuf::from(env!("CARGO_BIN_EXE_tap-code-server")))
    }

    fn shell(&self, manager: &Manager, args: &[&str]) -> String {
        manager
            .create(Launch {
                origin: None,
                review_of: None,
                automation: None,
                aside: false,
                project_id: self.project.clone(),
                agent: "shell".into(),
                args: args.iter().map(|arg| arg.to_string()).collect(),
                title: None,
                cols: Some(100),
                rows: Some(30),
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
    }
}

fn output(manager: &Manager, id: &str) -> String {
    let runtime = manager.find(id).unwrap();
    let journal = runtime.journal.lock().unwrap();
    journal
        .tail(1 << 20, 100_000)
        .frames
        .iter()
        .map(|frame| String::from_utf8_lossy(&frame.data).into_owned())
        .collect()
}

/// 輪詢到條件成立；整套測試平行跑時開殼層、收尾較慢，最多等 30 秒。
fn wait_for(mut check: impl FnMut() -> bool) -> bool {
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(30) {
        if check() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

/// 等殼層回到提示字元（最後一次輸入之後有輸出，且輸出已安靜 300 毫秒）再結束它或它的保管程序：互動的
/// bash 剛啟動或正在處理 Ctrl+C 時收到 SIGHUP，偶爾一直不結束（見 sessions.rs 的 `Runtime::wait_shell_ready`）。
fn wait_ready(manager: &Manager, id: &str) {
    let runtime = manager.find(id).unwrap();
    let now = || {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64
    };
    assert!(
        wait_for(|| {
            let output = runtime.output_at.load(Ordering::Relaxed);
            let input = runtime.input_at.load(Ordering::Relaxed);
            output > 0 && output >= input && now().saturating_sub(output) >= 300
        }),
        "终端 30 秒内未回到提示符"
    );
}

/// 程序還在不在（照平台層問：macOS 沒有 /proc，照 /proc 判斷的話永遠是「已結束」）。
fn alive(pid: u32) -> bool {
    tap_code_server::system::alive(pid)
}

#[cfg(target_os = "linux")]
#[test]
fn a_held_root_keeps_its_startup_identity_across_backend_reattach() {
    use tap_code_server::memory_guard::targets::{RootKind, RootOffer};

    let fixture = Fixture::new();
    let first = fixture.backend();
    let id = fixture.shell(&first, &[]);
    wait_ready(&first, &id);
    let stamped = |backend: &Manager| {
        let roots = backend.memory_guard_roots();
        let [RootOffer::Verified(root)] = roots.as_slice() else {
            panic!("保管程序未提供啟動身分");
        };
        assert_eq!(root.kind, RootKind::Terminal);
        assert_eq!(root.startup.session_id, id);
        assert_eq!(
            Some(root.startup.identity.pid),
            backend.find(&id).unwrap().pid
        );
        root.startup.clone()
    };
    let original = stamped(&first);
    first.shutdown();
    let second = fixture.backend();
    assert_eq!(second.reattach(), [id.clone()]);
    assert_eq!(stamped(&second), original);
    second.terminate(&id).unwrap();
    assert!(wait_for(|| second.memory_guard_roots().is_empty()));
}

#[cfg(target_os = "linux")]
#[test]
fn a_holder_with_missing_or_incompatible_guard_proof_reattaches_as_notify_only() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixListener,
    };
    use tap_code_server::{memory_guard::targets::RootOffer, storage::SessionInfo};

    for proof in [
        None,
        Some(serde_json::json!({"identity":{"namespaces":[]}})),
    ] {
        let fixture = Fixture::new();
        let id = "older-holder";
        let info: SessionInfo = serde_json::from_value(serde_json::json!({
            "id":id, "projectId":fixture.project, "title":"Fixture", "agent":"shell",
            "executable":"/bin/sh", "args":[], "createdAt":1, "status":"running", "exitCode":null,
        }))
        .unwrap();
        fixture.store.save_session(&info).unwrap();
        let socket = holder::socket_path(&fixture.data(), id);
        std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
        let listener = UnixListener::bind(&socket).unwrap();
        listener.set_nonblocking(true).unwrap();
        let fixture_holder = std::thread::spawn(move || {
            let mut stream = None;
            assert!(wait_for(|| {
                stream = listener.accept().ok().map(|(stream, _)| stream);
                stream.is_some()
            }));
            let mut stream = stream.unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut header = [0; 5];
            stream.read_exact(&mut header).unwrap();
            assert_eq!(header[0], 1); // HELLO
            let mut hello = vec![0; u32::from_be_bytes(header[1..].try_into().unwrap()) as usize];
            stream.read_exact(&mut hello).unwrap();
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&hello).unwrap()["version"],
                1
            );
            let mut welcome = serde_json::json!({"version":1, "pid":std::process::id(), "start":0, "end":0,
                "from":0, "exit":null, "cols":100, "rows":30, "meta":{}});
            if let Some(proof) = proof {
                welcome["guardRoot"] = proof;
            }
            let payload = serde_json::to_vec(&welcome).unwrap();
            stream.write_all(&[101]).unwrap(); // WELCOME
            stream
                .write_all(&(payload.len() as u32).to_be_bytes())
                .unwrap();
            stream.write_all(&payload).unwrap();
            stream
        });
        let backend = fixture.backend();
        let attached = backend.reattach();
        let _stream = fixture_holder.join().unwrap();
        let roots = backend.memory_guard_roots();
        backend.shutdown();
        assert_eq!(attached, [id]);
        assert_eq!(fixture.store.session(id).unwrap().status, "running");
        assert!(
            matches!(roots.as_slice(), [RootOffer::NotifyOnly { session_id }] if session_id == id)
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn version_one_holder_resumes_from_complete_records_even_when_ack_is_lost() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixListener,
    };
    let fixture = Fixture::new();
    let id = "ab52af91-31de-43c1-a07d-dfa0bd162573";
    let info = serde_json::from_value(serde_json::json!({
        "id":id, "projectId":fixture.project, "title":"Fixture", "agent":"shell",
        "executable":"/bin/sh", "args":[], "createdAt":1, "status":"running", "exitCode":null,
    }))
    .unwrap();
    fixture.store.save_session(&info).unwrap();
    let socket = holder::socket_path(&fixture.data(), id);
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    // 模擬 v1 保管程序從未收到 ACK。每輪只認新後端 HELLO 裡明確要求的位置。
    let mut expected = String::new();
    for n in [4096, 8192, 16384, 131072] {
        let backend = fixture.backend();
        let start = expected.len();
        expected.push_str(&"x".repeat(n));
        let bytes = expected.clone().into_bytes();
        let accept = listener.try_clone().unwrap();
        let holder = std::thread::spawn(move || {
            let mut connection = None;
            assert!(wait_for(|| {
                connection = accept.accept().ok();
                connection.is_some()
            }));
            let (mut stream, _) = connection.unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut header = [0; 5];
            stream.read_exact(&mut header).unwrap();
            assert_eq!(header[0], 1);
            let mut payload = vec![0; u32::from_be_bytes(header[1..].try_into().unwrap()) as usize];
            stream.read_exact(&mut payload).unwrap();
            let hello: serde_json::Value = serde_json::from_slice(&payload).unwrap();
            assert_eq!(hello["version"], 1);
            let from = hello["from"].as_u64().unwrap_or(0);
            let welcome = serde_json::to_vec(&serde_json::json!({
                "version":1, "pid":std::process::id(), "start":0, "end":bytes.len(),
                "from":from, "exit":null, "cols":80, "rows":24, "meta":{}
            }))
            .unwrap();
            let mut output = from.to_be_bytes().to_vec();
            output.extend_from_slice(&bytes[from as usize..]);
            for (kind, data) in [(101, welcome), (102, output)] {
                stream.write_all(&[kind]).unwrap();
                stream
                    .write_all(&(data.len() as u32).to_be_bytes())
                    .unwrap();
                stream.write_all(&data).unwrap();
            }
            (stream, from)
        });
        assert_eq!(backend.reattach(), [id]);
        let (mut stream, from) = holder.join().unwrap();
        if start == 0 {
            let mut ack = [0; 13];
            stream.read_exact(&mut ack).unwrap();
            assert_eq!(&ack[..5], &[5, 0, 0, 0, 8]);
            assert_eq!(u64::from_be_bytes(ack[5..].try_into().unwrap()), n as u64);
        }
        assert!(wait_for(|| output(&backend, id).len() >= expected.len()));
        backend.shutdown();
        assert_eq!(from as usize, start);
        assert!(output(&backend, id) == expected);
    }
}

#[test]
fn a_held_shell_keeps_running_across_a_backend_restart() {
    let fixture = Fixture::new();
    let first = fixture.backend();
    let id = fixture.shell(&first, &[]);
    let runtime = first.find(&id).unwrap();
    let pid = runtime.pid.unwrap();
    // 保管程序拿著的：後端重啟時不會結束（更新頁照這個寫「不会中断」）。
    assert!(runtime.snapshot().get("restartEnds").is_none());
    *runtime.controller.lock().unwrap() = Some("me".into());
    runtime.input("me", b"echo before-$((40+2))\r").unwrap();
    assert!(wait_for(|| output(&first, &id).contains("before-42")));

    // 後端要關了（部署、重啟）：只斷開，殼層照樣跑。
    first.shutdown();
    drop(runtime);
    drop(first);
    std::thread::sleep(Duration::from_millis(300));
    assert!(alive(pid), "后端关了，殼層也跟着结束了");

    // 新的後端接回來：還是同一個程序，照樣執行中。
    let second = fixture.backend();
    let attached = second.reattach();
    assert_eq!(attached, [id.clone()]);
    assert_eq!(fixture.store.session(&id).unwrap().status, "running");
    let runtime = second.find(&id).unwrap();
    assert_eq!(runtime.pid, Some(pid));
    // 回放裡還有之前的，新的輸出接著寫。
    assert!(output(&second, &id).contains("before-42"));
    *runtime.controller.lock().unwrap() = Some("me".into());
    runtime.input("me", b"echo after-$((40+3))\r").unwrap();
    assert!(wait_for(|| output(&second, &id).contains("after-43")));
    // 調大小也經保管程序。
    runtime.resize("me", 120, 40).unwrap();
    runtime.input("me", b"stty size\r").unwrap();
    assert!(wait_for(|| output(&second, &id).contains("40 120")));

    // 結束：記下結束碼，保管程序收掉 socket 離開。
    wait_ready(&second, &id);
    second.terminate(&id).unwrap();
    assert!(wait_for(
        || fixture.store.session(&id).unwrap().status == "exited"
    ));
    let socket = holder::socket_path(&fixture.data(), &id);
    assert!(wait_for(|| !socket.exists()));
    assert!(wait_for(|| !alive(pid)));
}

#[test]
fn output_and_the_exit_while_no_backend_is_attached_are_kept() {
    let fixture = Fixture::new();
    let first = fixture.backend();
    let id = fixture.shell(
        &first,
        &["-c", "echo started; sleep 1; echo late-output; exit 7"],
    );
    assert!(wait_for(|| output(&first, &id).contains("started")));
    first.shutdown();
    drop(first);
    // 後端不在的時候印了東西、結束了。
    std::thread::sleep(Duration::from_millis(2000));

    let second = fixture.backend();
    let attached = second.reattach();
    assert_eq!(attached, [id.clone()]);
    // 接回來先補上沒收到的輸出，再記下結束碼。
    assert!(wait_for(|| {
        let session = fixture.store.session(&id).unwrap();
        session.status == "exited" && session.exit_code == Some(7)
    }));
    assert!(output(&second, &id).contains("late-output"));
    let socket = holder::socket_path(&fixture.data(), &id);
    assert!(wait_for(|| !socket.exists()));
}

#[test]
fn a_holder_whose_socket_is_gone_ends_the_cli_and_leaves() {
    // 資料目錄被刪掉（例如測試跑完收掉）：再也沒有後端接得到，保管程序結束 CLI 再離開，不留下來。
    let fixture = Fixture::new();
    let first = fixture.backend();
    let id = fixture.shell(&first, &[]);
    let pid = first.find(&id).unwrap().pid.unwrap();
    wait_ready(&first, &id);
    first.shutdown();
    drop(first);
    let socket = holder::socket_path(&fixture.data(), &id);
    let holders = || {
        std::process::Command::new("pgrep")
            .args(["-f", "--", &format!("hold {id}")])
            .output()
            .map(|output| !output.stdout.is_empty())
            .unwrap_or(false)
    };
    assert!(holders());
    std::fs::remove_file(&socket).unwrap();
    let start = Instant::now();
    while (alive(pid) || holders()) && start.elapsed() < Duration::from_secs(30) {
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(!alive(pid), "socket 不见了，殼層还在");
    assert!(!holders(), "socket 不见了，保管程序还在");
}

#[test]
fn a_session_whose_holder_is_gone_counts_as_stopped_by_the_restart() {
    let fixture = Fixture::new();
    let first = fixture.backend();
    let id = fixture.shell(&first, &[]);
    let pid = first.find(&id).unwrap().pid.unwrap();
    wait_ready(&first, &id);
    first.shutdown();
    drop(first);
    // 保管程序被結束了（例如整台機器重開）：殼層也跟著結束。
    let socket = holder::socket_path(&fixture.data(), &id);
    let holders = std::process::Command::new("pkill")
        .args(["-f", &format!("hold {id}")])
        .status()
        .unwrap();
    assert!(holders.success());
    assert!(
        wait_for(|| !alive(pid)),
        "保管程序结束后 30 秒，终端仍未结束"
    );
    let second = fixture.backend();
    assert!(second.reattach().is_empty());
    let session = fixture.store.session(&id).unwrap();
    assert_eq!(session.status, "interrupted");
    assert!(session.interrupted_at.is_some());
    assert!(!socket.exists());
}

/// 會話記成已結束了沒有（最多等 30 秒；補送在 `holder::END_RESEND` 之後）。
fn ended(fixture: &Fixture, id: &str) -> bool {
    wait_for(|| fixture.store.session(id).unwrap().status == "exited")
}

#[test]
fn a_held_shell_ended_right_after_it_starts_still_ends() {
    // 不等提示字元就結束：剛啟動的 bash 偶爾漏接保管程序送的第一次 SIGHUP，保管程序補送後一樣結束。
    let fixture = Fixture::new();
    let backend = fixture.backend();
    let mut shells = Vec::new();
    for _ in 0..5 {
        let id = fixture.shell(&backend, &[]);
        let pid = backend.find(&id).unwrap().pid.unwrap();
        backend.terminate(&id).unwrap();
        shells.push((id, pid));
    }
    for (id, pid) in shells {
        assert!(ended(&fixture, &id), "终端 {id} 结束后 30 秒仍在运行");
        assert!(wait_for(|| !alive(pid)));
    }
}

#[test]
fn a_held_cli_that_ignores_the_first_hangup_is_sent_another() {
    // 必定漏接第一次的程式：保管程序送了一次沒結束，`holder::END_RESEND` 後自己再送一次（後端只送一個 KILL）。
    let fixture = Fixture::new();
    let backend = fixture.backend();
    let id = fixture.shell(
        &backend,
        &[
            "-c",
            "trap 'trap - HUP' HUP; echo tap-ready; while :; do sleep 0.1; done",
        ],
    );
    let pid = backend.find(&id).unwrap().pid.unwrap();
    assert!(wait_for(|| output(&backend, &id).contains("tap-ready")));
    backend.terminate(&id).unwrap();
    std::thread::sleep(Duration::from_millis(1000));
    assert!(alive(pid), "这个程序应当漏接第一次结束信号");
    assert!(ended(&fixture, &id), "补送结束信号后 30 秒仍在运行");
    assert!(wait_for(|| !alive(pid)));
}

#[test]
fn held_session_receives_agy_auto_update_disable_env() {
    if std::env::var_os(tap_code_server::agents::AGY_DISABLE_AUTO_UPDATE_ENV).is_some() {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .env_remove(tap_code_server::agents::AGY_DISABLE_AUTO_UPDATE_ENV)
            .args([
                "--exact",
                "holder::held_session_receives_agy_auto_update_disable_env",
            ])
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(
            out.status.success() && stdout.contains("1 passed; 0 failed;"),
            "隔離子測試未實際通過 1 項：\nstdout:\n{stdout}\nstderr:\n{stderr}"
        );
        return;
    }
    let fixture = Fixture::new();
    let backend = fixture.backend();
    let id = fixture.shell(
        &backend,
        &[
            "-c",
            "printf 'tap-agy-env=%s\\n' \"$AGY_CLI_DISABLE_AUTO_UPDATE\"",
        ],
    );
    assert!(wait_for(
        || output(&backend, &id).contains("tap-agy-env=true")
    ));
    assert!(ended(&fixture, &id));
}

/// 包著啟動時，包的程式自己沒能開出保管程序（例如 systemd 拒絕開 scope）：回 `WrapFailed`，呼叫的一方改成
/// 不包再試，不會有兩個保管程序。
#[test]
fn a_wrapper_that_fails_before_the_holder_starts_reports_wrap_failed() {
    let fixture = Fixture::new();
    let spec = holder::Spec {
        program: "/bin/sh".into(),
        args: Vec::new(),
        cwd: fixture.directory.path().to_path_buf(),
        env: Vec::new(),
        env_remove: Vec::new(),
        cols: 80,
        rows: 24,
        meta: serde_json::json!({}),
    };
    let wrap = holder::Wrap {
        program: "false".into(),
        args: Vec::new(),
        env: Vec::new(),
    };
    let error = holder::launch_wrapped(
        std::path::Path::new(env!("CARGO_BIN_EXE_tap-code-server")),
        &fixture.data(),
        "wrap-fails",
        &spec,
        Some(&wrap),
    )
    .err()
    .expect("包的程式失敗時不應回成功");
    assert!(
        error.downcast_ref::<holder::WrapFailed>().is_some(),
        "{error:#}"
    );

    // 規格大於 64 KiB 管線緩衝且包的程式立即失敗時，寫入遇到 Broken pipe 仍須穩定判為 WrapFailed。
    let mut big_spec = spec;
    big_spec.meta = serde_json::json!({ "pad": "x".repeat(128 * 1024) });
    let big_error = holder::launch_wrapped(
        std::path::Path::new(env!("CARGO_BIN_EXE_tap-code-server")),
        &fixture.data(),
        "wrap-fails-big",
        &big_spec,
        Some(&wrap),
    )
    .err()
    .expect("大規格下包的程式失敗時不應回成功");
    assert!(
        big_error.downcast_ref::<holder::WrapFailed>().is_some(),
        "{big_error:#}"
    );
}

/// 成員會話的做法：保管程序包在 `systemd-run --scope` 裡（上限 64 MB、`OOMPolicy=continue`）。PID、`ready` 行與
/// 記憶體保護的啟動身分照常；CLI 開的子程序要 128 MB 時只結束那個子程序，CLI 繼續；停掉 scope 時一起結束。
/// 只在設了 `TAP_CODE_CGROUP_TEST=1` 時跑（build-01；要能開 systemd 的暫時單元），單元叫 `tapcode-test-*`。
#[cfg(target_os = "linux")]
#[test]
fn a_holder_in_a_member_scope_keeps_its_identity_and_only_the_hog_is_ended() {
    use tap_code_server::system::cgroup::{self, OomPolicy, Scope};

    if std::env::var_os("TAP_CODE_CGROUP_TEST").is_none() {
        return;
    }
    struct Cleanup(cgroup::Manager, String);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = cgroup::stop(self.0, &self.1);
            let _ = cgroup::reset_failed(self.0, &self.1);
        }
    }
    let manager = cgroup::probe().expect("build-01 上應該開得了有上限的 scope");
    let fixture = Fixture::new();
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_millis();
    let id = format!("p{}t{stamp}", std::process::id());
    let unit = cgroup::unit_name(&["tapcode-test", &id], ".scope");
    let _cleanup = Cleanup(manager, unit.clone());
    let scope = Scope {
        unit: &unit,
        slice: None,
        memory_max: Some(64 * 1024 * 1024),
        swap_max: Some(0),
        oom: OomPolicy::Continue,
    };
    let wrap = holder::Wrap {
        program: cgroup::SYSTEMD_RUN.into(),
        args: cgroup::scope_args(manager, &scope).unwrap(),
        env: cgroup::manager_env(manager),
    };
    let marker = fixture.directory.path().join("hog-done");
    let script = format!(
        "sh -c 'x=$(head -c 134217728 /dev/zero | tr \"\\000\" a); echo survived'; echo \"child=$?\" > '{}'; exec sleep 60",
        marker.display()
    );
    let spec = holder::Spec {
        program: "/bin/sh".into(),
        args: vec!["-c".into(), script],
        cwd: fixture.directory.path().to_path_buf(),
        env: Vec::new(),
        env_remove: Vec::new(),
        cols: 80,
        rows: 24,
        meta: serde_json::json!({}),
    };
    // 保管程序只收 UUID 格式的會話 ID。
    let session = uuid::Uuid::new_v4().to_string();
    let (link, welcome, _reader) = holder::launch_wrapped(
        std::path::Path::new(env!("CARGO_BIN_EXE_tap-code-server")),
        &fixture.data(),
        &session,
        &spec,
        Some(&wrap),
    )
    .expect("包在 scope 裡的保管程序應該照常啟動");
    // CLI 在 scope 裡，父程序是保管程序：記憶體保護照常擷取啟動身分。
    let cli_group = cgroup::process_cgroup(welcome.pid).expect("CLI 的群組");
    assert!(cli_group.ends_with(&unit), "{cli_group:?}");
    assert!(
        welcome.guard_root.is_some(),
        "記憶體保護的啟動身分應照常擷取"
    );

    assert!(wait_for(
        || std::fs::read_to_string(&marker).is_ok_and(|text| text.starts_with("child="))
    ));
    let child = std::fs::read_to_string(&marker).unwrap();
    assert_ne!(child.trim(), "child=0", "超量的子程序應被結束");
    assert!(alive(welcome.pid), "CLI 不應被結束");
    let dir = cgroup::control_group(manager, &unit)
        .unwrap()
        .expect("scope 的群組");
    assert!(cgroup::read_memory(&dir).unwrap().events.oom_kill >= 1);

    cgroup::stop(manager, &unit).unwrap();
    assert!(wait_for(|| !alive(welcome.pid)));
    drop(link);
}

const VICTIM_INFO_ENV: &str = "TAP_CODE_REAPER_VICTIM_INFO";

/// 供 `reaper_cleans_up_holder_and_temp_dir_after_test_process_is_sigkilled` 啟動的子測試行程：
/// 啟動真正的保管程序（含長存活子程序）與 `TestBackend`，寫出資訊檔後模擬測試卡住，等待外部 `SIGKILL`。
#[test]
#[ignore]
fn holder_reaper_sigkill_victim() {
    let Ok(info_path) = std::env::var(VICTIM_INFO_ENV) else {
        return;
    };
    let fixture = Fixture::new();
    let extra = tempfile::tempdir().unwrap();
    fixture.reaper.watch_dir(extra.path());
    let backend = common::TestBackend::start();
    let serve_pid = backend.child.as_ref().unwrap().id() as i32;

    let manager = fixture.backend();
    let id = fixture.shell(&manager, &["-c", "exec sleep 60"]);
    let child_pid = manager.find(&id).unwrap().pid.unwrap();
    let mut holder_pid = 0i32;
    assert!(
        wait_for(|| {
            let pids = common::find_target_pids(&fixture.data());
            if let Some(&pid) = pids.iter().find(|&&p| p != child_pid as i32) {
                holder_pid = pid;
                true
            } else {
                false
            }
        }),
        "未找到測試啟動的保管程序 PID"
    );

    let payload = serde_json::json!({
        "holderPid": holder_pid,
        "childPid": child_pid,
        "servePid": serve_pid,
        "rootDir": fixture.directory.path(),
        "dataDir": fixture.data(),
        "serveDataDir": backend.data_dir(),
        "extraDir": extra.path(),
    });
    let staged = format!("{info_path}.tmp");
    std::fs::write(&staged, payload.to_string()).unwrap();
    std::fs::rename(&staged, &info_path).unwrap();

    // 模擬測試卡死，等待主測試送出 SIGKILL（絕不執行 Drop）。
    loop {
        std::thread::sleep(Duration::from_secs(60));
    }
}

#[test]
fn reaper_cleans_up_holder_and_temp_dir_after_test_process_is_sigkilled() {
    let coordinator = tempfile::tempdir().unwrap();
    let info_path = coordinator.path().join("victim.json");
    let err_path = coordinator.path().join("victim.err");
    let err_file = std::fs::File::create(&err_path).unwrap();

    let victim = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "holder::holder_reaper_sigkill_victim",
            "--ignored",
            "--nocapture",
        ])
        .env(VICTIM_INFO_ENV, &info_path)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::from(err_file))
        .spawn()
        .unwrap();

    struct SafetyNet {
        victim: Option<std::process::Child>,
        pids: Vec<i32>,
        dirs: Vec<PathBuf>,
    }
    impl Drop for SafetyNet {
        fn drop(&mut self) {
            if let Some(mut child) = self.victim.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            for &pid in &self.pids {
                if common::pid_alive(pid) {
                    unsafe {
                        let _ = libc::kill(pid, libc::SIGKILL);
                    }
                }
            }
            for dir in &self.dirs {
                let _ = std::fs::remove_dir_all(dir);
            }
        }
    }

    let mut net = SafetyNet {
        victim: Some(victim),
        pids: Vec::new(),
        dirs: Vec::new(),
    };

    assert!(
        wait_for(|| info_path.exists()),
        "等待子測試行程建立保管程序與輸出資訊檔逾時，stderr：{}",
        std::fs::read_to_string(&err_path).unwrap_or_default()
    );
    let info: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&info_path).unwrap()).unwrap();
    let holder_pid = info["holderPid"].as_i64().unwrap() as i32;
    let child_pid = info["childPid"].as_i64().unwrap() as i32;
    let serve_pid = info["servePid"].as_i64().unwrap() as i32;
    let root_dir = PathBuf::from(info["rootDir"].as_str().unwrap());
    let data_dir = PathBuf::from(info["dataDir"].as_str().unwrap());
    let serve_data_dir = PathBuf::from(info["serveDataDir"].as_str().unwrap());
    let extra_dir = PathBuf::from(info["extraDir"].as_str().unwrap());

    net.pids.extend([holder_pid, child_pid, serve_pid]);
    net.dirs
        .extend([root_dir.clone(), serve_data_dir.clone(), extra_dir.clone()]);

    assert!(common::pid_alive(holder_pid), "SIGKILL 前保管程序應存活");
    assert!(common::pid_alive(child_pid), "SIGKILL 前子程序應存活");
    assert!(common::pid_alive(serve_pid), "SIGKILL 前測試後端應存活");
    assert!(data_dir.exists() && serve_data_dir.exists() && extra_dir.exists());

    // 對子測試行程送出 SIGKILL（無法執行任何 Drop），驗證脫鉤收尾看守自動清場。
    let mut victim = net.victim.take().unwrap();
    victim.kill().unwrap();
    let _ = victim.wait();

    assert!(
        wait_for(|| {
            !common::pid_alive(holder_pid)
                && !common::pid_alive(child_pid)
                && !common::pid_alive(serve_pid)
                && !root_dir.exists()
                && !serve_data_dir.exists()
                && !extra_dir.exists()
        }),
        "測試行程被 SIGKILL 後 30 秒內未收乾淨：holder_alive={} child_alive={} serve_alive={} root_exists={} serve_dir_exists={} extra_exists={}",
        common::pid_alive(holder_pid),
        common::pid_alive(child_pid),
        common::pid_alive(serve_pid),
        root_dir.exists(),
        serve_data_dir.exists(),
        extra_dir.exists(),
    );
}

#[test]
fn reaper_refuses_glob_and_parent_traversal_paths_in_isolated_sandbox() {
    use std::io::Write;
    use std::process::{Command, Stdio};

    let sandbox = tempfile::tempdir().unwrap();
    let root = sandbox.path();

    // 1. 驗證 Rust 端路徑白名單檢查：拒絕萬用字元、..／.、非暫存根目錄與非 .tmp 開頭路徑。
    assert!(common::is_safe_reaper_dir(&root.join(".tmpReal"), root));
    assert!(common::is_safe_reaper_dir(
        &root.join(".tmpReal/data"),
        root
    ));
    assert!(!common::is_safe_reaper_dir(&root.join(".tmpG*"), root));
    assert!(!common::is_safe_reaper_dir(&root.join(".tmp?1"), root));
    assert!(!common::is_safe_reaper_dir(&root.join(".tmp[12]"), root));
    assert!(!common::is_safe_reaper_dir(
        &root.join(".tmpABC/../keep"),
        root
    ));
    assert!(!common::is_safe_reaper_dir(&root.join(".tmpABC/.."), root));
    assert!(!common::is_safe_reaper_dir(&root.join(".tmpABC/."), root));
    assert!(!common::is_safe_reaper_dir(&root.join("keep"), root));
    assert!(!common::is_safe_reaper_dir(root, root));
    assert!(!common::is_safe_reaper_dir(
        std::path::Path::new("/home/user/proj/.tmp-cache"),
        root
    ));
    assert!(!common::is_safe_reaper_dir(
        std::path::Path::new("/tmp"),
        std::path::Path::new("/tmp")
    ));

    // 2. 在自己的隔離暫存目錄下直接驗證看守腳本（REAPER_SCRIPT）：
    //    即使繞過 Rust 端直接送入 .tmpG* 與 .tmpABC/../keep，set -f 與腳本防護仍不得誤刪其他目錄，
    //    同時合法的 .tmpDeleteMe 仍會正常刪除。
    let g1 = root.join(".tmpG1");
    let g2 = root.join(".tmpG2");
    let keep = root.join("keep");
    let abc = root.join(".tmpABC");
    let deletable = root.join(".tmpDeleteMe");
    for dir in [&g1, &g2, &keep, &abc, &deletable] {
        std::fs::create_dir_all(dir).unwrap();
        std::fs::write(dir.join("sentinel"), "stay").unwrap();
    }
    // 符號連結情境：.tmpM 指向暫存根目錄外的 outside，登記 .tmpM/inner 不得刪掉外部內容。
    let outside = tempfile::tempdir().unwrap();
    let outside_inner = outside.path().join("inner");
    std::fs::create_dir_all(&outside_inner).unwrap();
    std::fs::write(outside_inner.join("sentinel"), "outside-stay").unwrap();
    let sym = root.join(".tmpM");
    std::os::unix::fs::symlink(outside.path(), &sym).unwrap();
    assert!(
        !common::is_safe_reaper_dir(&sym, root),
        "符號連結本身不得通過安全檢查"
    );
    assert!(
        !common::is_safe_reaper_dir(&sym.join("inner"), root),
        "穿過符號連結的子路徑不得通過安全檢查"
    );

    let mut child = Command::new("/bin/sh")
        .args(["-c", common::REAPER_SCRIPT, "tap-code-test-reaper-check"])
        .env("REAPER_DATA_DIR", "")
        .env("REAPER_RM_DATA_DIR", "0")
        .env("REAPER_TEMP_ROOT", root)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    {
        let mut stdin = child.stdin.take().unwrap();
        writeln!(stdin, "watch {}/.tmpG*", root.display()).unwrap();
        writeln!(stdin, "watch {}/.tmpABC/../keep", root.display()).unwrap();
        writeln!(stdin, "watch {}/.tmpABC/..", root.display()).unwrap();
        writeln!(stdin, "watch {}/keep", root.display()).unwrap();
        writeln!(stdin, "watch {}", root.display()).unwrap();
        writeln!(stdin, "watch {}/inner", sym.display()).unwrap();
        writeln!(stdin, "watch {}", sym.display()).unwrap();
        writeln!(stdin, "watch {}", deletable.display()).unwrap();
        stdin.flush().unwrap();
        // 關閉 stdin 而不送 ok，模擬父行程強制結束觸發看守收尾。
    }
    let status = child.wait().unwrap();
    assert!(status.success(), "看守腳本應正常退出：{status}");

    assert!(g1.join("sentinel").exists(), ".tmpG* 不得展開並誤刪 .tmpG1");
    assert!(g2.join("sentinel").exists(), ".tmpG* 不得展開並誤刪 .tmpG2");
    assert!(
        keep.join("sentinel").exists(),
        ".tmpABC/../keep 不得跳出誤刪 keep"
    );
    assert!(abc.join("sentinel").exists(), ".tmpABC 不應被誤刪");
    assert!(
        outside_inner.join("sentinel").exists(),
        "穿過符號連結 .tmpM/inner 不得刪除暫存根目錄之外的內容"
    );
    assert!(!deletable.exists(), "合法的 .tmpDeleteMe 應由看守正常刪除");
}

#[test]
fn reaper_kills_orphan_grandchild_ignoring_term_and_hup_on_both_paths() {
    use std::process::{Command, Stdio};

    struct PidGuard(Vec<i32>);
    impl Drop for PidGuard {
        fn drop(&mut self) {
            for &pid in &self.0 {
                if common::pid_alive(pid) {
                    unsafe {
                        let _ = libc::kill(pid, libc::SIGKILL);
                    }
                }
            }
        }
    }

    // 啟動真實保管程序，內部的子程序明確忽略 TERM 與 HUP；待 trap 生效並寫出就緒標記後再觸發收尾。
    let spawn_stubborn_holder = |fixture: &Fixture, tag: &str| -> (i32, i32, Manager) {
        let ready = fixture.directory.path().join(format!("ready-{tag}"));
        let script = format!(
            "trap '' TERM HUP; echo ready > '{}'; while :; do sleep 1; done",
            ready.display()
        );
        let manager = fixture.backend();
        let id = fixture.shell(&manager, &["-c", &script]);
        let child_pid = manager.find(&id).unwrap().pid.unwrap() as i32;
        assert!(wait_for(|| ready.exists()), "子程序未完成 trap 設定");
        let mut holder_pid = 0i32;
        assert!(
            wait_for(|| {
                let Ok(out) = Command::new("ps")
                    .args(["-o", "ppid=", "-p", &child_pid.to_string()])
                    .output()
                else {
                    return false;
                };
                if let Ok(ppid) = String::from_utf8_lossy(&out.stdout).trim().parse::<i32>() {
                    if ppid > 1 {
                        holder_pid = ppid;
                        return true;
                    }
                }
                false
            }),
            "未找到保管程序 PID"
        );
        (holder_pid, child_pid, manager)
    };

    // 路徑 1：Rust 端 common::reap_data_dir（正常 Drop 路徑）。
    {
        let fixture = Fixture::new();
        let (holder_pid, child_pid, _manager) = spawn_stubborn_holder(&fixture, "rust");
        let mut guard = PidGuard(vec![holder_pid, child_pid]);
        common::reap_data_dir(&fixture.data());
        assert!(
            wait_for(|| !common::pid_alive(holder_pid) && !common::pid_alive(child_pid)),
            "reap_data_dir 應在期限內結束保管程序與忽略 TERM/HUP 的孤兒子程序：holder_alive={} child_alive={}",
            common::pid_alive(holder_pid),
            common::pid_alive(child_pid),
        );
        guard.0.clear();
    }

    // 路徑 2：Shell 看守腳本 REAPER_SCRIPT（測試程序遭強制結束收到 EOF 的路徑）。
    {
        let fixture = Fixture::new();
        let (holder_pid, child_pid, _manager) = spawn_stubborn_holder(&fixture, "script");
        let mut guard = PidGuard(vec![holder_pid, child_pid]);

        let mut reaper = Command::new("/bin/sh")
            .args(["-c", common::REAPER_SCRIPT, "tap-code-test-reaper-orphan"])
            .env("REAPER_DATA_DIR", fixture.data())
            .env("REAPER_RM_DATA_DIR", "0")
            .env("REAPER_TEMP_ROOT", std::env::temp_dir())
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        // 不送 ok 直接關閉 stdin，觸發 EOF 收尾路徑。
        drop(reaper.stdin.take());
        let status = reaper.wait().unwrap();
        assert!(status.success(), "看守腳本應正常退出：{status}");

        assert!(
            wait_for(|| !common::pid_alive(holder_pid) && !common::pid_alive(child_pid)),
            "看守腳本應在期限內結束保管程序與忽略 TERM/HUP 的孤兒子程序：holder_alive={} child_alive={}",
            common::pid_alive(holder_pid),
            common::pid_alive(child_pid),
        );
        guard.0.clear();
    }
}

fn read_all_journal_bytes(manager: &Manager, id: &str) -> Vec<u8> {
    let runtime = manager.find(id).unwrap();
    let journal = runtime.journal.lock().unwrap();
    let mut out = Vec::new();
    for frame in journal.tail(16 << 20, 1_000_000).frames {
        out.extend_from_slice(&frame.data);
    }
    out
}

/// 模擬「送輸出時完全不讀 socket」的舊版保管程序：以 Linux PTY 單次最大讀取量 4095 位元組連續送出
/// 6 MB（遠大於雙向 socket 佇列，且完整落在 8 MiB 回放保留上限內），執行內核必須不等待 ACK 送出而一路讀完，
/// 且最後的 ACK 位置精確等於總長度。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn core_reads_all_output_from_non_reading_legacy_holder_and_acks_exact_end() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixListener,
    };

    const TOTAL: usize = 6_000_000;
    const PTY_CHUNK: usize = 4095;

    let fixture = Fixture::new();
    let id = "55555555-5555-4555-8555-555555555555";
    let info = serde_json::from_value(serde_json::json!({
        "id": id, "projectId": fixture.project, "title": "LegacyHolder", "agent": "shell",
        "executable": "/bin/sh", "args": [], "createdAt": 1, "status": "running", "exitCode": null,
    }))
    .unwrap();
    fixture.store.save_session(&info).unwrap();
    let socket = holder::socket_path(&fixture.data(), id);
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();

    let mut expected = vec![0u8; TOTAL];
    for (idx, byte) in expected.iter_mut().enumerate() {
        *byte = b'a' + ((idx * 131 + idx / PTY_CHUNK) % 26) as u8;
    }
    let to_send = expected.clone();

    let legacy_holder = std::thread::spawn(move || -> Result<(usize, u64), String> {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut accepted = None;
        while Instant::now() < deadline {
            if let Ok((stream, _)) = listener.accept() {
                accepted = Some(stream);
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let mut stream = accepted.ok_or_else(|| "未收到後端連線".to_string())?;
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        stream
            .set_write_timeout(Some(Duration::from_secs(5)))
            .unwrap();

        let mut header = [0u8; 5];
        stream
            .read_exact(&mut header)
            .map_err(|e| format!("讀 HELLO 失敗：{e}"))?;
        assert_eq!(header[0], 1);
        let mut hello = vec![0u8; u32::from_be_bytes(header[1..].try_into().unwrap()) as usize];
        stream
            .read_exact(&mut hello)
            .map_err(|e| format!("讀 HELLO 內容失敗：{e}"))?;

        let welcome = serde_json::to_vec(&serde_json::json!({
            "version": 1, "pid": std::process::id(), "start": 0, "end": 0,
            "from": 0, "exit": null, "cols": 80, "rows": 24, "meta": {}
        }))
        .unwrap();
        stream.write_all(&[101]).unwrap();
        stream
            .write_all(&(welcome.len() as u32).to_be_bytes())
            .unwrap();
        stream.write_all(&welcome).unwrap();

        // 送完 10 MB 之前完全不呼叫 read()，重現舊版保管程序拿著鎖送輸出的行為。
        let mut offset = 0u64;
        for chunk in to_send.chunks(PTY_CHUNK) {
            let len = (chunk.len() + 8) as u32;
            let mut frame = Vec::with_capacity(5 + 8 + chunk.len());
            frame.push(102);
            frame.extend_from_slice(&len.to_be_bytes());
            frame.extend_from_slice(&offset.to_be_bytes());
            frame.extend_from_slice(chunk);
            if let Err(error) = stream.write_all(&frame) {
                return Err(format!(
                    "寫到 offset={offset} 時被雙向佇列塞滿擋住：{error}"
                ));
            }
            offset += chunk.len() as u64;
        }

        // 送出結束碼，接著才開始把累積在 socket 裡的 ACK 與 DONE 全部讀出來。
        let exit = br#"{"code":0}"#;
        stream.write_all(&[103]).unwrap();
        stream
            .write_all(&(exit.len() as u32).to_be_bytes())
            .unwrap();
        stream.write_all(exit).unwrap();

        let mut ack_count = 0usize;
        let mut last_ack = 0u64;
        loop {
            stream.read_exact(&mut header).map_err(|e| {
                format!("收尾讀取 ACK/DONE 失敗（已收 {ack_count} 筆，最後 {last_ack}）：{e}")
            })?;
            let length = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
            let mut payload = vec![0u8; length];
            stream
                .read_exact(&mut payload)
                .map_err(|e| format!("讀框內容失敗：{e}"))?;
            match header[0] {
                5 if payload.len() == 8 => {
                    let pos = u64::from_be_bytes(payload.try_into().unwrap());
                    assert!(pos >= last_ack, "ACK 位置倒退：{pos} < {last_ack}");
                    assert!(pos <= TOTAL as u64, "ACK 超過總長度：{pos}");
                    last_ack = pos;
                    ack_count += 1;
                }
                6 => break,
                _ => {}
            }
        }
        Ok((ack_count, last_ack))
    });

    let backend = fixture.backend();
    assert_eq!(backend.reattach(), [id]);
    let result = legacy_holder.join().unwrap();
    let (ack_count, last_ack) = match result {
        Ok(ok) => ok,
        Err(reason) => {
            backend.shutdown();
            panic!("{reason}");
        }
    };
    assert!(
        wait_for(|| fixture.store.session(id).unwrap().status == "exited"),
        "會話未在期限內記錄結束"
    );
    let recorded = read_all_journal_bytes(&backend, id);
    backend.shutdown();
    println!("BACKPRESSURED_10MB_ACK_COUNT={ack_count}");
    assert_eq!(
        last_ack, TOTAL as u64,
        "最後一筆 ACK 位置應等於總輸出位元組數"
    );
    assert_eq!(recorded.len(), expected.len());
    assert!(recorded == expected, "寫入回放的內容與原始輸出不一致");
}

/// 量測對端即時讀取時，10 MB 的 4095 位元組終端分塊實際送出的 ACK 數（確認合併確認對 PTY 分塊有效）。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ten_megabytes_of_pty_sized_chunks_coalesce_acks() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixListener,
    };

    const TOTAL: usize = 10_000_000;
    const PTY_CHUNK: usize = 4095;

    let fixture = Fixture::new();
    let id = "66666666-6666-4666-8666-666666666666";
    let info = serde_json::from_value(serde_json::json!({
        "id": id, "projectId": fixture.project, "title": "AckCount", "agent": "shell",
        "executable": "/bin/sh", "args": [], "createdAt": 1, "status": "running", "exitCode": null,
    }))
    .unwrap();
    fixture.store.save_session(&info).unwrap();
    let socket = holder::socket_path(&fixture.data(), id);
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();

    let holder_peer = std::thread::spawn(move || -> (usize, u64) {
        let mut accepted = None;
        assert!(wait_for(|| {
            accepted = listener.accept().ok().map(|(s, _)| s);
            accepted.is_some()
        }));
        let mut writer = accepted.unwrap();
        writer
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        writer
            .set_write_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut header = [0u8; 5];
        writer.read_exact(&mut header).unwrap();
        let len = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
        let mut hello = vec![0u8; len];
        writer.read_exact(&mut hello).unwrap();

        let welcome = serde_json::to_vec(&serde_json::json!({
            "version": 1, "pid": std::process::id(), "start": 0, "end": 0,
            "from": 0, "exit": null, "cols": 80, "rows": 24, "meta": {}
        }))
        .unwrap();
        writer.write_all(&[101]).unwrap();
        writer
            .write_all(&(welcome.len() as u32).to_be_bytes())
            .unwrap();
        writer.write_all(&welcome).unwrap();

        let mut reader = writer.try_clone().unwrap();
        let reader_handle = std::thread::spawn(move || -> (usize, u64) {
            let mut ack_count = 0usize;
            let mut last_ack = 0u64;
            let mut hdr = [0u8; 5];
            loop {
                reader.read_exact(&mut hdr).unwrap();
                let plen = u32::from_be_bytes(hdr[1..].try_into().unwrap()) as usize;
                let mut payload = vec![0u8; plen];
                reader.read_exact(&mut payload).unwrap();
                match hdr[0] {
                    5 if payload.len() == 8 => {
                        let pos = u64::from_be_bytes(payload.try_into().unwrap());
                        assert!(pos >= last_ack);
                        last_ack = pos;
                        ack_count += 1;
                    }
                    6 => break,
                    _ => {}
                }
            }
            (ack_count, last_ack)
        });

        let chunk = [b'z'; PTY_CHUNK];
        let mut sent = 0usize;
        while sent < TOTAL {
            let n = PTY_CHUNK.min(TOTAL - sent);
            let flen = (n + 8) as u32;
            let mut frame = Vec::with_capacity(5 + 8 + n);
            frame.push(102);
            frame.extend_from_slice(&flen.to_be_bytes());
            frame.extend_from_slice(&(sent as u64).to_be_bytes());
            frame.extend_from_slice(&chunk[..n]);
            writer.write_all(&frame).unwrap();
            sent += n;
        }
        let exit = br#"{"code":0}"#;
        writer.write_all(&[103]).unwrap();
        writer
            .write_all(&(exit.len() as u32).to_be_bytes())
            .unwrap();
        writer.write_all(exit).unwrap();

        reader_handle.join().unwrap()
    });

    let backend = fixture.backend();
    assert_eq!(backend.reattach(), [id]);
    let (ack_count, last_ack) = holder_peer.join().unwrap();
    backend.shutdown();
    println!("STREAMING_10MB_ACK_COUNT={ack_count}");
    assert_eq!(last_ack, TOTAL as u64);
    assert!(
        ack_count <= 250,
        "10 MB 的 4095 位元組分塊應合併確認（預期 <= 250 筆），實際送出 {ack_count} 筆 ACK"
    );
}

/// 有人卡在送往保管程序的寫入時，會話清單與快照仍可立即讀取，且後端關閉在時間上限內完成。
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn session_list_and_backend_shutdown_remain_responsive_when_holder_write_stalls() {
    use std::{
        io::{Read, Write},
        os::unix::net::UnixListener,
        sync::{atomic::AtomicBool, mpsc},
    };

    let fixture = Fixture::new();
    let id = "77777777-7777-4777-8777-777777777777";
    let info = serde_json::from_value(serde_json::json!({
        "id": id, "projectId": fixture.project, "title": "StalledPeer", "agent": "shell",
        "executable": "/bin/sh", "args": [], "createdAt": 1, "status": "running", "exitCode": null,
    }))
    .unwrap();
    fixture.store.save_session(&info).unwrap();
    let socket = holder::socket_path(&fixture.data(), id);
    std::fs::create_dir_all(socket.parent().unwrap()).unwrap();
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();

    let (peer_tx, peer_rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut accepted = None;
        assert!(wait_for(|| {
            accepted = listener.accept().ok().map(|(s, _)| s);
            accepted.is_some()
        }));
        let mut stream = accepted.unwrap();
        let mut header = [0u8; 5];
        stream.read_exact(&mut header).unwrap();
        let len = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
        let mut hello = vec![0u8; len];
        stream.read_exact(&mut hello).unwrap();

        let welcome = serde_json::to_vec(&serde_json::json!({
            "version": 1, "pid": std::process::id(), "start": 0, "end": 0,
            "from": 0, "exit": null, "cols": 80, "rows": 24, "meta": {}
        }))
        .unwrap();
        stream.write_all(&[101]).unwrap();
        stream
            .write_all(&(welcome.len() as u32).to_be_bytes())
            .unwrap();
        stream.write_all(&welcome).unwrap();

        // 送一段 16 KiB 輸出（舊程式會排入 200ms 延遲 ACK），之後永遠不讀 socket。
        let mut out = 0u64.to_be_bytes().to_vec();
        out.extend_from_slice(&vec![b'o'; 16_384]);
        stream.write_all(&[102]).unwrap();
        stream.write_all(&(out.len() as u32).to_be_bytes()).unwrap();
        stream.write_all(&out).unwrap();
        let _ = peer_tx.send(stream);
    });

    let backend = Arc::new(fixture.backend());
    assert_eq!(backend.reattach(), [id]);
    let peer = peer_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(wait_for(|| output(&backend, id).len() >= 16_384));

    let runtime = backend.find(id).unwrap();
    *runtime.controller.lock().unwrap() = Some("me".into());
    let blocked_rt = Arc::clone(&runtime);
    let in_write = Arc::new(AtomicBool::new(false));
    let in_write_bg = Arc::clone(&in_write);
    let (writer_done_tx, writer_done_rx) = mpsc::channel();
    std::thread::spawn(move || {
        let payload = vec![b'x'; 256 * 1024];
        for _ in 0..32 {
            in_write_bg.store(true, Ordering::Release);
            let res = blocked_rt.input("me", &payload);
            in_write_bg.store(false, Ordering::Release);
            if res.is_err() {
                break;
            }
        }
        let _ = writer_done_tx.send(());
    });

    let wait_jam = Instant::now();
    loop {
        std::thread::sleep(Duration::from_millis(80));
        if in_write.load(Ordering::Acquire) {
            break;
        }
        assert!(
            wait_jam.elapsed() < Duration::from_secs(3),
            "寫入未在期限內塞滿阻塞"
        );
    }
    // 等超過舊程式 200ms 的延遲 ACK 時間點，確認背景確認也不會鎖住 held。
    std::thread::sleep(Duration::from_millis(260));

    let list_backend = Arc::clone(&backend);
    let snap_rt = Arc::clone(&runtime);
    let (list_tx, list_rx) = mpsc::channel();
    std::thread::spawn(move || {
        let snap = snap_rt.snapshot();
        let sessions = list_backend.list().unwrap();
        let _ = list_tx.send((snap["id"].as_str().map(str::to_string), sessions.len()));
    });
    let list_res = list_rx.recv_timeout(Duration::from_millis(500));
    if list_res.is_err() {
        drop(peer);
        panic!("有人卡在送出時，會話快照與清單在 500ms 內讀不出來");
    }
    assert_eq!(list_res.unwrap(), (Some(id.to_string()), 1));

    // 再送一段輸出讓 persisted > acked，驗證 shutdown 補送 ACK 有時間上限且能打斷卡住的寫入。
    let mut peer = peer;
    let mut more = 16_384u64.to_be_bytes().to_vec();
    more.extend_from_slice(&vec![b'p'; 8192]);
    peer.write_all(&[102]).unwrap();
    peer.write_all(&(more.len() as u32).to_be_bytes()).unwrap();
    peer.write_all(&more).unwrap();
    assert!(wait_for(|| output(&backend, id).len() >= 16_384 + 8192));

    let shutting_down = Arc::clone(&backend);
    let (shut_tx, shut_rx) = mpsc::channel();
    std::thread::spawn(move || {
        shutting_down.shutdown();
        let _ = shut_tx.send(());
    });
    let shut_res = shut_rx.recv_timeout(Duration::from_millis(1500));
    let unblock_res = writer_done_rx.recv_timeout(Duration::from_millis(500));
    drop(peer);
    assert!(
        shut_res.is_ok(),
        "保管程序不讀時，後端 shutdown 未在 1.5 秒上限內完成"
    );
    assert!(
        unblock_res.is_ok(),
        "shutdown 的 detach 應立即打斷卡住的寫入執行緒"
    );
}

/// 真實保管程序在大量連續輸出途中經歷後端關閉與重新接上，回放紀錄與原始輸出逐位元組完全一致。
#[test]
fn reattached_output_matches_original_byte_for_byte_across_mid_burst_restart() {
    let fixture = Fixture::new();
    let mut expected = Vec::with_capacity(2_600_000);
    for idx in 0..40_000usize {
        expected.extend_from_slice(
            format!("LINE-{idx:06}-abcdefghijklmnopqrstuvwxyz0123456789\n").as_bytes(),
        );
    }
    let source_file = fixture.directory.path().join("exact-stream.txt");
    std::fs::write(&source_file, &expected).unwrap();

    let first = fixture.backend();
    let script = format!(
        "stty raw -echo 2>/dev/null || true; \
         printf '<<BEGIN_EXACT>>'; \
         dd if='{}' bs=32768 count=40 2>/dev/null; \
         sleep 0.4; \
         dd if='{}' bs=32768 skip=40 2>/dev/null; \
         printf '<<END_EXACT>>'; \
         sleep 30",
        source_file.display(),
        source_file.display()
    );
    let id = fixture.shell(&first, &["-c", &script]);
    assert!(
        wait_for(|| read_all_journal_bytes(&first, &id).len() >= 512 * 1024),
        "第一任後端未收到前段大量輸出"
    );

    // 輸出仍在進行中時關閉第一任後端，再由第二任後端接回同一個資料目錄。
    first.shutdown();
    drop(first);

    let second = fixture.backend();
    assert_eq!(second.reattach(), [id.clone()]);
    let end_tag = b"<<END_EXACT>>";
    assert!(
        wait_for(|| {
            let bytes = read_all_journal_bytes(&second, &id);
            bytes.windows(end_tag.len()).any(|w| w == end_tag)
        }),
        "第二任後端接回後未收齊完整輸出"
    );

    let all = read_all_journal_bytes(&second, &id);
    let begin_tag = b"<<BEGIN_EXACT>>";
    let start = all
        .windows(begin_tag.len())
        .position(|w| w == begin_tag)
        .expect("找不到起始標記")
        + begin_tag.len();
    let end = all[start..]
        .windows(end_tag.len())
        .position(|w| w == end_tag)
        .expect("找不到結束標記")
        + start;
    let payload = &all[start..end];

    second.terminate(&id).unwrap();
    assert_eq!(
        payload.len(),
        expected.len(),
        "重新接上後的位元組長度不符（缺少或重複）"
    );
    assert!(
        payload == expected.as_slice(),
        "重新接上後的內容與原始輸出並非逐位元組相同"
    );
}
